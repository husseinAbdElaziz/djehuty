//! `djehuty init`: print the zsh plugin, or walk the user through the setup.

const std = @import("std");
const Io = std.Io;

const plugin = @import("../plugin.zig");
const config_file = @import("config_file.zig");
const Ctx = @import("ctx.zig").Ctx;
const settings = @import("settings.zig");

const eql = std.mem.eql;
const Pairs = std.ArrayList([2][]const u8);

pub fn zshrcPath(ctx: *const Ctx) ![]const u8 {
    const zdotdir: []const u8 = ctx.env.get("ZDOTDIR") orelse "";
    const dir = if (zdotdir.len > 0) zdotdir else ctx.paths.home;
    return std.fs.path.join(ctx.arena, &.{ dir, ".zshrc" });
}

/// True when the user's .zshrc already loads djehuty.
pub fn zshrcLoadsUs(ctx: *const Ctx, zshrc: []const u8) bool {
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, zshrc, ctx.arena, .limited(4 << 20)) catch return false;
    return std.mem.indexOf(u8, text, "djehuty init zsh") != null;
}

pub fn run(ctx: *const Ctx) !void {
    if (ctx.args.len > 0) {
        if (eql(u8, ctx.args[0], "zsh")) return ctx.out.writeAll(plugin.script);
        return ctx.fail("only zsh is supported for now. Usage: djehuty init   or   eval \"$(djehuty init zsh)\"", .{});
    }
    if (!ctx.stdinIsTty()) {
        return ctx.fail("run 'djehuty init' in a terminal. For scripts: eval \"$(djehuty init zsh)\"", .{});
    }

    var pairs: Pairs = .empty;
    const needs_key = try askModel(ctx, &pairs) orelse return;
    if (needs_key.len > 0) {
        try askKey(ctx, needs_key);
    } else {
        try ctx.print("\n2/3  No API key needed.\n", .{});
    }

    try config_file.update(ctx, pairs.items);
    plugin.write(ctx.io, &ctx.paths, ctx.gpa) catch |err|
        return ctx.fail("can not write {s}: {s}", .{ ctx.paths.plugin_file, @errorName(err) });

    try askZshrc(ctx);

    try ctx.print(
        \\
        \\Done. Config: {s}
        \\Next: open a new terminal (or run: exec zsh), then run: djehuty doctor
        \\
    , .{ctx.paths.config_file});
}

/// Question 1. Fills `pairs` with the config to save.
/// Returns the provider that needs a key ("" for none), or null when the input ended.
fn askModel(ctx: *const Ctx, pairs: *Pairs) !?[]const u8 {
    try ctx.print(
        \\Djehuty setup. 3 questions.
        \\
        \\1/3  Which model?
        \\  1) Apple on-device  - private, free, works offline (default)
        \\  2) Anthropic Claude - needs an API key
        \\  3) OpenAI           - needs an API key
        \\  4) Local server     - LM Studio, Ollama, llama.cpp
        \\
    , .{});
    const choice = try ctx.ask("Choice [1]: ", .{}) orelse return null;
    const arena = ctx.arena;

    if (choice.len == 0 or eql(u8, choice, "1")) {
        try pairs.append(arena, .{ "provider", "apple" });
        return "";
    }
    if (eql(u8, choice, "2") or eql(u8, choice, "3")) {
        const name = if (eql(u8, choice, "2")) "anthropic" else "openai";
        try pairs.append(arena, .{ "provider", name });
        return name;
    }
    if (eql(u8, choice, "4")) {
        const default_url = "http://localhost:1234/v1";
        const url = try ctx.ask("Server URL [" ++ default_url ++ "]: ", .{}) orelse return null;
        const model = try ctx.ask("Model name: ", .{}) orelse return null;
        if (model.len == 0) return ctx.fail("a model name is needed", .{});
        try pairs.append(arena, .{ "providers.local.kind", "openai" });
        try pairs.append(arena, .{ "providers.local.base_url", if (url.len > 0) url else default_url });
        try pairs.append(arena, .{ "providers.local.model", model });
        try pairs.append(arena, .{ "provider", "local" });
        return "";
    }
    return ctx.fail("please answer 1, 2, 3 or 4", .{});
}

/// Question 2: the API key for `name`.
fn askKey(ctx: *const Ctx, name: []const u8) !void {
    const env_name: []const u8 = if (eql(u8, name, "anthropic")) "ANTHROPIC_API_KEY" else "OPENAI_API_KEY";
    const has_env = if (ctx.env.get(env_name)) |v| v.len > 0 else false;
    try ctx.print("\n2/3  API key. It is stored in the macOS Keychain, not in a file.\n", .{});
    const label = if (has_env)
        try std.fmt.allocPrint(ctx.arena, "Paste the key, or press Enter to use ${s}: ", .{env_name})
    else
        "Paste the key (it stays hidden): ";
    const key = try ctx.readSecret(label) orelse "";
    if (key.len > 0) {
        try settings.saveKey(ctx, name, key);
    } else if (!has_env) {
        try ctx.print("No key saved. Add it later with: djehuty key set {s}\n", .{name});
    }
}

/// Question 3: add the plugin line to .zshrc.
fn askZshrc(ctx: *const Ctx) !void {
    const zshrc = try zshrcPath(ctx);
    if (zshrcLoadsUs(ctx, zshrc)) {
        return ctx.print("\n3/3  {s} already loads djehuty.\n", .{zshrc});
    }
    const answer = try ctx.ask("\n3/3  Add djehuty to {s}? [Y/n]: ", .{zshrc}) orelse "";
    if (answer.len > 0 and answer[0] != 'y' and answer[0] != 'Y') {
        return ctx.print("Skipped. Add this line yourself:  eval \"$(djehuty init zsh)\"\n", .{});
    }

    // Source the saved copy: no program has to start. Fall back when it is missing.
    // The path goes in single quotes, so nothing in it is run by the shell.
    const home = ctx.paths.home;
    const plugin_file = ctx.paths.plugin_file;
    const under_home = std.mem.startsWith(u8, plugin_file, home) and home.len > 1;
    const tail_path = if (under_home) plugin_file[home.len..] else plugin_file;
    const quoted = try std.mem.replaceOwned(u8, ctx.arena, tail_path, "'", "'\\''");
    const line = try std.fmt.allocPrint(
        ctx.arena,
        "\n# djehuty: AI help in the terminal\nsource {s}'{s}' 2>/dev/null || eval \"$(djehuty init zsh)\"\n",
        .{ if (under_home) "\"$HOME\"" else "", quoted },
    );
    const file = Io.Dir.cwd().createFile(ctx.io, zshrc, .{ .truncate = false }) catch |err|
        return ctx.fail("can not open {s}: {s}", .{ zshrc, @errorName(err) });
    defer file.close(ctx.io);
    try file.writePositionalAll(ctx.io, line, try file.length(ctx.io));
    try ctx.print("Added.\n", .{});
}
