//! Shared by everything that adds rows to the menu.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const specs = @import("../specs.zig");
const fscache = @import("../fscache.zig");
const files = @import("../files.zig");
const platform = @import("../platform.zig");
const shell_words = @import("../shell_words.zig");

pub const max_items = 40;
/// A longer row is no name that someone types.
const max_text = 512;
pub const max_dir_entries = fscache.max_dir_entries;
pub const DirItem = fscache.DirItem;

/// What a row is. The shell picks an icon and a color from it.
pub const Kind = enum(u8) {
    command = 'c',
    sub = 's',
    flag = 'f',
    file = 'F',
    folder = 'd',
    branch = 'b',
    current_branch = 'B',
    remote = 'r',
    script = 'x',
    host = 'o',
    /// A whole command line from the history.
    history = 'h',
    /// A word the user typed at this place before.
    learned = 'w',
    /// A folder in another place that you use a lot.
    jump = 'j',
};

pub const Item = struct {
    kind: Kind,
    /// Goes on the command line, in place of the word under the cursor.
    text: []const u8,
    /// What the menu shows. Falls back to `text` when empty.
    display: []const u8 = "",
    desc: []const u8 = "",
};

pub const Sources = struct {
    io: Io,
    cwd: []const u8,
    home: []const u8,
    /// Program names found in PATH, sorted. May be empty.
    commands: []const []const u8 = &.{},
    spec_list: []const specs.Cmd = specs.commands,
    /// The spec comes from a help text, so it can miss things. See daemon/learn.zig.
    learned: bool = false,
    /// Output of "git status --porcelain -z", when the daemon got it. See needsGitStatus.
    git_status: ?[]const u8 = null,
    /// Without a cache every call reads the disk.
    cache: ?*fscache.FsCache = null,
    held: ?*fscache.Held = null,
    /// Without it every call reads the repo again.
    repo_memo: ?*@import("git.zig").Memo = null,

    /// Null when the file can't be read.
    pub fn read(self: Sources, arena: Allocator, path: []const u8) ?[]const u8 {
        if (self.cache) |cache| {
            if (self.held) |held| return cache.file(self.io, arena, held, path);
        }
        return readSmall(arena, self.io, path);
    }

    /// The full path for a word as the user typed it: "~/x", "/x", or "x" in the current folder.
    /// Null when we can't tell.
    pub fn realPath(self: Sources, arena: Allocator, typed: []const u8) Allocator.Error!?[]const u8 {
        const plain = platform.plainSlashes(try shell_words.unescape(arena, typed));
        // Asked on the typed word, because "\~/x" is a folder with the name "~".
        const in_home = typed.len >= 2 and typed[0] == '~' and platform.isSlash(typed[1]);
        const path = if (in_home)
            try std.fs.path.join(arena, &.{ self.home, plain[2..] })
        else if (platform.isFullPath(plain))
            plain
        else
            try std.fs.path.join(arena, &.{ self.cwd, plain });
        return if (platform.isFullPath(path)) path else null;
    }

    /// Null when the folder can't be read.
    pub fn list(self: Sources, arena: Allocator, path: []const u8) ?[]const DirItem {
        if (self.cache) |cache| {
            if (self.held) |held| return cache.dir(self.io, arena, held, path);
        }
        return fscache.scanDir(arena, self.io, path);
    }
};

pub const List = struct {
    arena: Allocator,
    items: std.ArrayList(Item) = .empty,
    /// The typed word is already a full name.
    whole: bool = false,

    pub fn full(self: *const List) bool {
        return self.items.items.len >= max_items;
    }

    /// Like `extends`, and remembers when the user typed the full name.
    pub fn fits(self: *List, name: []const u8, partial: []const u8) bool {
        if (name.len > 0 and std.mem.eql(u8, name, partial)) self.whole = true;
        return extends(name, partial);
    }

    pub fn add(self: *List, item: Item) Allocator.Error!void {
        if (self.full() or item.text.len > max_text) return;
        for (self.items.items) |it| {
            if (std.mem.eql(u8, it.text, item.text)) return;
        }
        try self.items.append(self.arena, item);
    }
};

/// True when `name` starts with what the user typed and has more to add.
pub fn extends(name: []const u8, partial: []const u8) bool {
    return name.len > partial.len and std.mem.startsWith(u8, name, partial);
}

pub const inList = shell_words.inList;

/// Null when it can't be read.
fn readSmall(arena: Allocator, io: Io, path: []const u8) ?[]u8 {
    return files.readPlain(arena, io, path, 4 << 20) catch null;
}
