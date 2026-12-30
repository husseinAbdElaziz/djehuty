//! Reads the sub-commands and flags out of a help text or a man page.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const menu = @import("../../menu.zig");

/// Max sub-commands, and max flags, from one help text.
const max_rows = 300;
const max_desc = 80;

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

/// A plain word: no path, no flag, nothing the shell reads in a special way.
pub fn isName(word: []const u8) bool {
    if (word.len == 0 or word.len > 40 or !std.ascii.isAlphanumeric(word[0])) return false;
    for (word) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._:+-", c) == null) return false;
    }
    return true;
}

pub fn isFlag(word: []const u8) bool {
    if (word.len < 2 or word.len > 40 or word[0] != '-') return false;
    const name = std.mem.trimStart(u8, word, "-");
    return word.len - name.len <= 2 and (name.len == 1 or isName(name));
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
pub fn clean(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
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

fn expectFlag(help: Help, name: []const u8, takes_arg: bool, desc: []const u8) !void {
    for (help.flags) |f| {
        if (!menu.inList(f.names, name)) continue;
        try testing.expectEqual(takes_arg, f.takes_arg);
        try testing.expectEqualStrings(desc, f.desc);
        return;
    }
    std.debug.print("no flag {s}\n", .{name});
    return error.NoFlag;
}

fn expectSub(help: Help, name: []const u8, desc: []const u8) !void {
    for (help.subs) |s| {
        if (!std.mem.eql(u8, s.name, name)) continue;
        return testing.expectEqualStrings(desc, s.desc);
    }
    std.debug.print("no sub-command {s}\n", .{name});
    return error.NoSub;
}

test "help text the way Go tools print it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const help = try parseHelp(arena_state.allocator(), "mytool",
        \\Does things with boxes.
        \\
        \\Usage:
        \\  mytool [command]
        \\
        \\Available Commands:
        \\  add         Add a box
        \\  completion  Generate the autocompletion script
        \\  list, ls    List the boxes
        \\
        \\Flags:
        \\  -c, --config string   Config file (default "~/.mytool")
        \\      --dry-run         Change nothing
        \\  -h, --help            help for mytool
        \\  -v, --verbose count   More output
        \\
        \\Use "mytool [command] --help" for more information about a command.
        \\
    );
    try testing.expectEqual(@as(usize, 3), help.subs.len);
    try expectSub(help, "add", "Add a box");
    try expectSub(help, "list", "List the boxes");
    try testing.expectEqual(@as(usize, 4), help.flags.len);
    try expectFlag(help, "--config", true, "Config file (default \"~/.mytool\")");
    try expectFlag(help, "-c", true, "Config file (default \"~/.mytool\")");
    try expectFlag(help, "--dry-run", false, "Change nothing");
    try expectFlag(help, "--help", false, "help for mytool");
}

test "help text in other common forms" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const help = try parseHelp(arena_state.allocator(), "mytool",
        // Colors, and the way Rust, Python and Node tools write a value.
        "\x1b[1mCommands:\x1b[0m\n" ++
            \\  mytool build [project]   Build the project
            \\  mytool new <name>        Make a new one
            \\  see the docs for more
            \\
            \\Options:
            \\  -o, --output <FILE>      Where to write
            \\  -j JOBS, --jobs JOBS     How many at once
            \\      --color[=WHEN]       Use colors
            \\      --[no-]cache         Keep a cache
            \\      --name=VALUE         Set the name
            \\  -I<dir>                  Add a folder
            \\  -q
            \\          Print less
            \\  -x                       Tabs and a very long description that goes on and on and on and on and on and on and on
            \\
            \\Not a flag line:
            \\usage: mytool [-abc] file
            \\  mytool is free software - see the license
            \\
    );
    try testing.expectEqual(@as(usize, 2), help.subs.len);
    try expectSub(help, "build", "Build the project");
    try expectSub(help, "new", "Make a new one");
    try expectFlag(help, "--output", true, "Where to write");
    try expectFlag(help, "-j", true, "How many at once");
    try expectFlag(help, "--jobs", true, "How many at once");
    try expectFlag(help, "--color", false, "Use colors");
    try expectFlag(help, "--cache", false, "Keep a cache");
    try expectFlag(help, "--name", true, "Set the name");
    try expectFlag(help, "-I", true, "Add a folder");
    try expectFlag(help, "-q", false, "Print less");
    try testing.expectEqual(@as(usize, 8), help.flags.len);
    for (help.flags) |f| try testing.expect(f.desc.len <= 80);

    // A tab in the description would break our file.
    const tabs = try parseHelp(arena_state.allocator(), "mytool", "Options:\n  -t  one\ttwo\n");
    try expectFlag(tabs, "-t", false, "one two");
}

test "a man page" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const help = try parseHelp(arena_state.allocator(), "mytool",
        // Bold is a letter, a backspace and the same letter.
        "N\x08NA\x08AM\x08ME\x08E\n" ++
            "     mytool \xe2\x80\x93\x08\xe2\x80\x93 keeps boxes\n\n" ++
            "D\x08DE\x08ES\x08SC\x08CR\x08RI\x08IP\x08PT\x08TI\x08IO\x08ON\x08N\n" ++
            "     -\x08-a\x08a      Show all boxes. With the long form\n" ++
            "             -l) it also shows the size.\n" ++
            "     -D _\x08f_\x08o_\x08r_\x08m_\x08a_\x08t\n" ++
            "             How to print the date.\n" ++
            "     -2 \t   Use 256 colours.\n" ++
            "     --raw-output / -r:\n" ++
            "\n" ++
            "       Print the text as it is.\n" ++
            "\n" ++
            "     --last\n" ++
            "\n" ++
            "S\x08SE\x08EE\x08E A\x08AL\x08LS\x08SO\x08O\n" ++
            "     boxes(7)\n");
    try expectFlag(help, "-a", false, "Show all boxes. With the long form");
    try expectFlag(help, "-D", true, "How to print the date.");
    try expectFlag(help, "-2", false, "Use 256 colours.");
    try expectFlag(help, "--raw-output", false, "Print the text as it is.");
    try expectFlag(help, "-r", false, "Print the text as it is.");
    // The heading after an empty line is not its description.
    try expectFlag(help, "--last", false, "");
    // "-l)" is the rest of a sentence.
    try testing.expectEqual(@as(usize, 5), help.flags.len);
}

test "a wrapped description is not a sub-command" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const help = try parseHelp(arena_state.allocator(), "mytool",
        \\Commands:
        \\  deploy      Deploy the app to the
        \\              cluster
        \\  status      Show it
        \\
    );
    try testing.expectEqual(@as(usize, 2), help.subs.len);
    try expectSub(help, "deploy", "Deploy the app to the");
    try expectSub(help, "status", "Show it");
}

test "sub-commands under other headings than Commands" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const help = try parseHelp(arena, "mytool",
        \\mytool - keeps boxes
        \\
        \\Set up
        \\  mytool install claude      connect your agent
        \\  mytool doctor              check that everything works
        \\
        \\Every day
        \\   gain               how much you saved
        \\   show <id>          open one
        \\
        \\Only one line here
        \\   alone              not enough to be sure
        \\
        \\Options
        \\   json               print JSON
        \\   yaml               print YAML
        \\
        \\All of them:    mytool help --all
        \\
    );
    try testing.expectEqual(@as(usize, 4), help.subs.len);
    try expectSub(help, "install", "connect your agent");
    try expectSub(help, "doctor", "check that everything works");
    try expectSub(help, "gain", "how much you saved");
    try expectSub(help, "show", "open one");

    // With a "Commands" heading we don't guess under the other ones.
    const strict = try parseHelp(arena, "mytool",
        \\Commands:
        \\  add      Add a box
        \\
        \\Shapes:
        \\  round    A round box
        \\  square   A square box
        \\
    );
    try testing.expectEqual(@as(usize, 1), strict.subs.len);
    try expectSub(strict, "add", "Add a box");
}

test "text that is no help gives nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const help = try parseHelp(arena_state.allocator(), "df",
        \\Filesystem      Size   Used  Avail Capacity  Mounted on
        \\/dev/disk3s1   460Gi   10Gi  120Gi     8%    /
        \\devfs          200Ki  200Ki    0Bi   100%    /dev
        \\
    );
    try testing.expectEqual(@as(usize, 0), help.subs.len + help.flags.len);
}
