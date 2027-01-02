//! What we showed and what the user took, for `djehuty stats`.

const std = @import("std");

/// Where a text came from. The same names as in the daemon.
pub const Source = @import("../stats.zig").Source;

pub const Counts = struct {
    shown: [n_sources]u32 = @splat(0),
    took: [n_sources]u32 = @splat(0),

    const n_sources = std.enums.values(Source).len;

    pub fn show(self: *Counts, source: Source) void {
        self.shown[@backingInt(source)] = 1;
    }

    /// Counts letters the user didn't have to type. We only keep the number.
    pub fn take(self: *Counts, source: Source, text: []const u8) void {
        self.took[@backingInt(source)] +|= @intCast(std.unicode.utf8CountCodepoints(text) catch text.len);
    }

    /// Writes the counts, like "history:1:12,list:0:4".
    pub fn write(self: *const Counts, out: *std.Io.Writer) std.Io.Writer.Error!void {
        var first = true;
        for (std.enums.values(Source), self.shown, self.took) |source, shown, took| {
            if (shown + took == 0) continue;
            try out.print("{s}{s}:{d}:{d}", .{ if (first) "" else ",", @tagName(source), shown, took });
            first = false;
        }
    }
};
