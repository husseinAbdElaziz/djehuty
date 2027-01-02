//! Learns the sub-commands and flags of a tool, from its help text or its man page.
//!
//! We only repeat a help command the user just ran, like "mytool --help".
//! "-h" and "help" don't count, because "du -h" and "tee help" do something else.
//! For a man page we run `man`, so we never start a tool the user didn't run.
//! The result goes to one file per tool.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;

const Daemon = @import("../daemon.zig").Daemon;
const help_text = @import("learn/help_text.zig");
const isName = help_text.isName;
const spec_file = @import("learn/spec_file.zig");
const menu = @import("../menu.zig");
const platform = @import("../platform.zig");
const files = @import("../files.zig");
const specs = @import("../specs.zig");
const wire = @import("../wire.zig");

const max_output = 256 * 1024;
/// A man page is bigger than a help text, the one of tmux is 280 KB.
const max_man = 2 * 1024 * 1024;
const man_program = "/usr/bin/man";
const max_file = 64 * 1024;
const max_subs = 2;
const give_up: Io.Duration = .fromSeconds(3);

/// These run another program, so we never repeat a line that starts with one.
const never = specs.wrappers ++ [_][]const u8{ "su", "nice", "watch", "xargs", "timeout" };

pub const HelpCmd = struct {
    tool: []const u8,
    /// The sub-commands between the tool and "--help".
    subs: [max_subs][]const u8 = undefined,
    n_subs: usize = 0,
};

/// "tool --help" and "tool sub --help". Null for anything else.
fn helpCmd(cmd: []const u8) ?HelpCmd {
    var words = std.mem.tokenizeScalar(u8, cmd, ' ');
    const tool = words.next() orelse return null;
    if (!isName(tool) or menu.inList(&never, tool)) return null;
    var out: HelpCmd = .{ .tool = tool };
    while (words.next()) |word| {
        if (words.peek() == null) return if (std.mem.eql(u8, word, "--help")) out else null;
        if (out.n_subs == max_subs or !isName(word)) return null;
        out.subs[out.n_subs] = word;
        out.n_subs += 1;
    }
    return null;
}

/// `prog_esc` is the program behind the first word of the command.
/// The shell sends it only for a help command, and not for an alias or a function.
pub fn onExecuted(d: *Daemon, exit_text: []const u8, cwd_esc: []const u8, cmd_esc: []const u8, prog_esc: []const u8) void {
    if (platform.is_windows or prog_esc.len == 0 or !d.cfg.learn) return;
    // We run the same help command again. Only when it worked, so nothing that failed or was stopped runs twice.
    if (!std.mem.eql(u8, exit_text, "0")) return;
    start(d, cwd_esc, cmd_esc, prog_esc) catch {};
}

const Job = struct {
    arena: std.heap.ArenaAllocator,
    argv: []const []const u8 = &.{},
    cwd: []const u8 = "/",
    tool: []const u8 = "",
    /// The sub-commands with spaces between them, like "remote add".
    path: []const u8 = "",
    /// Null => the env of the daemon.
    env: ?*const EnvMap = null,
    limit: usize = max_output,
    /// True when the text is a man page.
    man: bool = false,

    fn free(job: *Job, d: *Daemon) void {
        job.arena.deinit();
        d.gpa.destroy(job);
    }
};

fn start(d: *Daemon, cwd_esc: []const u8, cmd_esc: []const u8, prog_esc: []const u8) Allocator.Error!void {
    const job = try d.gpa.create(Job);
    job.* = .{ .arena = .init(d.gpa) };
    var started = false;
    defer if (!started) job.free(d);
    const arena = job.arena.allocator();

    const cmd = try wire.unescape(arena, cmd_esc);
    const prog = try wire.unescape(arena, prog_esc);
    const help = helpCmd(cmd) orelse return;
    if (!std.fs.path.isAbsolute(prog) or !std.mem.eql(u8, std.fs.path.basename(prog), help.tool)) return;
    // The built-in spec is better than what we can read from a help text.
    for (specs.commands) |c| {
        if (std.mem.eql(u8, c.name, help.tool)) return;
    }

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, prog);
    try argv.appendSlice(arena, help.subs[0..help.n_subs]);
    try argv.append(arena, "--help");
    job.argv = argv.items;
    job.cwd = try wire.unescape(arena, cwd_esc);
    job.tool = help.tool;
    job.path = try std.mem.join(arena, " ", help.subs[0..help.n_subs]);
    // Its own task, so the shell doesn't wait for the program.
    d.group.concurrent(d.io, run, .{ d, job }) catch return;
    started = true;
}

/// Reads the man page of a tool we know nothing about, once per tool and in the background.
/// `man` only reads a file, so the tool itself doesn't run.
fn askMan(d: *Daemon, tool: []const u8) void {
    const io = d.io;
    const id = std.hash.Wyhash.hash(0, tool);
    if (!firstAsk(d, id, false)) return;
    // Only for a program in PATH, so a typo doesn't start `man`.
    d.commands_mutex.lockUncancelable(io);
    const known = std.sort.binarySearch([]const u8, d.commandNames(), tool, orderName) != null;
    d.commands_mutex.unlock(io);
    if (known and firstAsk(d, id, true)) startMan(d, tool) catch {};
}

/// False when we asked for this tool before. With `mark` it counts as asked from now on.
fn firstAsk(d: *Daemon, id: u64, mark: bool) bool {
    d.asked_mutex.lockUncancelable(d.io);
    defer d.asked_mutex.unlock(d.io);
    const asked = d.man_asked[0..@min(d.man_asked_n, d.man_asked.len)];
    if (std.mem.indexOfScalar(u64, asked, id) != null) return false;
    if (mark) {
        // When it's full, the oldest one goes, so that tool is asked once more.
        d.man_asked[d.man_asked_n % d.man_asked.len] = id;
        d.man_asked_n += 1;
    }
    return true;
}

fn orderName(name: []const u8, item: []const u8) std.math.Order {
    return std.mem.order(u8, name, item);
}

fn startMan(d: *Daemon, tool: []const u8) Allocator.Error!void {
    const job = try d.gpa.create(Job);
    job.* = .{ .arena = .init(d.gpa), .limit = max_man, .man = true };
    var started = false;
    defer if (!started) job.free(d);
    const arena = job.arena.allocator();

    const env = try arena.create(EnvMap);
    env.* = try d.env.clone(arena);
    // No pager, and wide lines, so a flag and its text stay on one line.
    try env.put("MANPAGER", "cat");
    try env.put("PAGER", "cat");
    try env.put("MANWIDTH", "200");
    // Only the sections for programs, not the C function with the same name.
    try env.put("MANSECT", "1:8");
    job.env = env;
    job.tool = try arena.dupe(u8, tool);
    job.argv = try arena.dupe([]const u8, &.{ man_program, job.tool });
    d.group.concurrent(d.io, run, .{ d, job }) catch return;
    started = true;
}

fn run(d: *Daemon, job: *Job) void {
    defer job.free(d);
    const arena = job.arena.allocator();
    const io = d.io;
    const file = std.fs.path.join(arena, &.{ d.paths.specs_dir, job.tool }) catch return;
    if (!job.man and upToDate(arena, io, file, job.argv[0], job.path)) return;
    const res = std.process.run(arena, io, .{
        .argv = job.argv,
        // The same folder as the user's run, because some tools show other help in a project.
        .cwd = .{ .path = job.cwd },
        .environ_map = job.env,
        .stdout_limit = .limited(job.limit),
        .stderr_limit = .limited(max_output),
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = give_up, .clock = .awake }) },
    }) catch return;
    // Some tools print their help as an error.
    const text = if (std.mem.trim(u8, res.stdout, " \t\r\n").len > 0) res.stdout else res.stderr;
    var help = help_text.parseHelp(arena, job.tool, text) catch return;
    // A man page is full of sentences, so a "command" there can be any word.
    if (job.man) help.subs = &.{};
    // One line that looks like a flag can be anything.
    if (help.subs.len + help.flags.len < 2) return;

    d.learn_mutex.lockUncancelable(io);
    defer d.learn_mutex.unlock(io);
    const old = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(max_file + 1)) catch |err| switch (err) {
        error.FileNotFound => "",
        // We can't read what we learned before, so don't write over it.
        else => return,
    };
    // The help of the tool came first, and it is better than the man page.
    if (job.man and old.len > 0) return;
    var new = spec_file.merge(arena, old, job.path, help) catch return;
    if (job.man) new = std.mem.concat(arena, u8, &.{ new, spec_file.from_man ++ "\n" }) catch return;
    if (new.len > max_file) return;
    Io.Dir.cwd().createDirPath(io, d.paths.specs_dir) catch {};
    files.writeChanged(d.gpa, io, file, new) catch {};
}

/// True when we already read this help, and the program didn't change since.
/// So a help command you run often is not repeated every time.
fn upToDate(arena: Allocator, io: Io, file: []const u8, prog: []const u8, path: []const u8) bool {
    const ours = Io.Dir.cwd().statFile(io, file, .{}) catch return false;
    const theirs = Io.Dir.cwd().statFile(io, prog, .{}) catch return false;
    // An upgrade can bring a program with an old date, so look at both times.
    if (@max(theirs.mtime.nanoseconds, theirs.ctime.nanoseconds) > ours.mtime.nanoseconds) return false;
    const text = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(max_file + 1)) catch return false;
    return spec_file.hasRows(text, path);
}

/// The spec we learned for the tool on this line, as a list of one.
/// Null when the tool has a built-in spec, or we know nothing about it.
pub fn specFor(arena: Allocator, d: *Daemon, src: menu.Sources, line: []const u8) Allocator.Error!?[]const specs.Cmd {
    if (platform.is_windows or !d.cfg.learn) return null;
    const ctx = specs.contextIn(specs.commands, line);
    if (ctx.cmd != null or ctx.where == .nothing or ctx.where == .command or !isName(ctx.root)) return null;
    const file = try std.fs.path.join(arena, &.{ d.paths.specs_dir, ctx.root });
    const text = src.read(arena, file) orelse {
        askMan(d, ctx.root);
        return null;
    };
    const list = try arena.alloc(specs.Cmd, 1);
    list[0] = try spec_file.load(arena, ctx.root, text) orelse return null;
    return list;
}

test "only a plain help command is repeated" {
    const top = helpCmd("mytool --help").?;
    try testing.expectEqualStrings("mytool", top.tool);
    try testing.expectEqual(@as(usize, 0), top.n_subs);

    const sub = helpCmd("mytool remote add --help").?;
    try testing.expectEqual(@as(usize, 2), sub.n_subs);
    try testing.expectEqualStrings("add", sub.subs[1]);
    // A row taken from the menu leaves a space at the end.
    try testing.expect(helpCmd(" mytool --help ") != null);

    for ([_][]const u8{
        "mytool",
        "mytool --help --all",
        "mytool run",
        "mytool --force --help",
        "mytool a b c --help",
        "./mytool --help",
        "/usr/bin/mytool --help",
        "mytool --help | less",
        "mytool $(id) --help",
        "mytool 'a b' --help",
        "FOO=1 mytool --help",
        // These don't ask for help: "du -h" shows sizes, "tee help" writes a file.
        "du -h",
        "mytool remote -h",
        "tee help",
        "mytool help",
        // These would run another program.
        "sudo mytool --help",
        "env mytool --help",
        "xargs --help",
    }) |cmd| try testing.expect(helpCmd(cmd) == null);
}
