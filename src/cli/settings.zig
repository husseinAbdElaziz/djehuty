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
            return ctx.fail("'{s}' is not set", .{ctx.args[1]});
        try ctx.print("{s}\n", .{value});
    } else if (eql(u8, action, "set")) {
        if (ctx.args.len != 3) return ctx.fail("usage: djehuty config set <key> <value>   (example: djehuty config set provider anthropic)", .{});
        try config_file.update(ctx, &.{.{ ctx.args[1], ctx.args[2] }});
        try ctx.print("Saved {s} = {s}\n", .{ ctx.args[1], ctx.args[2] });
    } else {
        return ctx.fail("usage: djehuty config show | get <key> | set <key> <value> | path", .{});
    }
}

pub const KeyStatus = struct {
    text: []const u8,
    /// The provider needs a key and has none.
    missing: bool = false,
};

/// Where the API key of a provider comes from, in words for the user.
pub fn keyStatus(ctx: *const Ctx, p: *const config.Provider) !KeyStatus {
    if (p.kind == .cli or p.kind == .none) return .{ .text = "not needed" };
    if (llm.keySourceEnv(ctx.env, p)) {
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "from ${s}", .{p.api_key_env}) };
    }
    if (!p.maySendKey()) {
        // Only the anthropic kind can not work with no key.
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

/// Save a key in the Keychain and say so.
pub fn saveKey(ctx: *const Ctx, provider: []const u8, key: []const u8) !void {
    // A broken key would be saved fine and then count as "no key", with no hint why.
    if (!llm.keyLooksValid(key)) {
        return ctx.fail("that does not look like an API key: it has a space or a line break in it. Nothing was saved.", .{});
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
        // Linux has no Keychain. The key comes from the environment, nothing is stored.
        if (eql(u8, action, "set")) {
            return ctx.fail("keys are not stored on Linux. {s}", .{try llm.keyHint(ctx.arena, ctx.shell(), name, provider.api_key_env)});
        }
        if (eql(u8, action, "delete")) return ctx.fail("keys are not stored on Linux, so there is nothing to delete", .{});
    }

    if (eql(u8, action, "set")) {
        // The key is typed or piped, never an argument: arguments end up in shell history.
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
