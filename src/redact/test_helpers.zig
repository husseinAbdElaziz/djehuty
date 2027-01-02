//! For the tests of the redact rules.

const std = @import("std");
const testing = std.testing;
const redact = @import("../redact.zig").redact;

/// Sample keys. They have the right shape, but they are made up.
pub const gh_token = "ghp_0123456789abcdefghijklmnopqrstuvwxyz";
pub const stripe_key = "sk_live_51H8xQ2eZvKYlo2C0aBcDeFgHiJkLmNoP";
pub const jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcDEF123_-x";

pub fn expectRedacted(input: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    const got = try redact(gpa, input);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
    // Running it twice changes nothing.
    const again = try redact(gpa, got);
    defer gpa.free(again);
    try testing.expectEqualStrings(want, again);
}
