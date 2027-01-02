//! `djehuty init`: print the plugin of a shell, or run the setup.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;

const config = @import("../config.zig");
const llm = @import("../llm.zig");
const platform = @import("../platform.zig");
const plugin = @import("../plugin.zig");
const Shell = @import("../shell.zig").Shell;
const config_file = @import("config_file.zig");
const Ctx = @import("ctx.zig").Ctx;
const powershell = @import("powershell.zig");
const settings = @import("settings.zig");

const eql = std.mem.eql;
const Paths = @import("../paths.zig").Paths;
const Pairs = std.ArrayList([2][]const u8);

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
fn targetShell(ctx: *const Ctx) !?Shell {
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
    const under_home = home.len > 1 and (std.mem.eql(u8, path, home) or platform.below(path, home) != null);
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

    if (!try askAndSave(ctx, shell)) return;
    try askRc(ctx, shell);

    // Some systems load it by default, so the user may not know about it.
    const rc = try rcPath(ctx, shell);
    if (shell == .zsh and rcHas(ctx, rc, "zsh-autosuggestions")) try ctx.print(
        \\
        \\Warning: {s} loads zsh-autosuggestions too.
        \\Djehuty turns it off, because both write after the cursor. You can remove it from the file.
        \\
    , .{rc});

    try settings.printCloudNote(ctx);
    try ctx.print(
        \\
        \\Done. Config: {s}
        \\Next: open a new terminal (or run: exec {s}), then run: djehuty doctor
        \\
    , .{ ctx.paths.config_file, name });
}

/// Questions 1 and 2. Then saves the config and writes the plugin.
/// False when the input ended.
pub fn askAndSave(ctx: *const Ctx, shell: Shell) !bool {
    var pairs: Pairs = .empty;
    const needs_key = try askModel(ctx, &pairs) orelse return false;
    if (needs_key.len > 0) {
        try askKey(ctx, shell, needs_key);
    } else {
        try ctx.print("\n2/3  No API key needed.\n", .{});
    }

    try config_file.update(ctx, pairs.items);
    plugin.write(ctx.io, &ctx.paths, ctx.gpa) catch |err|
        return ctx.fail("can't write {s}: {s}", .{ ctx.paths.pluginFile(shell), @errorName(err) });
    return true;
}

/// Question 1. Fills `pairs` with the config to save.
/// Returns the provider that needs a key ("" for none), or null when the input ended.
fn askModel(ctx: *const Ctx, pairs: *Pairs) !?[]const u8 {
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

/// The variable that holds the key of `name`. The config file can name another one.
fn keyEnv(ctx: *const Ctx, name: []const u8) ![]const u8 {
    var diag: config.Diag = .{};
    const text = (config_file.readText(ctx) catch null) orelse "";
    const cfg = config.parse(ctx.arena, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidConfig => config.Config{ .providers = &config.builtin },
    };
    return if (cfg.find(name)) |p| p.api_key_env else "";
}

/// Question 2: the API key for `name`.
fn askKey(ctx: *const Ctx, shell: Shell, name: []const u8) !void {
    const env_name = try keyEnv(ctx, name);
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

/// A user with an empty home folder.
const User = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    env: std.process.Environ.Map,
    home: []const u8,

    fn init(self: *User) !void {
        self.arena = .init(testing.allocator);
        self.tmp = testing.tmpDir(.{});
        self.env = .init(testing.allocator);
        self.home = try self.tmp.dir.realPathFileAlloc(testing.io, ".", self.arena.allocator());
        try self.env.put("HOME", self.home);
    }

    fn deinit(self: *User) void {
        self.env.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn ctx(self: *User) !Ctx {
        return .{
            .gpa = testing.allocator,
            .arena = self.arena.allocator(),
            .io = testing.io,
            .env = &self.env,
            .paths = try Paths.init(self.arena.allocator(), &self.env),
            .out = undefined,
            .err = undefined,
            .in = undefined,
            .args = &.{},
        };
    }
};

test "init sets up the login shell, and refuses one we do not support" {
    if (platform.is_windows) return error.SkipZigTest;
    var user: User = undefined;
    try user.init();
    defer user.deinit();
    const ctx = try user.ctx();

    // No SHELL set, so use the default of the system.
    try testing.expectEqual(@as(?Shell, if (platform.is_mac) .zsh else .bash), try targetShell(&ctx));

    try user.env.put("SHELL", "/bin/zsh");
    try testing.expectEqual(@as(?Shell, .zsh), try targetShell(&ctx));
    try user.env.put("SHELL", "/usr/bin/bash");
    try testing.expectEqual(@as(?Shell, .bash), try targetShell(&ctx));
    try user.env.put("SHELL", "/usr/bin/fish");
    try testing.expectEqual(@as(?Shell, null), try targetShell(&ctx));

    // zsh is already set up: keep it.
    try user.tmp.dir.writeFile(testing.io, .{ .sub_path = ".zshrc", .data = "eval \"$(djehuty init zsh)\"\n" });
    try testing.expectEqual(@as(?Shell, .zsh), try targetShell(&ctx));
}

test "a bash that is too old is found" {
    if (platform.is_windows) return error.SkipZigTest;
    var user: User = undefined;
    try user.init();
    defer user.deinit();
    const ctx = try user.ctx();
    const arena = user.arena.allocator();

    // Each folder has a fake bash that only prints its version.
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{ .{ "3 2", "3.2" }, .{ "4 3", "4.3" }, .{ "4 4", null }, .{ "5 2", null }, .{ "?", null } }, 0..) |case, i| {
        const dir = try std.fmt.allocPrint(arena, "{d}", .{i});
        try user.tmp.dir.createDirPath(testing.io, dir);
        const file = try std.fs.path.join(arena, &.{ dir, "bash" });
        try user.tmp.dir.writeFile(testing.io, .{
            .sub_path = file,
            .data = try std.fmt.allocPrint(arena, "#!/bin/sh\necho '{s}'\n", .{case[0]}),
            .flags = .{ .permissions = @fromBackingInt(0o755) },
        });
        try user.env.put("SHELL", try std.fs.path.join(arena, &.{ user.home, file }));
        const got = try oldBash(&ctx);
        if (case[1]) |want| try testing.expectEqualStrings(want, got.?) else try testing.expect(got == null);
    }

    // With zsh as login shell the bash version doesn't matter.
    try user.env.put("SHELL", "/bin/zsh");
    try testing.expect(try oldBash(&ctx) == null);
}

test "init adds the PATH only when the shell can not find djehuty" {
    if (platform.is_windows) return error.SkipZigTest;
    var user: User = undefined;
    try user.init();
    defer user.deinit();
    const ctx = try user.ctx();
    const arena = user.arena.allocator();
    const bin = try std.fs.path.join(arena, &.{ user.home, ".local", "bin" });

    try user.env.put("PATH", bin);
    try testing.expectEqualStrings("export PATH=\"$HOME\"'/.local/bin':\"$PATH\"\n", try pathLine(&ctx, bin));
    // The shell must not run anything in the path. And "/home/me2" isn't inside "/home/me".
    try testing.expectEqualStrings("export PATH='/a'\\''$(b)':\"$PATH\"\n", try pathLine(&ctx, "/a'$(b)"));
    const other = try std.mem.concat(arena, u8, &.{ user.home, "2" });
    const want = try std.fmt.allocPrint(arena, "export PATH='{s}':\"$PATH\"\n", .{other});
    try testing.expectEqualStrings(want, try pathLine(&ctx, other));

    try user.tmp.dir.createDirPath(testing.io, ".local/bin");
    try user.tmp.dir.writeFile(testing.io, .{
        .sub_path = ".local/bin/djehuty",
        .data = "",
        .flags = .{ .permissions = @fromBackingInt(0o755) },
    });
    try testing.expectEqualStrings("", try pathLine(&ctx, bin));
}
