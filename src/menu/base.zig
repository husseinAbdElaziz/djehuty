//! The parts every list source needs: what a row is and where rows are collected.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const specs = @import("../specs.zig");

pub const max_items = 40;
/// Folders bigger than this are not read to the end.
pub const max_dir_entries = 5000;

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
    history = 'h',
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
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 20)) catch null;
}
