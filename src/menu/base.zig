//! The parts every list source needs: what a row is and where rows are collected.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const specs = @import("../specs.zig");
const fscache = @import("../fscache.zig");

pub const max_items = 40;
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
    /// A folder somewhere else that the user works in a lot.
    jump = 'j',
};

pub const Item = struct {
    kind: Kind,
    /// What is put on the command line. It replaces the word under the cursor.
    text: []const u8,
    /// What the list shows. Empty means: the same as `text`.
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
    /// Output of "git status --porcelain -z", when the daemon got it. See needsGitStatus.
    git_status: ?[]const u8 = null,
    /// Files and folder listings read before. Without it every call reads the disk.
    cache: ?*fscache.FsCache = null,
    held: ?*fscache.Held = null,

    /// A small file as text. Null when it can not be read.
    pub fn read(self: Sources, arena: Allocator, path: []const u8) ?[]const u8 {
        if (self.cache) |cache| {
            if (self.held) |held| return cache.file(self.io, arena, held, path);
        }
        return readSmall(arena, self.io, path);
    }

    /// The names in a folder. Null when it can not be read.
    pub fn list(self: Sources, arena: Allocator, path: []const u8) ?[]const DirItem {
        if (self.cache) |cache| {
            if (self.held) |held| return cache.dir(self.io, arena, held, path);
        }
        return fscache.scanDir(arena, self.io, path);
    }
};

/// The rows found so far.
pub const List = struct {
    arena: Allocator,
    items: std.ArrayList(Item) = .empty,

    pub fn full(self: *const List) bool {
        return self.items.items.len >= max_items;
    }

    pub fn add(self: *List, item: Item) Allocator.Error!void {
        if (self.full()) return;
        // The same text twice helps nobody.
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

pub fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

/// A small file as text. Null when it can not be read.
pub fn readSmall(arena: Allocator, io: Io, path: []const u8) ?[]u8 {
    // Reading a named pipe would wait forever.
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (st.kind != .file) return null;
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 20)) catch null;
}
