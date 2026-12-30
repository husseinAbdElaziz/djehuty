//! `djehuty doctor`: check the setup and say what leaves this machine.

const std = @import("std");

const build_options = @import("build_options");
const apple = @import("../llm/apple.zig");
const config = @import("../config.zig");
const llm = @import("../llm.zig");
const platform = @import("../platform.zig");
const Shell = @import("../shell.zig").Shell;
const config_file = @import("config_file.zig");
const Ctx = @import("ctx.zig").Ctx;
const daemon_cmd = @import("daemon_cmd.zig");
const settings = @import("settings.zig");
const setup = @import("setup.zig");

pub fn run(ctx: *const Ctx) !void {
    var problems: usize = 0;
    try ctx.print("djehuty {s}\n\n", .{build_options.version});

    const has_config = (try config_file.readText(ctx)) != null;
    try ctx.print("config     {s}{s}\n", .{ ctx.paths.config_file, if (has_config) "" else " (not there yet, using defaults)" });

    const cfg = config_file.load(ctx) catch |err| switch (err) {
        error.Reported => {
            try ctx.print("\n1 problem. Fix the config file first.\n", .{});
            return error.Reported;
        },
        else => return err,
    };
    const provider = cfg.active() orelse return ctx.fail("provider '{s}' isn't defined", .{cfg.provider});
    try ctx.print("provider   {s} ({s})\n", .{ provider.name, switch (provider.kind) {
        .none => "AI is off",
        .cli => "a program on " ++ platform.this_machine,
        else => if (provider.isLocal()) "on " ++ platform.this_machine else "cloud",
    } });

    switch (provider.kind) {
        .apple => problems += try checkApple(ctx, cfg),
        .anthropic, .openai => problems += try checkKey(ctx, provider),
        .cli => try ctx.print("command    {s}\n", .{provider.command}),
        // Not a problem, djehuty works without a model.
        .none => try ctx.print("           Suggestions from your history work. Add a model with: djehuty init\n", .{}),
    }

    if (daemon_cmd.stat(ctx)) |s| {
        try ctx.print("daemon     running (pid {s}), {s} commands known, {s} us per suggestion\n", .{ s.pid, s.commands, s.avg_us });
    } else {
        try ctx.print("daemon     not running (it starts when you open a shell)\n", .{});
    }

    var loaded = false;
    for (std.enums.values(Shell)) |shell| {
        const rc = try setup.rcPath(ctx, shell);
        if (!setup.rcLoadsUs(ctx, rc, shell)) continue;
        loaded = true;
        try ctx.print("shell      loaded from {s}\n", .{rc});
        // Only the plugin knows this. Djehuty works, so it doesn't count as a problem.
        const autosuggest_off = ctx.env.get("DJEHUTY_AUTOSUGGEST_OFF") orelse "";
        if (!platform.is_windows and shell == .zsh and autosuggest_off.len > 0) {
            try ctx.print("           Warning: zsh-autosuggestions is loaded too. Djehuty turned it off, because both write after the cursor.\n", .{});
            try ctx.print("           You can remove it from your .zshrc.\n", .{});
        }
        if (!platform.is_windows and shell == .bash) if (try setup.oldBash(ctx)) |v| {
            problems += 1;
            try ctx.print("           NOT WORKING. Your bash is {s}, and djehuty needs bash 4.4 or newer.\n", .{v});
        };
    }
    if (!loaded) {
        problems += 1;
        try ctx.print("shell      NOT SET UP. Run: djehuty init\n", .{});
    } else if (platform.is_windows) {
        problems += try checkWindow(ctx);
    }

    try privacy(ctx, cfg, provider);

    if (problems > 0) {
        try ctx.print("\n{d} problem{s} found.\n", .{ problems, if (problems == 1) "" else "s" });
        return error.Reported;
    }
    try ctx.print("\nAll good.\n", .{});
}

/// Does this PowerShell window show suggestions? Only the plugin knows, and it tells us in the environment.
/// Returns the number of problems found.
fn checkWindow(ctx: *const Ctx) !usize {
    if (ctx.env.get("DJEHUTY_PWSH") == null) {
        try ctx.print("window     NO SUGGESTIONS. Djehuty isn't loaded in this window. It needs PowerShell 7.4 or newer, so type: pwsh\n", .{});
    } else if (ctx.env.get("DJEHUTY_PWSH_ERROR")) |why| {
        try ctx.print("window     NOT WORKING. {s}\n", .{why});
    } else {
        try ctx.print("window     shows suggestions\n", .{});
        return 0;
    }
    return 1;
}

/// Returns the number of problems found.
fn checkKey(ctx: *const Ctx, provider: *const config.Provider) !usize {
    try ctx.print("model      {s}\n", .{provider.model});
    try ctx.print("endpoint   {s}\n", .{provider.base_url});
    const key = try settings.keyStatus(ctx, provider);
    try ctx.print("key        {s}\n", .{key.text});
    return @intFromBool(key.missing);
}

/// Returns the number of problems found.
fn checkApple(ctx: *const Ctx, cfg: *const config.Config) !usize {
    if (!platform.is_mac) {
        try ctx.print("model      NOT HERE. The Apple model needs a Mac. Pick another one with: djehuty init\n", .{});
        return 1;
    }
    const path = try apple.findHelper(ctx.arena, ctx.io, ctx.env) orelse {
        try ctx.print("helper     MISSING. '{s}' must sit next to djehuty.\n", .{apple.helper_name});
        return 1;
    };
    var engine = llm.Engine.init(ctx.gpa, ctx.io, ctx.env, cfg);
    defer engine.deinit();
    var diag: llm.Diag = .{};
    const ready = engine.apple_helper.available(ctx.arena, &diag) catch false;
    if (ready) {
        try ctx.print("model      Apple on-device model is ready\n", .{});
    } else {
        try ctx.print("model      NOT READY. {s}\n", .{diag.message()});
    }
    try ctx.print("helper     {s}\n", .{path});
    return @intFromBool(!ready);
}

fn privacy(ctx: *const Ctx, cfg: *const config.Config, provider: *const config.Provider) !void {
    try ctx.print("\nWhat leaves " ++ platform.this_machine ++ ":\n", .{});
    if (provider.kind == .none) {
        try ctx.print("  Nothing. No AI model is set up.\n", .{});
    } else if (provider.isLocal()) {
        const is_apple = provider.kind == .apple;
        try ctx.print("  Nothing, as long as {s} is a model on " ++ platform.this_machine ++ ".\n", .{if (is_apple) "Apple Intelligence" else provider.base_url});
        if (!is_apple) {
            try ctx.print("  A local proxy that forwards to a cloud is NOT covered.\n", .{});
            try ctx.print("  This is private only while your own server holds that port. When it isn't running,\n", .{});
            try ctx.print("  another user of this machine can listen there and get the text.\n", .{});
            try ctx.print("  The server is told: the line you type, the folder path, file names in it, the git branch, your last 5 commands.\n", .{});
            try ctx.print("  While you write a commit message or name a new branch, it is also told the changes that git is about to commit.\n", .{});
            try ctx.print("  Secrets in that text are hidden first: {s}\n", .{if (cfg.redact) "yes" else "NO (privacy.redact = false)"});
        }
    } else {
        if (provider.kind == .cli) {
            try ctx.print("  ask, cmd, explain, chat: your text goes to this program: {s}\n", .{provider.command});
            try ctx.print("  Where the program sends it is up to the program. Djehuty can't see that.\n", .{});
        } else {
            try ctx.print("  ask, cmd, explain, chat: your text goes to {s}\n", .{provider.base_url});
        }
        try ctx.print("  The folder path isn't sent with it.\n", .{});
        try ctx.print("  explain also sends what the failed command printed, when it can read the screen (tmux, Rex).\n", .{});
        try ctx.print("  Secrets in that text are hidden first: {s}\n", .{if (cfg.redact) "yes" else "NO (privacy.redact = false)"});
        try ctx.print("  What you type at the prompt: {s}\n", .{
            if (!cfg.suggest_ai or !cfg.suggest_enabled)
                "never sent"
            else if (cfg.cloud_suggestions)
                "SENT while you type, with the folder path and your last 5 commands (privacy.cloud_suggestions = true)"
            else
                "never sent (suggestions use history only)",
        });
        try ctx.print("  Your git changes: {s}\n", .{
            if (!cfg.suggest_ai or !cfg.suggest_enabled or !cfg.seesChanges(provider))
                "never sent"
            else
                "SENT when you write a commit message or name a new branch (privacy.cloud_changes = true)",
        });
    }
    if (cfg.project_notes and provider.kind != .none and provider.kind != .apple) {
        try ctx.print("  The AGENTS.md or CLAUDE.md of the project goes along too (privacy.project_notes = true)\n", .{});
    }
    try ctx.print("  No telemetry. No account.\n", .{});
}
