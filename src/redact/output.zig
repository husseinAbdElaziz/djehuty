//! The clean text, while the filter builds it.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const mask = "[REDACTED]";

pub const Output = struct {
    gpa: Allocator,
    input: []const u8,
    text: std.ArrayList(u8) = .empty,

    /// Copies input[from..to] as it is.
    pub fn keep(self: *Output, from: usize, to: usize) Allocator.Error!void {
        try self.text.appendSlice(self.gpa, self.input[from..to]);
    }

    /// Copies input[from..to], and puts the mask where the secret starts.
    pub fn keepThenMask(self: *Output, from: usize, to: usize) Allocator.Error!void {
        try self.keep(from, to);
        try self.add(mask);
    }

    pub fn add(self: *Output, text: []const u8) Allocator.Error!void {
        try self.text.appendSlice(self.gpa, text);
    }
};
