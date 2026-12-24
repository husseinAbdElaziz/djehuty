const std = @import("std");
const testing = std.testing;
const keychain = @import("keychain.zig");
const delete = keychain.delete;
const set = keychain.set;
const get = keychain.get;

test "missing key reads as null" {
    const got = get(std.testing.allocator, "djehuty-test-account-that-does-not-exist") catch |err| switch (err) {
        // No Keychain in this session (CI, sandbox). Nothing to check.
        error.KeychainFailed => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expect(got == null);
}

test "set, get, replace, delete" {
    const gpa = std.testing.allocator;
    const account = "djehuty-unit-test";
    set(account, "first") catch return error.SkipZigTest;
    defer _ = delete(account) catch false;
    {
        const got = (try get(gpa, account)).?;
        defer gpa.free(got);
        try std.testing.expectEqualStrings("first", got);
    }
    try set(account, "second-longer");
    {
        const got = (try get(gpa, account)).?;
        defer gpa.free(got);
        try std.testing.expectEqualStrings("second-longer", got);
    }
    try std.testing.expect(try delete(account));
    try std.testing.expect(!try delete(account));
    try std.testing.expect(try get(gpa, account) == null);
}
