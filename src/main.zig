//! djehuty command line: set up the terminal, then hand over to one command.

const std = @import("std");
const Io = std.Io;

const build_options = @import("build_options");
const Paths = @import("paths.zig").Paths;
const platform = @import("platform.zig");
const Ctx = @import("cli/ctx.zig").Ctx;
const ai = @import("cli/ai.zig");
const daemon_cmd = @import("cli/daemon_cmd.zig");
const doctor = @import("cli/doctor.zig");
const stats_cmd = @import("cli/stats.zig");
const settings = @import("cli/settings.zig");
const setup = @import("cli/setup.zig");

const help_text =
    \\djehuty - AI help in your terminal. Private by default.
    \\
    \\Usage:
    \\  djehuty init               Set up djehuty (3 questions)
    \\  djehuty ask <question>     Ask a question
    \\  djehuty cmd <request>      Turn plain English into a command (in the shell: Ctrl-G)
    \\  djehuty explain            Explain why the last command failed
    \\  djehuty chat               Chat in the terminal
    \\  djehuty config <action>    show | get <key> | set <key> <value> | path
    \\  djehuty key <action>       set <provider> | delete <provider> | status
    \\  djehuty daemon <action>    start | stop | restart | status
    \\  djehuty doctor             Check the setup. Shows what leaves this machine.
    \\  djehuty stats [days]       How much it typed for you. 7 days if not given.
    \\  djehuty version
    \\
    \\
++ keys_text;

const keys_text = if (platform.is_windows)
    \\In PowerShell:
    \\  Right arrow          accept the grey suggestion
    \\  Alt-F                accept one word
    \\  Down / Up            move in the menu
    \\  Tab                  insert the picked row, or the first one
    \\  Esc                  close the menu for this command line
    \\  Ctrl-G               turn the line you typed into a command
    \\
else
    \\In zsh:
    \\  Right arrow or End   accept the grey suggestion
    \\  Alt-F                accept one word
    \\  Ctrl-G               turn the line you typed into a command
    \\
    \\In bash the keys above work too, and:
    \\  Alt-G                put the best suggestion on the line
    \\
;

const Command = struct {
    name: []const u8,
    run: *const fn (*const Ctx) anyerror!void,
};

const commands = [_]Command{
    .{ .name = "help", .run = help },
    .{ .name = "--help", .run = help },
    .{ .name = "-h", .run = help },
    .{ .name = "version", .run = version },
    .{ .name = "--version", .run = version },
    .{ .name = "-V", .run = version },
    .{ .name = "init", .run = setup.run },
    .{ .name = "ask", .run = ai.ask },
    .{ .name = "cmd", .run = ai.cmd },
    .{ .name = "explain", .run = ai.explain },
    .{ .name = "chat", .run = ai.chat },
    .{ .name = "config", .run = settings.configCmd },
    .{ .name = "key", .run = settings.keyCmd },
    .{ .name = "daemon", .run = daemon_cmd.daemonCmd },
    .{ .name = "doctor", .run = doctor.run },
    .{ .name = "stats", .run = stats_cmd.run },
    .{ .name = "suggest", .run = daemon_cmd.suggest },
    // For the bash plugin.
    .{ .name = "record", .run = daemon_cmd.record },
    .{ .name = "fill", .run = daemon_cmd.fill },
};

fn help(ctx: *const Ctx) !void {
    try ctx.out.writeAll(help_text);
}

fn version(ctx: *const Ctx) !void {
    try ctx.print("djehuty {s}\n", .{build_options.version});
}

fn dispatch(ctx: *const Ctx, name: []const u8) anyerror!void {
    for (commands) |c| {
        if (std.mem.eql(u8, c.name, name)) return c.run(ctx);
    }
    return ctx.fail("unknown command '{s}'. Run: djehuty help", .{name});
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;

    var out_buf: [8192]u8 = undefined;
    // Streaming mode, so ">> file" adds at the end and doesn't overwrite the start.
    var out_writer: Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    var err_buf: [2048]u8 = undefined;
    var err_writer: Io.File.Writer = .initStreaming(.stderr(), io, &err_buf);
    const in_buf = try arena.alloc(u8, 64 * 1024);
    // Streaming mode, so "< file" goes on where the shell stopped reading.
    var in_reader = Io.File.stdin().readerStreaming(io, in_buf);

    const raw_args = try init.minimal.args.toSlice(arena);
    const args = try arena.alloc([]const u8, raw_args.len);
    for (raw_args, args) |a, *dst| dst.* = a;

    const ctx: Ctx = .{
        .gpa = init.gpa,
        .arena = arena,
        .io = io,
        .env = init.environ_map,
        .paths = try Paths.init(arena, init.environ_map),
        .out = &out_writer.interface,
        .err = &err_writer.interface,
        .in = &in_reader.interface,
        .args = if (args.len > 2) args[2..] else &.{},
    };

    const command = if (args.len > 1) args[1] else "help";
    var code: u8 = if (dispatch(&ctx, command)) 0 else |err| switch (err) {
        error.Reported => 1,
        error.Canceled => 130,
        else => blk: {
            // The reader is gone, like in `djehuty ask ... | head`.
            if (err == error.BrokenPipe or (err == error.WriteFailed and out_writer.err != null)) break :blk 0;
            ctx.err.print("djehuty: {s}\n", .{@errorName(err)}) catch {};
            break :blk 1;
        },
    };
    ctx.out.flush() catch {};
    // It's fine when the reader is gone, but tell the user about a full disk.
    if (code == 0) {
        if (out_writer.err) |cause| if (cause != error.BrokenPipe) {
            ctx.err.print("djehuty: can't write the output: {s}\n", .{@errorName(cause)}) catch {};
            code = 1;
        };
    }
    ctx.err.flush() catch {};
    return code;
}
