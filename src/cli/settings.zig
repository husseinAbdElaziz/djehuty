//! The commands that change the setup: config and key.

const std = @import("std");

const config = @import("../config.zig");
const keychain = @import("../keychain.zig");
const llm = @import("../llm.zig");
const platform = @import("../platform.zig");
const config_file = @import("config_file.zig");
const Ctx = @import("ctx.zig").Ctx;

const eql = std.mem.eql;

pub fn configCmd(ctx: *const Ctx) !void {
    const action = ctx.action("show");
    if (eql(u8, action, "path")) {
        try ctx.print("{s}\n", .{ctx.paths.config_file});
    } else if (eql(u8, action, "show")) {
        const text = try config_file.readText(ctx) orelse config.default_text;
        try ctx.out.writeAll(text);
        if (text.len > 0 and text[text.len - 1] != '\n') try ctx.out.writeByte('\n');
    } else if (eql(u8, action, "get")) {
        if (ctx.args.len != 2) return ctx.fail("usage: djehuty config get <key>", .{});
        const text = try config_file.readText(ctx) orelse config.default_text;
        const value = try config.getValue(ctx.arena, text, ctx.args[1]) orelse
            return ctx.fail("'{s}' isn't set", .{ctx.args[1]});
        try ctx.print("{s}\n", .{value});
    } else if (eql(u8, action, "set")) {
        if (ctx.args.len != 3) return ctx.fail("usage: djehuty config set <key> <value>   (example: djehuty config set provider anthropic)", .{});
        try config_file.update(ctx, &.{.{ ctx.args[1], ctx.args[2] }});
        try ctx.print("Saved {s} = {s}\n", .{ ctx.args[1], ctx.args[2] });
        for ([_][]const u8{ "provider", "privacy.cloud_suggestions", "privacy.cloud_changes" }) |key| {
            if (eql(u8, ctx.args[1], key)) try printCloudNote(ctx);
        }
    } else {
        return ctx.fail("usage: djehuty config show | get <key> | set <key> <value> | path", .{});
    }
}

/// Shown after the user picks a provider, or changes what a cloud gets.
pub fn printCloudNote(ctx: *const Ctx) !void {
    try ctx.out.writeAll(try cloudNote(ctx.arena, try config_file.load(ctx)));
}

/// What a cloud provider doesn't do, or what it gets. Empty when there's nothing to say.
fn cloudNote(arena: std.mem.Allocator, cfg: *const config.Config) ![]const u8 {
    const p = cfg.active() orelse return "";
    if (p.kind == .none or p.isLocal()) return "";
    // The user turned these off already.
    if (!cfg.suggest_enabled or !cfg.suggest_ai) return "";
    if (cfg.seesChanges(p)) return std.fmt.allocPrint(arena,
        \\
        \\Note: '{s}' counts as a cloud provider. It gets your changed code when you write
        \\a commit message or name a new branch.
        \\
    , .{p.name});
    const typing: []const u8 = if (cfg.cloud_suggestions) "" else
        \\  - AI suggestions while you type. Your history still works.
        \\    To turn them on: djehuty config set privacy.cloud_suggestions true
        \\    Then it gets the line you type, the folder path and your last 5 commands.
        \\
    ;
    const changes: []const u8 = if (cfg.cloud_changes)
        \\  - AI commit messages and branch names. They need the setting above.
        \\
    else
        \\  - AI commit messages and branch names. They need your git changes.
        \\    To turn them on too: djehuty config set privacy.cloud_changes true
        \\    Then it gets your changed code when you write one.
        \\
    ;
    return std.fmt.allocPrint(arena,
        \\
        \\Note: '{s}' counts as a cloud provider, so these are off:
        \\{s}{s}
    , .{ p.name, typing, changes });
}

pub const KeyStatus = struct {
    text: []const u8,
    /// The provider needs a key and has none.
    missing: bool = false,
};

/// Where the API key of a provider comes from, as text for the user.
pub fn keyStatus(ctx: *const Ctx, p: *const config.Provider) !KeyStatus {
    if (p.kind == .cli or p.kind == .none) return .{ .text = "not needed" };
    if (llm.keySourceEnv(ctx.env, p)) {
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "from ${s}", .{p.api_key_env}) };
    }
    if (!p.maySendKey()) {
        // Only Anthropic can't work without a key.
        if (p.kind != .anthropic) return .{ .text = "not sent (plain http)" };
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "MISSING: {s}", .{try llm.plainHttpHint(ctx.arena, p.name)}), .missing = true };
    }
    if (try inKeychain(ctx, p.name)) return .{ .text = "in the Keychain" };
    if (p.isLocal()) return .{ .text = "not needed (local server)" };
    return .{
        .text = try std.fmt.allocPrint(ctx.arena, "MISSING. {s}", .{try llm.keyHint(ctx.arena, ctx.shell(), p.name, p.api_key_env)}),
        .missing = true,
    };
}

fn inKeychain(ctx: *const Ctx, name: []const u8) !bool {
    const key = keychain.get(ctx.gpa, name) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.KeychainFailed => return false,
    } orelse return false;
    ctx.gpa.free(key);
    return true;
}

pub fn saveKey(ctx: *const Ctx, provider: []const u8, key: []const u8) !void {
    // Without this check a broken key is saved, and later looks like "no key".
    if (!llm.keyLooksValid(key)) {
        return ctx.fail("that doesn't look like an API key: it has a space or a line break in it. Nothing was saved.", .{});
    }
    keychain.set(provider, key) catch return ctx.fail("the Keychain refused to save the key", .{});
    try ctx.print("Saved the {s} key in the Keychain.\n", .{provider});
}

pub fn keyCmd(ctx: *const Ctx) !void {
    const usage = "usage: djehuty key set <provider> | delete <provider> | status";
    const action = ctx.action("status");
    const cfg = try config_file.load(ctx);

    if (eql(u8, action, "status")) {
        for (cfg.providers) |*p| {
            // Only these two kinds use a key.
            if (p.kind != .anthropic and p.kind != .openai) continue;
            try ctx.print("{s}: {s}\n", .{ p.name, (try keyStatus(ctx, p)).text });
        }
        return;
    }

    if (ctx.args.len != 2) return ctx.fail(usage, .{});
    const name = ctx.args[1];
    const provider = cfg.find(name) orelse return ctx.fail("unknown provider '{s}'", .{name});
    switch (provider.kind) {
        .apple => return ctx.fail("the Apple model needs no key", .{}),
        .cli, .none => return ctx.fail("'{s}' needs no key", .{name}),
        .anthropic, .openai => {},
    }

    if (!platform.is_mac) {
        // There's no Keychain on Linux, the key comes from the environment.
        if (eql(u8, action, "set")) {
            return ctx.fail("keys aren't stored on " ++ platform.name ++ ". {s}", .{try llm.keyHint(ctx.arena, ctx.shell(), name, provider.api_key_env)});
        }
        if (eql(u8, action, "delete")) return ctx.fail("keys aren't stored on " ++ platform.name ++ ", so there is nothing to delete", .{});
    }

    if (eql(u8, action, "set")) {
        // Never take the key as an argument, it would end up in the shell history.
        const key = try ctx.readSecret("Paste the API key (it stays hidden): ") orelse "";
        if (key.len == 0) return ctx.fail("no key given", .{});
        try saveKey(ctx, name, key);
    } else if (eql(u8, action, "delete")) {
        const removed = keychain.delete(name) catch return ctx.fail("the Keychain refused to delete the key", .{});
        try ctx.print("{s}\n", .{if (removed) "Deleted." else "There was no key."});
    } else {
        return ctx.fail(usage, .{});
    }
}

test "only a cloud provider gets a note" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct { text: []const u8, has: []const []const u8 = &.{}, not: []const u8 = "" };
    const typing = "set privacy.cloud_suggestions true";
    const changes = "set privacy.cloud_changes true";
    for ([_]Case{
        .{ .text = "provider: claude\n", .has = &.{ typing, changes } },
        .{ .text = "provider: anthropic\n", .has = &.{ typing, changes } },
        .{ .text = "provider: claude\nprivacy:\n  cloud_suggestions: true\n", .has = &.{changes}, .not = typing },
        .{ .text = "provider: claude\nprivacy:\n  cloud_changes: true\n", .has = &.{ typing, "the setting above" }, .not = changes },
        .{ .text = "provider: claude\nprivacy:\n  cloud_suggestions: true\n  cloud_changes: true\n", .has = &.{"It gets your changed code"}, .not = "are off" },
        .{ .text = "provider: claude\nsuggest:\n  ai: false\n" },
        .{ .text = "provider: apple\n" },
        .{ .text = "provider: none\n" },
        .{ .text = "provider: box\nproviders:\n  box:\n    kind: openai\n    base_url: http://localhost:1234/v1\n    model: m\n" },
    }) |case| {
        var diag: config.Diag = .{};
        const cfg = try config.parse(arena, case.text, &diag);
        const note = try cloudNote(arena, &cfg);
        try testing.expectEqual(case.has.len > 0, note.len > 0);
        for (case.has) |text| try testing.expect(std.mem.indexOf(u8, note, text) != null);
        if (case.not.len > 0) try testing.expect(std.mem.indexOf(u8, note, case.not) == null);
    }
}
