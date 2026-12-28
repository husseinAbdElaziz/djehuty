//! Learns the sub-commands and flags of a tool, from its help text or its man page.
//!
//! We only repeat a help command the user just ran, like "mytool --help".
//! "-h" and "help" don't count, because "du -h" and "tee help" do something else.
//! For a man page we run `man`, so we never start a tool the user didn't run.
//! The result goes to one file per tool.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const EnvMap = std.process.Environ.Map;

const Daemon = @import("../daemon.zig").Daemon;
const menu = @import("../menu.zig");
const shell_words = @import("../menu/shell_words.zig");
const platform = @import("../platform.zig");
const plugin = @import("../plugin.zig");
const specs = @import("../specs.zig");
const wire = @import("../wire.zig");

const max_output = 256 * 1024;
/// A man page is bigger than a help text, the one of tmux is 280 KB.
const max_man = 2 * 1024 * 1024;
const man_program = "/usr/bin/man";
const max_file = 64 * 1024;
/// Max sub-commands, and max flags, from one help text.
const max_rows = 300;
const max_desc = 80;
const max_subs = 2;
const give_up: Io.Duration = .fromSeconds(3);

/// These run another program, so we never repeat a line that starts with one.
const never = [_][]const u8{ "sudo", "doas", "su", "env", "time", "nice", "nohup", "exec", "command", "builtin", "noglob", "nocorrect", "watch", "xargs", "timeout" };

pub const HelpCmd = struct {
    tool: []const u8,
    /// The sub-commands between the tool and "--help".
    subs: [max_subs][]const u8 = undefined,
    n_subs: usize = 0,
};

/// "tool --help" and "tool sub --help". Null for anything else.
pub fn helpCmd(cmd: []const u8) ?HelpCmd {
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

/// A plain word: no path, no flag, nothing the shell reads in a special way.
fn isName(word: []const u8) bool {
    if (word.len == 0 or word.len > 40 or !std.ascii.isAlphanumeric(word[0])) return false;
    for (word) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._:+-", c) == null) return false;
    }
    return true;
}

fn isFlag(word: []const u8) bool {
    if (word.len < 2 or word.len > 40 or word[0] != '-') return false;
    const name = std.mem.trimStart(u8, word, "-");
    return word.len - name.len <= 2 and (name.len == 1 or isName(name));
}

/// `prog_esc` is the program behind the first word of the command.
/// The shell sends it only for a help command, and not for an alias or a function.
pub fn onExecuted(d: *Daemon, cwd_esc: []const u8, cmd_esc: []const u8, prog_esc: []const u8) void {
    if (platform.is_windows or prog_esc.len == 0 or !d.cfg.learn) return;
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
    d.learn_mutex.lockUncancelable(d.io);
    defer d.learn_mutex.unlock(d.io);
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
    var help = parseHelp(arena, job.tool, text) catch return;
    // A man page is full of sentences, so a "command" there can be any word.
    if (job.man) help.subs = &.{};
    // One line that looks like a flag can be anything.
    if (help.subs.len + help.flags.len < 2) return;

    d.learn_mutex.lockUncancelable(io);
    defer d.learn_mutex.unlock(io);
    const old = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(max_file)) catch "";
    // The help of the tool came first, and it is better than the man page.
    if (job.man and old.len > 0) return;
    var new = merge(arena, old, job.path, help) catch return;
    if (job.man) new = std.mem.concat(arena, u8, &.{ new, from_man ++ "\n" }) catch return;
    if (new.len > max_file) return;
    Io.Dir.cwd().createDirPath(io, d.paths.specs_dir) catch {};
    plugin.writeOne(io, file, new, d.gpa) catch {};
}

/// A row that says: the top rows of this file come from the man page.
/// The help of the tool replaces them, and takes this row away.
const from_man = "m";

/// True when we already read this help, and the program didn't change since.
/// So a help command you run often is not repeated every time.
pub fn upToDate(arena: Allocator, io: Io, file: []const u8, prog: []const u8, path: []const u8) bool {
    const ours = Io.Dir.cwd().statFile(io, file, .{}) catch return false;
    const theirs = Io.Dir.cwd().statFile(io, prog, .{}) catch return false;
    // An upgrade can bring a program with an old date, so look at both times.
    if (@max(theirs.mtime.nanoseconds, theirs.ctime.nanoseconds) > ours.mtime.nanoseconds) return false;
    const text = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(max_file)) catch return false;
    return hasRows(text, path);
}

pub fn hasRows(text: []const u8, path: []const u8) bool {
    var found = false;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (path.len == 0 and std.mem.eql(u8, line, from_man)) return false;
        const f = wire.split(line);
        if (f.get(0).len == 1 and std.mem.eql(u8, f.get(1), path)) found = true;
    }
    return found;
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
    list[0] = try load(arena, ctx.root, text) orelse return null;
    return list;
}

pub const Sub = struct { name: []const u8, desc: []const u8 = "" };
pub const Flag = struct { names: []const []const u8, takes_arg: bool = false, desc: []const u8 = "" };
pub const Help = struct { subs: []const Sub = &.{}, flags: []const Flag = &.{} };

/// Reads sub-commands and flags from a help text. Help texts have no fixed form,
/// so this only takes the lines it is sure about.
pub fn parseHelp(arena: Allocator, tool: []const u8, raw: []const u8) Allocator.Error!Help {
    const text = try plain(arena, raw);
    var subs: std.ArrayList(Sub) = .empty;
    var flags: std.ArrayList(Flag) = .empty;
    // Some tools group their sub-commands under their own headings, like "Set up" and "Every day".
    // We only guess there when no heading says "Commands".
    const guess = !hasCommandsHeading(text);
    var block: Block = if (guess) .guess else .none;
    // Where the sub-commands of this block start in `subs`.
    var block_at: usize = 0;
    // The indent of the sub-commands in this block, a line further right is the rest of a description.
    var sub_indent: ?usize = null;
    // The indent of the line above, when that line is plain text.
    var text_above: ?usize = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |full| {
        const line = std.mem.trim(u8, full, " \t\r");
        const above = text_above;
        text_above = null;
        if (line.len == 0) continue;
        const indented = full[0] == ' ' or full[0] == '\t';
        if (!indented) {
            dropWeakGuess(&subs, block, block_at);
            block = if (isCommandsHeading(line)) .commands else if (guess and !noCommandsUnder(line)) .guess else .none;
            block_at = subs.items.len;
            sub_indent = null;
            continue;
        }
        const indent = std.mem.indexOfNone(u8, full, " \t").?;
        if (line[0] == '-') {
            // The rest of a sentence, like "-l) is given." in a man page.
            if (above == indent) {
                text_above = indent;
                continue;
            }
            if (flags.items.len == max_rows) continue;
            var flag = try flagLine(arena, line) orelse continue;
            if (flag.desc.len == 0) flag.desc = try clean(arena, nextLineText(lines.rest(), indent));
            if (!hasFlag(flags.items, flag.names[0])) try flags.append(arena, flag);
            continue;
        }
        text_above = indent;
        if (block != .none and subs.items.len < max_rows and (sub_indent orelse indent) == indent) {
            const sub = try subLine(arena, tool, line) orelse continue;
            // A guess needs more: a description, and a name that starts with a letter.
            if (block == .guess and (sub.desc.len == 0 or !std.ascii.isLower(sub.name[0]))) continue;
            sub_indent = indent;
            for (subs.items) |s| {
                if (std.mem.eql(u8, s.name, sub.name)) break;
            } else try subs.append(arena, sub);
        }
    }
    dropWeakGuess(&subs, block, block_at);
    return .{ .subs = subs.items, .flags = flags.items };
}

/// What the lines under a heading can be.
const Block = enum {
    /// Under "Commands:". Every line that looks like one counts.
    commands,
    /// Under another heading. Maybe sub-commands.
    guess,
    none,
};

/// One line that looks like a sub-command is not enough for a guess.
fn dropWeakGuess(subs: *std.ArrayList(Sub), block: Block, block_at: usize) void {
    if (block == .guess and subs.items.len - block_at < 2) subs.shrinkRetainingCapacity(block_at);
}

fn isCommandsHeading(line: []const u8) bool {
    return isHeading(line) and std.ascii.findIgnoreCase(line, "command") != null;
}

fn hasCommandsHeading(text: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |full| {
        if (full[0] != ' ' and full[0] != '\t' and isCommandsHeading(std.mem.trim(u8, full, " \t\r"))) return true;
    }
    return false;
}

/// Headings like "Options:" and "Examples:". What is under them has names too, but no sub-commands.
fn noCommandsUnder(heading: []const u8) bool {
    for ([_][]const u8{ "option", "flag", "argument", "example", "environment", "variable", "usage", "topic", "format", "exit", "note", "see also" }) |word| {
        if (std.ascii.findIgnoreCase(heading, word) != null) return true;
    }
    return false;
}

fn hasFlag(flags: []const Flag, name: []const u8) bool {
    for (flags) |f| {
        if (menu.inList(f.names, name)) return true;
    }
    return false;
}

/// "Commands:", "Available Commands:", "COMMANDS"
fn isHeading(line: []const u8) bool {
    if (line[line.len - 1] == ':') return true;
    for (line) |c| {
        if (std.ascii.isLower(c)) return false;
    }
    return true;
}

/// The text of the next line, when it is not a flag itself. Some tools put the description there.
/// After an empty line it must start further right than the flag, which starts at `indent`.
fn nextLineText(rest: []const u8, indent: usize) []const u8 {
    var full = std.mem.sliceTo(rest, '\n');
    var min: usize = 1;
    if (std.mem.trim(u8, full, " \t\r").len == 0 and full.len < rest.len) {
        full = std.mem.sliceTo(rest[full.len + 1 ..], '\n');
        min = indent + 1;
    }
    const line = std.mem.trim(u8, full, " \t\r");
    const at = std.mem.indexOfNone(u8, full, " \t") orelse return "";
    return if (line.len > 0 and line[0] != '-' and at >= min) line else "";
}

/// A flag name ends here. The ":" is for "--raw-output / -r:".
const name_end = " \t,=<[|:";

/// "-f, --file <path>   Read from a file" and the other common forms.
fn flagLine(arena: Allocator, line: []const u8) Allocator.Error!?Flag {
    var names: std.ArrayList([]const u8) = .empty;
    var takes_arg = false;
    var i: usize = 0;
    while (i < line.len and line[i] == '-') {
        const from = i;
        while (i < line.len and std.mem.indexOfScalar(u8, name_end, line[i]) == null) i += 1;
        var name = line[from..i];
        // "--[no-]color" is written as one flag.
        if (std.mem.startsWith(u8, line[from..], "--[no-]")) {
            i = from + "--[no-]".len;
            while (i < line.len and std.mem.indexOfScalar(u8, name_end, line[i]) == null) i += 1;
            name = try std.fmt.allocPrint(arena, "--{s}", .{line[from + "--[no-]".len .. i]});
        }
        if (!isFlag(name)) return null;
        if (names.items.len < 3) try names.append(arena, name);

        // The value: "=FILE", " <file>", " FILE" or " string". "[=WHEN]" can be left out.
        if (i < line.len and (line[i] == '=' or line[i] == '<')) takes_arg = true;
        if (i < line.len and line[i] != ' ' and line[i] != ',' and line[i] != '|') i = wordEnd(line, i);
        if (isValue(line, i)) {
            takes_arg = takes_arg or line[i + 1] != '[';
            i = wordEnd(line, i + 1);
        }
        // More names: ", --file", " | --file", " / --file", " --file".
        const next = std.mem.trimStart(u8, line[i..], ", |/");
        if (next.len == 0 or next[0] != '-' or std.mem.startsWith(u8, line[i..], "  ") or line[i] == '\t') break;
        i = line.len - next.len;
    }
    if (names.items.len == 0) return null;
    return .{ .names = names.items, .takes_arg = takes_arg, .desc = try clean(arena, line[i..]) };
}

/// True when the word after the space at `i` is the value of the flag,
/// and not the start of the description.
fn isValue(line: []const u8, i: usize) bool {
    if (i + 1 >= line.len or line[i] != ' ' or line[i + 1] == ' ' or line[i + 1] == '\t' or line[i + 1] == '-') return false;
    const end = wordEnd(line, i + 1);
    return end == line.len or line[end] == ',' or line[end] == '\t' or std.mem.startsWith(u8, line[end..], "  ");
}

fn wordEnd(line: []const u8, from: usize) usize {
    var i = from;
    while (i < line.len and line[i] != ' ' and line[i] != '\t' and line[i] != ',') i += 1;
    return i;
}

/// "build, b    Compile the project" and "mytool add <name>   Add one".
fn subLine(arena: Allocator, tool: []const u8, line: []const u8) Allocator.Error!?Sub {
    var rest = line;
    if (std.mem.startsWith(u8, rest, tool) and rest.len > tool.len and rest[tool.len] == ' ') rest = rest[tool.len + 1 ..];
    const end = wordEnd(rest, 0);
    const name = rest[0..end];
    if (!isName(name) or std.ascii.isUpper(name[0])) return null;
    // After the name: other names, "<what it takes>", then the description after 2 spaces.
    var i = end;
    var plain_words: usize = 0;
    while (i < rest.len and !std.mem.startsWith(u8, rest[i..], "  ") and rest[i] != '\t') {
        const all = std.mem.trimStart(u8, rest[i..], ", |");
        if (all.len == 0) break;
        const word = all[0..wordEnd(all, 0)];
        const known = all[0] == '<' or all[0] == '[' or (rest[i] != ' ' and isName(word));
        if (!known) {
            // "install claude     Connect your agent": a word or two that the command takes.
            // More of them is a sentence.
            if (plain_words == 2 or !isName(word) or !std.ascii.isAlphanumeric(word[word.len - 1])) return null;
            plain_words += 1;
        }
        i = rest.len - all.len + word.len;
    }
    // And so are plain words with no description after them.
    if (plain_words > 0 and std.mem.trim(u8, rest[i..], " \t").len == 0) return null;
    return .{ .name = name, .desc = try clean(arena, rest[i..]) };
}

/// Without colors and without the bold of man pages.
fn plain(arena: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, raw.len);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c == 0x1b and i + 1 < raw.len and raw[i + 1] == '[') {
            i += 2;
            while (i < raw.len and (raw[i] < '@' or raw[i] > '~')) i += 1;
        } else if (c == 0x08) {
            // Bold is a letter, a backspace and the letter again. A letter can be many bytes.
            while (out.pop()) |gone| {
                if (gone & 0xC0 != 0x80) break;
            }
        } else if (c == '\n' or c == '\t' or c >= ' ') {
            out.appendAssumeCapacity(c);
        }
    }
    return out.items;
}

/// One short line that is safe to store and to show.
fn clean(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const body = std.mem.trim(u8, text, " \t\r");
    var end = @min(body.len, max_desc);
    // Don't cut a letter in two.
    while (end > 0 and end < body.len and (body[end] & 0xC0) == 0x80) end -= 1;
    if (!std.unicode.utf8ValidateSlice(body[0..end])) return "";
    const out = try arena.dupe(u8, body[0..end]);
    for (out) |*c| {
        if (c.* < ' ' or c.* == 0x7f) c.* = ' ';
    }
    return out;
}

/// The file text with the rows of `path` replaced by `help`.
/// Rows: "s", path, name, description. And: "f", path, "1" if it takes a value, names, description.
pub fn merge(arena: Allocator, old: []const u8, path: []const u8, help: Help) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, old, '\n');
    while (lines.next()) |line| {
        const f = wire.split(line);
        if (std.mem.eql(u8, f.get(1), path)) continue;
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    for (help.subs) |s| {
        try out.print(arena, "s\t{s}\t{s}\t{s}\n", .{ path, s.name, s.desc });
    }
    for (help.flags) |f| {
        try out.print(arena, "f\t{s}\t{d}\t", .{ path, @intFromBool(f.takes_arg) });
        for (f.names, 0..) |name, i| {
            if (i > 0) try out.append(arena, ' ');
            try out.appendSlice(arena, name);
        }
        try out.print(arena, "\t{s}\n", .{f.desc});
    }
    return out.items;
}

const Node = struct {
    name: []const u8,
    desc: []const u8 = "",
    subs: std.ArrayList(*Node) = .empty,
    opts: std.ArrayList(specs.Opt) = .empty,

    fn child(self: *Node, arena: Allocator, name: []const u8) Allocator.Error!*Node {
        for (self.subs.items) |sub| {
            if (std.mem.eql(u8, sub.name, name)) return sub;
        }
        const new = try arena.create(Node);
        new.* = .{ .name = name };
        try self.subs.append(arena, new);
        return new;
    }

    fn cmd(self: *const Node, arena: Allocator) Allocator.Error!specs.Cmd {
        const subs = try arena.alloc(specs.Cmd, self.subs.items.len);
        for (self.subs.items, subs) |sub, *out| out.* = try sub.cmd(arena);
        return .{ .name = self.name, .desc = self.desc, .subs = subs, .opts = self.opts.items };
    }
};

/// Builds the spec from the file text. Null when it has nothing we can use.
/// Every name is checked again, because it goes on the command line.
pub fn load(arena: Allocator, tool: []const u8, text: []const u8) Allocator.Error!?specs.Cmd {
    var root: Node = .{ .name = tool };
    var rows: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    row: while (lines.next()) |line| {
        const f = wire.split(line);
        var node = &root;
        var path = std.mem.tokenizeScalar(u8, f.get(1), ' ');
        while (path.next()) |name| {
            if (!isName(name)) continue :row;
            node = try node.child(arena, name);
        }
        if (std.mem.eql(u8, f.get(0), "s")) {
            if (!isName(f.get(2))) continue;
            const sub = try node.child(arena, f.get(2));
            if (f.get(3).len > 0) sub.desc = try clean(arena, f.get(3));
        } else if (std.mem.eql(u8, f.get(0), "f")) {
            var names: std.ArrayList([]const u8) = .empty;
            var all = std.mem.tokenizeScalar(u8, f.get(3), ' ');
            while (all.next()) |name| {
                if (isFlag(name) and shell_words.isSafe(name)) try names.append(arena, name);
            }
            if (names.items.len == 0) continue;
            try node.opts.append(arena, .{ .names = names.items, .desc = try clean(arena, f.get(4)), .takes_arg = std.mem.eql(u8, f.get(2), "1") });
        } else continue;
        rows += 1;
    }
    if (rows == 0) return null;
    return try root.cmd(arena);
}
