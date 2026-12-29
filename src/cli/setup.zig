//! `djehuty init`: print the plugin of a shell, or run the setup.

const std = @import("std");
const Io = std.Io;

const llm = @import("../llm.zig");
const platform = @import("../platform.zig");
const plugin = @import("../plugin.zig");
const Shell = @import("../shell.zig").Shell;
const config_file = @import("config_file.zig");
const Ctx = @import("ctx.zig").Ctx;
const powershell = @import("powershell.zig");
const settings = @import("settings.zig");

const eql = std.mem.eql;
pub const Pairs = std.ArrayList([2][]const u8);

/// The start file of the shell, where the plugin line goes.
pub fn rcPath(ctx: *const Ctx, shell: Shell) ![]const u8 {
    if (platform.is_windows) return powershell.profilePath(ctx);
    switch (shell) {
        .zsh => {
            const zdotdir: []const u8 = ctx.env.get("ZDOTDIR") orelse "";
            const dir = if (zdotdir.len > 0) zdotdir else ctx.paths.home;
            return std.fs.path.join(ctx.arena, &.{ dir, ".zshrc" });
        },
        .bash => return std.fs.path.join(ctx.arena, &.{ ctx.paths.home, platform.bash_rc }),
    }
}

pub fn rcLoadsUs(ctx: *const Ctx, rc: []const u8, shell: Shell) bool {
    return rcHas(ctx, rc, switch (shell) {
        inline else => |s| "djehuty init " ++ @tagName(s),
    });
}

pub fn rcHas(ctx: *const Ctx, rc: []const u8, needle: []const u8) bool {
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, rc, ctx.arena, .limited(4 << 20)) catch return false;
    return std.mem.indexOf(u8, text, needle) != null;
}

/// The shell that called us, or the login shell.
/// If zsh is already set up we keep it, even with another login shell.
/// Null for shells we don't support, like fish.
pub fn targetShell(ctx: *const Ctx) !?Shell {
    if (Shell.named(ctx.env)) |shell| return shell;
    if (rcLoadsUs(ctx, try rcPath(ctx, .zsh), .zsh)) return .zsh;
    const login = loginShell(ctx);
    // SHELL can be empty, in a container for example.
    if (login.len == 0) return if (platform.is_mac) .zsh else .bash;
    return Shell.parse(login);
}

fn loginShell(ctx: *const Ctx) []const u8 {
    return std.fs.path.basename(ctx.env.get("SHELL") orelse "");
}

/// The bash version when it's too old for the plugin, like the 3.2 on a Mac. Else null.
pub fn oldBash(ctx: *const Ctx) !?[]const u8 {
    if (platform.is_windows) return null;
    // The plugin called us, so this bash is new enough.
    if (Shell.named(ctx.env) != null) return null;
    const login = loginShell(ctx);
    if (login.len > 0 and !eql(u8, login, "bash")) return null;
    const bash = if (login.len > 0) ctx.env.get("SHELL").? else "bash";
    // -p: don't run the file in BASH_ENV.
    const res = std.process.run(ctx.arena, ctx.io, .{
        .argv = &.{ bash, "-pc", "echo ${BASH_VERSINFO[0]} ${BASH_VERSINFO[1]}" },
    }) catch return null;
    var parts = std.mem.tokenizeAny(u8, res.stdout, " \r\n");
    const major = std.fmt.parseInt(u32, parts.next() orelse "", 10) catch return null;
    const minor = std.fmt.parseInt(u32, parts.next() orelse "", 10) catch return null;
    // Keep this the same as the check at the top of shell/djehuty.bash.
    if (major > 4 or (major == 4 and minor >= 4)) return null;
    return try std.fmt.allocPrint(ctx.arena, "{d}.{d}", .{ major, minor });
}

/// Empty when the shell already finds djehuty.
pub fn pathLine(ctx: *const Ctx, dir: []const u8) ![]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, ctx.env.get("PATH") orelse "", ':');
    while (dirs.next()) |d| {
        const program = try std.fs.path.join(ctx.arena, &.{ d, "djehuty" });
        if (Io.Dir.cwd().access(ctx.io, program, .{ .execute = true })) return "" else |_| {}
    }
    return std.fmt.allocPrint(ctx.arena, "export PATH={s}:\"$PATH\"\n", .{try quotePath(ctx, dir)});
}

/// The full path when djehuty isn't on PATH yet, like right after the install.
fn ownCommand(ctx: *const Ctx) ![]const u8 {
    const program = try std.process.executablePathAlloc(ctx.io, ctx.arena);
    const missing = (try pathLine(ctx, program)).len > 0;
    return if (missing) program else "djehuty";
}

/// In single quotes, so the shell doesn't run anything in the path.
fn quotePath(ctx: *const Ctx, path: []const u8) ![]const u8 {
    const home = ctx.paths.home;
    const under_home = home.len > 1 and std.mem.startsWith(u8, path, home) and
        (path.len == home.len or path[home.len] == '/');
    const tail = if (under_home) path[home.len..] else path;
    const quoted = try std.mem.replaceOwned(u8, ctx.arena, tail, "'", "'\\''");
    return std.fmt.allocPrint(ctx.arena, "{s}'{s}'", .{ if (under_home) "\"$HOME\"" else "", quoted });
}

pub fn run(ctx: *const Ctx) !void {
    if (platform.is_windows) return powershell.run(ctx);
    if (ctx.args.len > 0) {
        if (Shell.parse(ctx.args[0])) |shell| {
            // The bash plugin loads a library from the state folder, so write it first.
            if (shell == .bash) plugin.write(ctx.io, &ctx.paths, ctx.gpa) catch {};
            return ctx.out.writeAll(plugin.script(shell));
        }
        return ctx.fail("only zsh and bash are supported. Usage: djehuty init   or   eval \"$(djehuty init zsh)\"", .{});
    }
    const shell = try targetShell(ctx) orelse return ctx.fail(
        "your shell is {s}, and djehuty works in zsh and bash only. To set up zsh: SHELL=zsh {s} init",
        .{ loginShell(ctx), try ownCommand(ctx) },
    );
    if (shell == .bash) if (try oldBash(ctx)) |v| return ctx.fail(
        "your bash is {s}, and djehuty needs bash 4.4 or newer. " ++
            "To set up zsh: SHELL=zsh {s} init   To set up another bash: SHELL=/path/to/bash {s} init",
        .{ v, try ownCommand(ctx), try ownCommand(ctx) },
    );
    const name = @tagName(shell);
    if (!ctx.stdinIsTty()) {
        return ctx.fail("run 'djehuty init' in a terminal. For scripts: eval \"$(djehuty init {s})\"", .{name});
    }

    var pairs: Pairs = .empty;
    const needs_key = try askModel(ctx, &pairs) orelse return;
    if (needs_key.len > 0) {
        try askKey(ctx, shell, needs_key);
    } else {
        try ctx.print("\n2/3  No API key needed.\n", .{});
    }

    try config_file.update(ctx, pairs.items);
    plugin.write(ctx.io, &ctx.paths, ctx.gpa) catch |err|
        return ctx.fail("can't write {s}: {s}", .{ ctx.paths.pluginFile(shell), @errorName(err) });

    try askRc(ctx, shell);

    // Some systems load it by default, so the user may not know about it.
    const rc = try rcPath(ctx, shell);
    if (shell == .zsh and rcHas(ctx, rc, "zsh-autosuggestions")) try ctx.print(
        \\
        \\Warning: {s} loads zsh-autosuggestions too.
        \\Djehuty turns it off, because both write after the cursor. You can remove it from the file.
        \\
    , .{rc});

    try ctx.print(
        \\
        \\Done. Config: {s}
        \\Next: open a new terminal (or run: exec {s}), then run: djehuty doctor
        \\
    , .{ ctx.paths.config_file, name });
}

/// Question 1. Fills `pairs` with the config to save.
/// Returns the provider that needs a key ("" for none), or null when the input ended.
pub fn askModel(ctx: *const Ctx, pairs: *Pairs) !?[]const u8 {
    try ctx.print(
        \\Djehuty setup. 3 questions.
        \\
        \\1/3  Which model?
        \\{s}
        \\
    , .{menu});
    const choice = try ctx.ask("Choice [1]: ", .{}) orelse return null;
    const arena = ctx.arena;

    // Enter picks the first one.
    const n: usize = if (choice.len == 0) 1 else if (choice.len == 1 and choice[0] >= '1') choice[0] - '0' else 0;
    if (n < 1 or n > models.len) return ctx.fail("please answer " ++ numbers, .{});

    switch (models[n - 1]) {
        .apple => {
            try pairs.append(arena, .{ "provider", "apple" });
            return "";
        },
        .anthropic, .openai => |model| {
            try pairs.append(arena, .{ "provider", @tagName(model) });
            return @tagName(model);
        },
        .cli => {
            try pairs.append(arena, .{ "provider", "claude" });
            return "";
        },
        .none => {
            try pairs.append(arena, .{ "provider", "none" });
            return "";
        },
        .local => {
            const default_url = "http://localhost:1234/v1";
            const url = try ctx.ask("Server URL [" ++ default_url ++ "]: ", .{}) orelse return null;
            const model = try ctx.ask("Model name: ", .{}) orelse return null;
            if (model.len == 0) return ctx.fail("a model name is needed", .{});
            try pairs.append(arena, .{ "providers.local.kind", "openai" });
            try pairs.append(arena, .{ "providers.local.base_url", if (url.len > 0) url else default_url });
            try pairs.append(arena, .{ "providers.local.model", model });
            try pairs.append(arena, .{ "provider", "local" });
            return "";
        },
    }
}

const Model = enum { apple, anthropic, openai, local, cli, none };

// The first one is the default.
const models: []const Model = if (platform.is_mac)
    &.{ .apple, .anthropic, .openai, .local, .cli, .none }
else
    &.{ .none, .anthropic, .openai, .local, .cli };
const numbers = if (platform.is_mac) "1, 2, 3, 4, 5 or 6" else "1, 2, 3, 4 or 5";
const menu: []const u8 = if (platform.is_mac)
    \\  1) Apple on-device  - private, free, works offline (default)
    \\  2) Anthropic Claude - needs an API key
    \\  3) OpenAI           - needs an API key
    \\  4) Local server     - LM Studio, Ollama, llama.cpp
    \\  5) Claude Code      - the claude program on this Mac, no API key
    \\  6) No AI            - suggestions from your history still work
else
    \\  1) No AI            - suggestions from your history still work (default)
    \\  2) Anthropic Claude - needs an API key
    \\  3) OpenAI           - needs an API key
    \\  4) Local server     - LM Studio, Ollama, llama.cpp
    \\  5) Claude Code      - the claude program on this computer, no API key
;

/// Question 2: the API key for `name`.
pub fn askKey(ctx: *const Ctx, shell: Shell, name: []const u8) !void {
    const env_name: []const u8 = if (eql(u8, name, "anthropic")) "ANTHROPIC_API_KEY" else "OPENAI_API_KEY";
    const has_env = if (ctx.env.get(env_name)) |v| v.len > 0 else false;
    if (!platform.is_mac) {
        // There's no Keychain here, the key comes from the environment.
        if (has_env) return ctx.print("\n2/3  API key. Found in ${s}.\n", .{env_name});
        return ctx.print("\n2/3  API key. {s}\n", .{try llm.keyHint(ctx.arena, shell, name, env_name)});
    }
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

/// Question 3: add the plugin line to the start file, and PATH if needed.
fn askRc(ctx: *const Ctx, shell: Shell) !void {
    const name = @tagName(shell);
    const rc = try rcPath(ctx, shell);
    const path_line = try pathLine(ctx, try std.process.executableDirPathAlloc(ctx.io, ctx.arena));
    const loads_us = rcLoadsUs(ctx, rc, shell);
    // 0.1.1 didn't add PATH, so the plugin loads but nothing works.
    if (loads_us and (path_line.len == 0 or rcHas(ctx, rc, path_line))) {
        return ctx.print("\n3/3  {s} already loads djehuty.\n", .{rc});
    }
    const answer = try ctx.ask("\n3/3  Add djehuty to {s}? [Y/n]: ", .{rc}) orelse "n";
    if (answer.len > 0 and answer[0] != 'y' and answer[0] != 'Y') {
        return ctx.print("Skipped. Add this yourself:\n{s}eval \"$(djehuty init {s})\"\n", .{ path_line, name });
    }

    // Sourcing the saved copy is faster than running djehuty. Fall back when it's missing.
    const line = if (loads_us) try std.fmt.allocPrint(
        ctx.arena,
        "\n# djehuty: where the program is\n{s}",
        .{path_line},
    ) else try std.fmt.allocPrint(
        ctx.arena,
        "\n# djehuty: AI help in the terminal\n{s}source {s} 2>/dev/null || eval \"$(djehuty init {s})\"\n",
        .{ path_line, try quotePath(ctx, ctx.paths.pluginFile(shell)), name },
    );
    const file = Io.Dir.cwd().createFile(ctx.io, rc, .{ .truncate = false }) catch |err|
        return ctx.fail("can't open {s}: {s}", .{ rc, @errorName(err) });
    defer file.close(ctx.io);
    try file.writePositionalAll(ctx.io, line, try file.length(ctx.io));
    try ctx.print("Added.\n", .{});
}
