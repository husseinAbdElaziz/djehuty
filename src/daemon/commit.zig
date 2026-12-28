//! Commit messages from your changes.
//! While you type `git commit -m "`, a local model reads what git is about to commit
//! and writes a subject, which becomes the grey text. A cloud model never gets the changes.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const config = @import("../config.zig");
const sanitize = @import("../sanitize.zig");
const safe_git = @import("safe_git.zig");

/// Max text for the model. It's small, and slow with long text.
pub const max_told = 4000;
/// Each file gets at most 1/share_of of the space that's left.
const share_of = 3;
/// With less space than this we only list the file names.
const min_room = 200;
const max_line = 200;
/// A longer answer isn't a subject line.
const max_subject = 100;
/// Don't read more than this from git.
const max_raw = 4 * 1024 * 1024;
/// A huge repo isn't worth waiting longer for.
const give_up: Io.Duration = .fromSeconds(3);

/// The cursor is in the open message of `git commit -m "..."`.
pub const Spot = struct {
    /// How much of the message is typed. It's always at the end of the line.
    typed_len: usize,
    /// The quote that is open: " or '. 0 when no quote is typed yet.
    quote: u8,
    /// With "-a" git also commits changed files that aren't staged.
    all: bool,
};

/// The commit message on this line, when this model may read the changes.
/// `expanded` is the line with the alias replaced. Both end with the message.
pub fn spotFor(provider: *const config.Provider, buffer: []const u8, expanded: []const u8) ?Spot {
    // The changes are the user's code, so they stay on this machine.
    if (!provider.isLocal()) return null;
    const spot = find(expanded) orelse return null;
    // The message, with the quote or space before it.
    const tail = expanded[expanded.len - spot.typed_len - 1 ..];
    return if (std.mem.endsWith(u8, buffer, tail)) spot else null;
}

/// Null when the line isn't in a commit message.
pub fn find(line: []const u8) ?Spot {
    // The user is typing the last message on the line.
    var found = scan(line, 0) orelse return null;
    while (scan(line, found.start)) |later| found = later;
    if (!found.open) return null;
    const typed = line[found.start..];
    if (typed.len > max_subject) return null;
    // Skip messages with more lines or with text the shell expands.
    if (std.mem.indexOfAny(u8, typed, "\n$`") != null) return null;
    return .{ .typed_len = typed.len, .quote = found.quote, .all = found.all };
}

/// What `cutOldMessage` returns.
pub const Ahead = struct {
    /// The grey text, up to where an old commit message starts.
    ghost: []const u8,
    /// Set when a new commit message comes next. True when it has "-a".
    all: ?bool = null,
};

/// Cuts an old commit message off the grey text:
/// "git comm" gets "it -m \"" and not "it -m \"the message of last week\"".
/// The model writes a new one from there. `line` is what's typed.
pub fn cutOldMessage(
    provider: *const config.Provider,
    arena: Allocator,
    line: []const u8,
    ghost: []const u8,
) Allocator.Error!Ahead {
    // Only when a model can write a new one, see `spotFor`.
    if (ghost.len == 0 or !provider.isLocal()) return .{ .ghost = ghost };
    const whole = try std.mem.concat(arena, u8, &.{ line, ghost });
    const found = scan(whole, line.len) orelse return .{ .ghost = ghost };
    const kept = if (found.quote != 0) ghost[0 .. found.start - line.len] else ghost;
    return .{ .ghost = kept, .all = found.all };
}

const Found = struct {
    /// Right after the opening quote, or the end of the line when there's no quote yet.
    start: usize,
    /// " or '. 0 when the quote isn't typed yet.
    quote: u8,
    all: bool,
    /// False when the message is already closed.
    open: bool,
};

/// The first commit message that starts after `after`.
/// A line can have more commands: "git add . && git commit -m ".
fn scan(line: []const u8, after: usize) ?Found {
    // "done": this commit has its message. A second "-m" is the body, and we skip that.
    var state: enum { start, git, commit, done, other } = .start;
    var all = false;
    // True after "-m", so the next word is the message.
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
            // Skip "git -C folder commit", it runs in another folder.
            .git => state = if (std.mem.eql(u8, text, "commit")) .commit else .other,
            .done, .other => {},
            .commit => {
                const long = "--message=";
                // Where the message starts, if this word has one.
                var at: ?usize = null;
                if (message_next) {
                    at = word.start;
                } else if (std.mem.eql(u8, text, "--amend")) {
                    // --amend changes the old commit, so the staged changes aren't everything.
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
                    // Skip a message without quotes.
                    if (message_at >= word.end or (line[message_at] != '"' and line[message_at] != '\'')) continue;
                    if (message_at + 1 <= after) continue;
                    return .{
                        .start = message_at + 1,
                        .quote = line[message_at],
                        .all = all,
                        // Open when this quote isn't closed at the end of the line.
                        .open = word.end == line.len and word.open == line[message_at] and word.open_at == message_at,
                    };
                }
            },
        }
    }
    // The line ends with "-m ", so the message starts here without a quote yet.
    if (state == .commit and message_next and isBlank(line[line.len - 1]) and line.len > after)
        return .{ .start = line.len, .quote = 0, .all = all, .open = true };
    return null;
}

pub const Word = struct {
    start: usize,
    end: usize,
    /// The quote that's still open at the end of the line, or 0.
    open: u8 = 0,
    open_at: usize = 0,
    /// ";", "&&", "|": a new command starts after it.
    separator: bool = false,
};

/// Reads the word at `start`. Quotes keep a word together, like in the shell.
pub fn nextWord(line: []const u8, start: usize) Word {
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

pub fn isBlank(c: u8) bool {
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

/// What git is about to commit around `cwd`, cut for the model.
/// Null when there's nothing to commit or git failed.
pub fn changes(arena: Allocator, gpa: Allocator, io: Io, cwd: []const u8, all: bool) Io.Cancelable!?[]const u8 {
    // The repo's settings can't start a diff tool or a text filter here.
    // safe_git.zig turns off the other ones.
    const raw = try safe_git.run(gpa, io, cwd, &.{
        "diff",          if (all) "HEAD" else "--cached",
        "--no-color",    "--no-ext-diff",
        "--no-textconv", safe_git.no_submodules,
        "-M",            "-U0",
        "-p",
    }, max_raw, give_up) orelse return null;
    defer gpa.free(raw);
    const text = trim(arena, raw) catch return null;
    return if (text.len == 0) null else text;
}

/// True when this project writes subjects like "fix: text".
pub fn projectUsesTypes(gpa: Allocator, io: Io, cwd: []const u8) Io.Cancelable!bool {
    const log = try safe_git.run(gpa, io, cwd, &.{ "log", "-n", "12", "--no-merges", "--format=%s" }, 16 * 1024, give_up) orelse return false;
    defer gpa.free(log);
    return usesTypes(log);
}

/// One changed file, as "git diff -p" printed it.
const File = struct {
    name: []const u8,
    /// The lines after its name.
    text: []const u8,
    added: usize = 0,
    deleted: usize = 0,
    /// Deleted, so its text says nothing about the change.
    gone: bool = false,
    /// The heaviest file goes first.
    weight: usize = 0,
};

/// Cuts the output of "git diff -p" down to what a small model needs.
/// The model writes about what it reads first, so the biggest change goes first,
/// and code counts more than docs and tests.
/// Each file gets a share of the space, so one big file doesn't hide the others.
pub fn trim(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const mark = "diff --git ";
    const start = if (std.mem.startsWith(u8, raw, mark))
        0
    else if (std.mem.indexOf(u8, raw, "\n" ++ mark)) |at|
        at + 1
    else
        raw.len;

    var files: std.ArrayList(File) = .empty;
    var added: usize = 0;
    var deleted: usize = 0;
    var parts = std.mem.splitSequence(u8, raw[start..], "\n" ++ mark);
    while (parts.next()) |part| {
        const file = readFile(if (std.mem.startsWith(u8, part, mark)) part[mark.len..] else part) orelse continue;
        added += file.added;
        deleted += file.deleted;
        try files.append(arena, file);
    }
    if (files.items.len == 0) return "";
    // Files with the same weight keep git's order.
    std.mem.sort(File, files.items, {}, struct {
        fn first(_: void, a: File, b: File) bool {
            return a.weight > b.weight;
        }
    }.first);

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{d} file{s} changed, {d} insertions(+), {d} deletions(-)\n", .{
        files.items.len, if (files.items.len == 1) "" else "s", added, deleted,
    });
    for (files.items, 0..) |file, i| {
        const room = max_told -| out.items.len;
        if (room < min_room) {
            try alsoChanged(arena, &out, files.items[i..], room);
            break;
        }
        try oneFile(arena, &out, file, room / @min(files.items.len - i, share_of));
    }
    return out.items;
}

/// `part` is the diff of one file, from "a/name b/name" on.
fn readFile(part: []const u8) ?File {
    const eol = std.mem.indexOfScalar(u8, part, '\n') orelse part.len;
    const names = part[0..eol];
    const name = if (std.mem.indexOf(u8, names, " b/")) |at| names[at + 3 ..] else names;
    if (name.len == 0) return null;
    var file: File = .{ .name = name, .text = part[@min(eol + 1, part.len)..] };
    var in_text = false;
    var lines = std.mem.splitScalar(u8, file.text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "@@")) {
            in_text = true;
        } else if (!in_text) {
            if (std.mem.startsWith(u8, line, "deleted file")) file.gone = true;
        } else if (line.len > 0 and line[0] == '+') {
            file.added += 1;
        } else if (line.len > 0 and line[0] == '-') {
            file.deleted += 1;
        }
    }
    file.weight = (file.added + file.deleted) * weightOf(name);
    return file;
}

/// How much a changed line in this file counts.
fn weightOf(name: []const u8) usize {
    if (isNoise(name)) return 0;
    if (isDocs(name)) return 3;
    if (isTest(name)) return 1;
    return 10;
}

/// Writes the file name, what happened to it, and the changed lines that fit in `room`.
fn oneFile(arena: Allocator, out: *std.ArrayList(u8), file: File, room: usize) Allocator.Error!void {
    const begin = out.items.len;
    try out.appendSlice(arena, "\nFile: ");
    try out.appendSlice(arena, sanitize.cut(file.name, max_line));
    if (!file.gone and file.added + file.deleted > 0) try out.print(arena, " (+{d} -{d})", .{ file.added, file.deleted });
    try out.append(arena, '\n');

    // The text of a deleted file or of a lock file says nothing about the change.
    const skip_text = file.gone or isNoise(file.name);
    var in_text = false;
    var lines = std.mem.splitScalar(u8, file.text, '\n');
    while (lines.next()) |line| {
        var text = line;
        var lead: []const u8 = "";
        if (std.mem.startsWith(u8, line, "@@")) {
            in_text = true;
            if (skip_text) return;
            // In "@@ -3,0 +4,6 @@ fn login()" only the name helps.
            text = if (std.mem.indexOfPos(u8, line, 2, "@@")) |at| std.mem.trim(u8, line[at + 2 ..], " ") else "";
            lead = "@@ ";
        } else if (!in_text) {
            // The lines before the first "@@" say what happened to the file.
            if (std.mem.startsWith(u8, line, "deleted file")) {
                text = "deleted file";
            } else if (std.mem.startsWith(u8, line, "new file")) {
                text = "new file";
            } else if (!std.mem.startsWith(u8, line, "rename ") and !std.mem.startsWith(u8, line, "Binary files ")) {
                continue;
            }
        } else if (line.len > 0 and std.mem.trim(u8, line[1..], " \t\r").len == 0) {
            // An empty line that was added or removed.
            continue;
        }
        // Skip git's "\ No newline at end of file".
        if (text.len == 0 or text[0] == '\\') continue;
        const piece = sanitize.cut(text, max_line);
        if (out.items.len - begin + lead.len + piece.len + 1 > room) {
            try out.appendSlice(arena, "...\n");
            return;
        }
        try out.appendSlice(arena, lead);
        try out.appendSlice(arena, piece);
        try out.append(arena, '\n');
    }
}

/// Lists the names of the files that didn't fit, while there's `room`.
fn alsoChanged(arena: Allocator, out: *std.ArrayList(u8), files: []const File, room: usize) Allocator.Error!void {
    const lead = "\nAlso changed: ";
    // Space for " and 123 more".
    const tail = 20;
    var used: usize = lead.len;
    var shown: usize = 0;
    for (files) |file| {
        const name = sanitize.cut(file.name, max_line);
        if (used + name.len + 2 + tail > room) break;
        try out.appendSlice(arena, if (shown == 0) lead else ", ");
        try out.appendSlice(arena, name);
        used += name.len + 2;
        shown += 1;
    }
    if (shown == 0) return;
    if (shown < files.len) try out.print(arena, " and {d} more", .{files.len - shown});
    try out.append(arena, '\n');
}

fn isNoise(name: []const u8) bool {
    for ([_][]const u8{ ".lock", "-lock.json", "-lock.yaml", "go.sum", ".min.js" }) |end| {
        if (std.mem.endsWith(u8, name, end)) return true;
    }
    return false;
}

fn isTest(name: []const u8) bool {
    const base = std.fs.path.basenamePosix(name);
    var dirs = std.mem.tokenizeScalar(u8, name[0 .. name.len - base.len], '/');
    while (dirs.next()) |dir| {
        for ([_][]const u8{ "test", "tests", "__tests__", "spec", "e2e" }) |known| {
            if (std.ascii.eqlIgnoreCase(dir, known)) return true;
        }
    }
    for ([_][]const u8{ ".test.", "_test.", ".spec.", "_spec." }) |mid| {
        if (std.mem.indexOf(u8, base, mid) != null) return true;
    }
    if (std.mem.startsWith(u8, base, "test_")) return true;
    // "LoginTest.java", "LoginTests.cs"
    const stem = base[0 .. std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len];
    return std.mem.endsWith(u8, stem, "Test") or std.mem.endsWith(u8, stem, "Tests");
}

fn isDocs(name: []const u8) bool {
    const base = std.fs.path.basenamePosix(name);
    var dirs = std.mem.tokenizeScalar(u8, name[0 .. name.len - base.len], '/');
    while (dirs.next()) |dir| {
        if (std.ascii.eqlIgnoreCase(dir, "docs") or std.ascii.eqlIgnoreCase(dir, "doc")) return true;
    }
    for ([_][]const u8{ ".md", ".mdx", ".markdown", ".rst", ".txt", ".adoc" }) |end| {
        if (std.ascii.endsWithIgnoreCase(base, end)) return true;
    }
    return std.ascii.eqlIgnoreCase(base, "LICENSE") or std.ascii.eqlIgnoreCase(base, "CHANGELOG");
}

/// To see if the changes are still the same.
pub fn keyOf(text: []const u8) u64 {
    return std.hash.Wyhash.hash(0, text);
}

/// The subjects the model already wrote, one per folder.
/// The model isn't asked twice about the same changes, and a task can write
/// the subject before the user gets to the message.
pub const Ready = struct {
    mutex: Io.Mutex = .init,
    /// Signaled when a folder is free again.
    freed: Io.Condition = .init,
    slots: [4]Slot = @splat(.{}),
    /// Goes up with each use, so the smallest one is the oldest.
    uses: u64 = 0,

    pub const Slot = struct {
        cwd: []u8 = &.{},
        all: bool = false,
        /// A task is working on this folder, the others wait.
        busy: bool = false,
        /// That task writes ahead, so a key press doesn't stop it.
        ahead: bool = false,
        /// Hash of the changes that `subject` was written for.
        key: u64 = 0,
        subject: []u8 = &.{},
        used: u64 = 0,
    };

    /// True when the subject is cached or on its way, so we don't have to wait for a pause.
    pub fn soon(self: *Ready, io: Io, cwd: []const u8, all: bool, typed: []const u8) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const slot = self.find(cwd, all) orelse return false;
        if (slot.busy and slot.ahead) return true;
        return slot.subject.len > 0 and std.ascii.startsWithIgnoreCase(slot.subject, typed);
    }

    /// Takes the folder for one task, and waits while another task has it.
    /// Until `leave`, only this task can use the key and the subject of the slot.
    pub fn enter(self: *Ready, io: Io, gpa: Allocator, cwd: []const u8, all: bool, ahead: bool) (Io.Cancelable || Allocator.Error)!*Slot {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        while (true) {
            if (self.find(cwd, all)) |slot| {
                if (!slot.busy) return self.take(slot, ahead);
            } else if (self.oldestFree()) |slot| {
                const copy = try gpa.dupe(u8, cwd);
                gpa.free(slot.cwd);
                gpa.free(slot.subject);
                slot.* = .{ .cwd = copy, .all = all };
                return self.take(slot, ahead);
            }
            try self.freed.wait(io, &self.mutex);
        }
    }

    pub fn leave(self: *Ready, io: Io, slot: *Slot) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        slot.busy = false;
        slot.ahead = false;
        self.freed.broadcast(io);
    }

    /// An empty subject clears the old one.
    pub fn keep(self: *Ready, io: Io, gpa: Allocator, slot: *Slot, key: u64, subject: []const u8) void {
        const copy = gpa.dupe(u8, subject) catch return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        gpa.free(slot.subject);
        slot.subject = copy;
        slot.key = key;
    }

    pub fn deinit(self: *Ready, gpa: Allocator) void {
        for (&self.slots) |*slot| {
            gpa.free(slot.cwd);
            gpa.free(slot.subject);
        }
        self.* = .{};
    }

    fn take(self: *Ready, slot: *Slot, ahead: bool) *Slot {
        self.uses += 1;
        slot.used = self.uses;
        slot.busy = true;
        slot.ahead = ahead;
        return slot;
    }

    fn find(self: *Ready, cwd: []const u8, all: bool) ?*Slot {
        for (&self.slots) |*slot| {
            if (slot.all == all and slot.cwd.len > 0 and std.mem.eql(u8, slot.cwd, cwd)) return slot;
        }
        return null;
    }

    fn oldestFree(self: *Ready) ?*Slot {
        var best: ?*Slot = null;
        for (&self.slots) |*slot| {
            if (slot.busy) continue;
            if (best == null or slot.used < best.?.used) best = slot;
        }
        return best;
    }
};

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

pub fn hasType(subject: []const u8) bool {
    var i: usize = 0;
    while (i < subject.len and std.ascii.isLower(subject[i])) i += 1;
    if (i == 0 or i > 12) return false;
    if (i < subject.len and subject[i] == '(') {
        i = (std.mem.indexOfScalarPos(u8, subject, i, ')') orelse return false) + 1;
    }
    if (i < subject.len and subject[i] == '!') i += 1;
    return i + 1 < subject.len and subject[i] == ':' and subject[i + 1] == ' ';
}

/// Turns the model's answer into grey text: the rest of the message and the closing quote.
/// `typed` is what's already on the line. Null when the answer doesn't continue it.
///
/// The answer can't close the quote or make the shell run something,
/// because we remove the characters that could do that.
pub fn suffix(arena: Allocator, typed: []const u8, quote: u8, answer: []const u8) Allocator.Error!?[]const u8 {
    const close: u8 = if (quote == 0) '"' else quote;
    var clean: std.ArrayList(u8) = .empty;
    for (subjectOf(answer)) |c| {
        if (c < 0x20 or c == 0x7f) continue;
        if (close == '"') switch (c) {
            // Inside "..." the shell expands these.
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
    // Ignore case, but keep what the user typed.
    if (text.len <= typed.len or !std.ascii.startsWithIgnoreCase(text, typed)) return null;

    var out: std.ArrayList(u8) = .empty;
    if (quote == 0) try out.append(arena, close);
    try out.appendSlice(arena, text[typed.len..]);
    try out.append(arena, close);
    return out.items;
}

/// The first line, without the quotes models like to put around it.
pub fn subjectOf(answer: []const u8) []const u8 {
    var lines = std.mem.tokenizeAny(u8, answer, "\r\n");
    var line = std.mem.trim(u8, lines.next() orelse return "", " \t");
    while (line.len >= 2 and line[0] == line[line.len - 1] and std.mem.indexOfScalar(u8, "\"'`", line[0]) != null) {
        line = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
    }
    if (line.len > 1 and line[line.len - 1] == '.') line = line[0 .. line.len - 1];
    return line;
}
