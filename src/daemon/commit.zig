//! A commit message from the changes.
//! While the user types `git commit -m "`, a model on this Mac reads what git is
//! about to commit, and the subject line it writes becomes the grey text.
//! A cloud model is never given the changes.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const config = @import("../config.zig");
const sanitize = @import("../sanitize.zig");

/// The model reads at most this much. It is small, and slow with long text.
pub const max_told = 4000;
/// One file gets at most this much of it.
const max_file = 1200;
/// The list of changed files shows at most this many.
const max_stat_lines = 12;
/// A longer line is cut.
const max_line = 200;
/// A longer answer is not a subject line.
const max_subject = 100;
/// More than this from git is not read.
const max_raw = 4 * 1024 * 1024;
/// git may take this long. A huge repo is not worth the wait.
const give_up_ms = 3000;

/// The user is at the message of `git commit -m "..."`, and the message is still open.
pub const Spot = struct {
    /// How much of the message is typed. It is the end of the line.
    typed_len: usize,
    /// The quote that is open: " or '. 0 when no quote is typed yet.
    quote: u8,
    /// "-a" is given: git also commits changed files that are not staged.
    all: bool,
};

/// The spot of a line, when this model may read the changes.
/// `expanded` is the line with the alias written out. The message is the end of both.
pub fn spotFor(provider: *const config.Provider, buffer: []const u8, expanded: []const u8) ?Spot {
    // The changes are code. They stay on this Mac.
    if (!provider.isLocal()) return null;
    const spot = find(expanded) orelse return null;
    // The message, and the quote or the space before it.
    const tail = expanded[expanded.len - spot.typed_len - 1 ..];
    return if (std.mem.endsWith(u8, buffer, tail)) spot else null;
}

/// Where a line stands in a commit message. Null for every other line.
pub fn find(line: []const u8) ?Spot {
    // The last message of the line is the one that is being typed.
    var found = scan(line, 0) orelse return null;
    while (scan(line, found.start)) |later| found = later;
    if (!found.open) return null;
    const typed = line[found.start..];
    if (typed.len > max_subject) return null;
    // More lines, or text that the shell fills in: the user knows what they are doing.
    if (std.mem.indexOfAny(u8, typed, "\n$`") != null) return null;
    return .{ .typed_len = typed.len, .quote = found.quote, .all = found.all };
}

/// The grey text from the history, cut where an old commit message starts.
/// "git comm" gets "it -m \"" and not "it -m \"the message of last week\"".
/// The model writes the new message from there. `line` is what is typed.
pub fn cutOldMessage(
    provider: *const config.Provider,
    arena: Allocator,
    line: []const u8,
    ghost: []const u8,
) Allocator.Error![]const u8 {
    // Only when a model can write the new one. See `spotFor`.
    if (ghost.len == 0 or !provider.isLocal()) return ghost;
    const whole = try std.mem.concat(arena, u8, &.{ line, ghost });
    const found = scan(whole, line.len) orelse return ghost;
    return if (found.quote != 0) ghost[0 .. found.start - line.len] else ghost;
}

const Found = struct {
    /// Where the text of the message starts: after its opening quote.
    /// The end of the line when the quote is not typed yet.
    start: usize,
    /// " or '. 0 when the quote is not typed yet.
    quote: u8,
    all: bool,
    /// False when the message is closed already.
    open: bool,
};

/// The first commit message of the line that starts after `after`.
/// A line can hold more commands: "git add . && git commit -m ".
fn scan(line: []const u8, after: usize) ?Found {
    // "done": this commit has its message. A second "-m" is the body, and is never offered.
    var state: enum { start, git, commit, done, other } = .start;
    var all = false;
    // True when the word before was "-m": the next one is the message.
    var message_next = false;
    var i: usize = 0;
    while (true) {
        while (i < line.len and isBlank(line[i])) i += 1;
        if (i == line.len) break;
        const word = nextWord(line, i);
        i = word.end;
        if (word.separator) {
            state = .start;
            all = false;
            message_next = false;
            continue;
        }
        const text = line[word.start..word.end];
        switch (state) {
            .start => state = if (std.mem.eql(u8, text, "git")) .git else .other,
            // "git -C folder commit" works in another folder. That is left alone.
            .git => state = if (std.mem.eql(u8, text, "commit")) .commit else .other,
            .done, .other => {},
            .commit => {
                const long = "--message=";
                // Where the message is, when this word is one.
                var at: ?usize = null;
                if (message_next) {
                    at = word.start;
                } else if (std.mem.eql(u8, text, "--amend")) {
                    // The old commit is changed too. The staged changes are not the whole story.
                    state = .other;
                } else if (std.mem.eql(u8, text, "--all")) {
                    all = true;
                } else if (std.mem.eql(u8, text, "--message")) {
                    message_next = true;
                } else if (std.mem.startsWith(u8, text, long)) {
                    at = word.start + long.len;
                } else if (isShortFlags(text)) {
                    // "-am" is "-a" and "-m".
                    if (std.mem.indexOfScalar(u8, text, 'a') != null) all = true;
                    if (text[text.len - 1] == 'm') message_next = true;
                }
                if (at) |message_at| {
                    state = .done;
                    message_next = false;
                    // A message without quotes is left alone.
                    if (message_at >= word.end or (line[message_at] != '"' and line[message_at] != '\'')) continue;
                    if (message_at + 1 <= after) continue;
                    return .{
                        .start = message_at + 1,
                        .quote = line[message_at],
                        .all = all,
                        // Open: this quote is the one that is not closed where the line ends.
                        .open = word.end == line.len and word.open == line[message_at] and word.open_at == message_at,
                    };
                }
            },
        }
    }
    // The line ends with "-m " : the message starts here, the quote is not typed yet.
    if (state == .commit and message_next and isBlank(line[line.len - 1]) and line.len > after)
        return .{ .start = line.len, .quote = 0, .all = all, .open = true };
    return null;
}

const Word = struct {
    start: usize,
    end: usize,
    /// The quote that is still open where the line ends. 0 when all are closed.
    open: u8 = 0,
    /// Where that quote is.
    open_at: usize = 0,
    /// ";", "&&", "|": a new command starts after it.
    separator: bool = false,
};

/// The word that starts at `start`. Quotes keep a word together, as in the shell.
fn nextWord(line: []const u8, start: usize) Word {
    var i = start;
    if (isSeparator(line[i])) {
        while (i < line.len and isSeparator(line[i])) i += 1;
        return .{ .start = start, .end = i, .separator = true };
    }
    var quote: u8 = 0;
    var quote_at: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (quote == 0) {
            if (isBlank(c) or isSeparator(c)) break;
            if (c == '\\') {
                i += 1;
            } else if (c == '"' or c == '\'') {
                quote = c;
                quote_at = i;
            }
        } else if (c == quote) {
            quote = 0;
        } else if (c == '\\' and quote == '"') {
            i += 1;
        }
    }
    return .{ .start = start, .end = @min(i, line.len), .open = quote, .open_at = quote_at };
}

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isSeparator(c: u8) bool {
    return c == ';' or c == '|' or c == '&' or c == '\n';
}

/// "-m", "-am": one dash, then letters only.
fn isShortFlags(text: []const u8) bool {
    if (text.len < 2 or text[0] != '-') return false;
    for (text[1..]) |c| {
        if (!std.ascii.isAlphabetic(c)) return false;
    }
    return true;
}

/// What git is about to commit in the repo around `cwd`, cut for the model.
/// Null when there is nothing to commit, or git gave no answer.
pub fn changes(arena: Allocator, gpa: Allocator, io: Io, cwd: []const u8, all: bool) Io.Cancelable!?[]const u8 {
    // No program of the repo's settings is run for this: no outside diff tool, no text filter.
    const raw = try git(gpa, io, cwd, &.{
        "diff",          if (all) "HEAD" else "--cached",
        "--no-color",    "--no-ext-diff",
        "--no-textconv", "-M",
        "-U0",           "--stat=100",
        "-p",
    }, max_raw) orelse return null;
    defer gpa.free(raw);
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
    return trim(arena, raw) catch null;
}

/// True when this project writes subjects like "fix: text".
pub fn projectUsesTypes(gpa: Allocator, io: Io, cwd: []const u8) Io.Cancelable!bool {
    const log = try git(gpa, io, cwd, &.{ "log", "-n", "12", "--no-merges", "--format=%s" }, 16 * 1024) orelse return false;
    defer gpa.free(log);
    return usesTypes(log);
}

/// Run git in the repo around `cwd`. The caller frees the answer. Null when git failed.
fn git(gpa: Allocator, io: Io, cwd: []const u8, args: []const []const u8, limit: usize) Io.Cancelable!?[]u8 {
    const head = [_][]const u8{ "git", "--no-optional-locks", "-C", cwd, "-c", "core.quotepath=off" };
    var argv: [head.len + 10][]const u8 = undefined;
    @memcpy(argv[0..head.len], &head);
    @memcpy(argv[head.len..][0..args.len], args);
    const res = std.process.run(gpa, io, .{
        .argv = argv[0 .. head.len + args.len],
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(16 * 1024),
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(give_up_ms), .clock = .awake }) },
    }) catch |err| return if (err == error.Canceled) error.Canceled else null;
    gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code == 0) return res.stdout,
        else => {},
    }
    gpa.free(res.stdout);
    return null;
}

/// Cut the output of "git diff --stat -p" down to what a small model needs:
/// the list of files, then the changed lines of each file.
pub fn trim(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const mark = "diff --git ";
    const patch_at = if (std.mem.startsWith(u8, raw, mark))
        0
    else if (std.mem.indexOf(u8, raw, "\n" ++ mark)) |at|
        at + 1
    else
        raw.len;

    var out: std.ArrayList(u8) = .empty;
    // The list of files. A long one is cut. Its last line has the totals and stays.
    var stat = std.mem.tokenizeScalar(u8, raw[0..patch_at], '\n');
    var count: usize = 0;
    var last: []const u8 = "";
    while (stat.next()) |line| : (count += 1) {
        last = line;
        if (count >= max_stat_lines) continue;
        try out.appendSlice(arena, sanitize.cut(line, max_line));
        try out.append(arena, '\n');
    }
    if (count > max_stat_lines) {
        try out.appendSlice(arena, " ...\n");
        try out.appendSlice(arena, sanitize.cut(last, max_line));
        try out.append(arena, '\n');
    }

    var files = std.mem.splitSequence(u8, raw[patch_at..], "\n" ++ mark);
    while (files.next()) |part| {
        if (out.items.len >= max_told) break;
        try oneFile(arena, &out, if (std.mem.startsWith(u8, part, mark)) part[mark.len..] else part);
    }
    return out.items;
}

/// `part` is the diff of one file, from "a/name b/name" on.
fn oneFile(arena: Allocator, out: *std.ArrayList(u8), part: []const u8) Allocator.Error!void {
    var lines = std.mem.splitScalar(u8, part, '\n');
    const names = lines.next() orelse return;
    const name = if (std.mem.indexOf(u8, names, " b/")) |at| names[at + 3 ..] else names;
    if (name.len == 0) return;
    try out.appendSlice(arena, "\nFile: ");
    try out.appendSlice(arena, sanitize.cut(name, max_line));
    try out.append(arena, '\n');

    // The text of a deleted file or of a lock file says nothing about the change.
    var skip_text = isNoise(name);
    var in_text = false;
    var used: usize = 0;
    while (lines.next()) |line| {
        var text = line;
        if (std.mem.startsWith(u8, line, "@@")) {
            in_text = true;
            if (skip_text) return;
            // "@@ -3,0 +4,6 @@ fn login()": the numbers are noise, the name helps.
            const rest = if (std.mem.indexOfPos(u8, line, 2, "@@")) |at| std.mem.trim(u8, line[at + 2 ..], " ") else "";
            if (rest.len == 0) continue;
            text = rest;
            try out.appendSlice(arena, "@@ ");
        } else if (!in_text) {
            // The lines before the first "@@" say what happened to the file.
            if (std.mem.startsWith(u8, line, "deleted file")) {
                skip_text = true;
                text = "deleted file";
            } else if (std.mem.startsWith(u8, line, "new file")) {
                text = "new file";
            } else if (!std.mem.startsWith(u8, line, "rename ") and !std.mem.startsWith(u8, line, "Binary files ")) {
                continue;
            }
        }
        // "\ No newline at end of file" is a note of git, not a change.
        if (text.len == 0 or text[0] == '\\') continue;
        const piece = sanitize.cut(text, max_line);
        if (used + piece.len > max_file or out.items.len + piece.len > max_told) {
            try out.appendSlice(arena, "...\n");
            return;
        }
        try out.appendSlice(arena, piece);
        try out.append(arena, '\n');
        used += piece.len + 1;
    }
}

fn isNoise(name: []const u8) bool {
    for ([_][]const u8{ ".lock", "-lock.json", "-lock.yaml", "go.sum", ".min.js" }) |end| {
        if (std.mem.endsWith(u8, name, end)) return true;
    }
    return false;
}

/// `log` has one subject per line. True when most look like "fix: text" or "feat(ui): text".
pub fn usesTypes(log: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    var all: usize = 0;
    var with_type: usize = 0;
    while (lines.next()) |subject| {
        all += 1;
        if (hasType(subject)) with_type += 1;
    }
    return all >= 2 and with_type * 2 > all;
}

fn hasType(subject: []const u8) bool {
    var i: usize = 0;
    while (i < subject.len and std.ascii.isLower(subject[i])) i += 1;
    if (i == 0 or i > 12) return false;
    if (i < subject.len and subject[i] == '(') {
        i = (std.mem.indexOfScalarPos(u8, subject, i, ')') orelse return false) + 1;
    }
    if (i < subject.len and subject[i] == '!') i += 1;
    return i + 1 < subject.len and subject[i] == ':' and subject[i + 1] == ' ';
}

/// The grey text for the answer of the model: the rest of the message, then the closing quote.
/// `typed` is the part of the message that is on the line already.
/// Null when the answer does not go on from there.
///
/// The answer can never close the quote by itself, or make the shell run something:
/// the characters that could do that are taken out.
pub fn suffix(arena: Allocator, typed: []const u8, quote: u8, answer: []const u8) Allocator.Error!?[]const u8 {
    const close: u8 = if (quote == 0) '"' else quote;
    var clean: std.ArrayList(u8) = .empty;
    for (subjectOf(answer)) |c| {
        if (c < 0x20 or c == 0x7f) continue;
        if (close == '"') switch (c) {
            // Inside "..." the shell runs or fills in what these start.
            '`', '$', '\\', '!' => continue,
            '"' => {
                try clean.append(arena, '\'');
                continue;
            },
            else => {},
        } else if (c == '\'') continue;
        try clean.append(arena, c);
    }
    const text = std.mem.trim(u8, clean.items, " ");
    if (text.len > max_subject) return null;
    // Big and small letters may differ: the letters of the user stay.
    if (text.len <= typed.len or !std.ascii.startsWithIgnoreCase(text, typed)) return null;

    var out: std.ArrayList(u8) = .empty;
    if (quote == 0) try out.append(arena, close);
    try out.appendSlice(arena, text[typed.len..]);
    try out.append(arena, close);
    return out.items;
}

/// The subject line in an answer: its first line, without the wrapping models like to add.
fn subjectOf(answer: []const u8) []const u8 {
    var lines = std.mem.tokenizeAny(u8, answer, "\r\n");
    var line = std.mem.trim(u8, lines.next() orelse return "", " \t");
    while (line.len >= 2 and line[0] == line[line.len - 1] and std.mem.indexOfScalar(u8, "\"'`", line[0]) != null) {
        line = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
    }
    if (line.len > 1 and line[line.len - 1] == '.') line = line[0 .. line.len - 1];
    return line;
}
