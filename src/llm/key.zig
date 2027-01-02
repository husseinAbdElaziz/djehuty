//! The API key of a provider: where it comes from, and what to tell the user when it's missing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;

const config = @import("../config.zig");
const keychain = @import("../keychain.zig");
const platform = @import("../platform.zig");
const Shell = @import("../shell.zig").Shell;

/// What the key variable of a provider holds, without the spaces around it.
/// Null when it isn't set or is empty.
fn envValue(env: *const EnvMap, p: *const config.Provider) ?[]const u8 {
    if (p.api_key_env.len == 0) return null;
    const text = std.mem.trim(u8, env.get(p.api_key_env) orelse return null, " \t\r\n");
    return if (text.len > 0) text else null;
}

/// True when `resolveKey` takes the key from the environment.
pub fn keySourceEnv(env: *const EnvMap, p: *const config.Provider) bool {
    if (!p.maySendKey()) return false;
    return keyLooksValid(envValue(env, p) orelse return false);
}

/// The key goes into an HTTP header, so no spaces or line breaks.
pub fn keyLooksValid(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| {
        if (c < 0x21 or c == 0x7f) return false;
    }
    return true;
}

/// Shown when we don't send the key, because the provider uses plain http.
pub fn plainHttpHint(arena: Allocator, provider: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "a stored key isn't sent over plain http. To send one: djehuty config set providers.{s}.api_key_env MY_API_KEY",
        .{provider},
    );
}

/// Shown when there's no key for a provider. `shell` is for the name of the start file.
pub fn keyHint(arena: Allocator, shell: Shell, provider: []const u8, env_name: []const u8) Allocator.Error![]const u8 {
    if (platform.is_mac) {
        if (env_name.len == 0) return std.fmt.allocPrint(arena, "Run: djehuty key set {s}", .{provider});
        return std.fmt.allocPrint(arena, "Run: djehuty key set {s}   (or set {s})", .{ provider, env_name });
    }
    if (platform.is_windows) return std.fmt.allocPrint(
        arena,
        "Add this line to $PROFILE and open a new terminal: $env:{s} = '<your key>'",
        .{if (env_name.len > 0) env_name else "MY_API_KEY"},
    );
    if (env_name.len > 0) {
        return std.fmt.allocPrint(arena, "Set it in your shell: export {s}=<your key>   (put the line in {s} to keep it)", .{ env_name, shell.envFile() });
    }
    // There's no variable name in the config yet, so ask for that first.
    return std.fmt.allocPrint(
        arena,
        "Run: djehuty config set providers.{s}.api_key_env MY_API_KEY   then: export MY_API_KEY=<your key>",
        .{provider},
    );
}

/// Environment first, then the Keychain. Caller frees.
/// A broken key (with a line break in it) counts as no key.
/// KeychainFailed: the Mac didn't let us ask, like when the Keychain is locked.
pub fn resolveKey(gpa: Allocator, env: *const EnvMap, p: *const config.Provider) keychain.Error!?[]u8 {
    if (!p.maySendKey()) return null;
    if (envValue(env, p)) |text| return if (keyLooksValid(text)) try gpa.dupe(u8, text) else null;
    const from_keychain = keychain.get(gpa, p.name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Only a Mac has a Keychain.
        error.KeychainFailed => return if (platform.is_mac) err else null,
    };
    if (from_keychain) |k| {
        defer gpa.free(k);
        const t = std.mem.trim(u8, k, " \t\r\n");
        if (!keyLooksValid(t)) return null;
        return try gpa.dupe(u8, t);
    }
    return null;
}

test "a stored key is not sent over plain http" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("OPENAI_API_KEY", "sk-real-key");

    // The built-in openai entry, with only its base_url changed to a local port.
    var p: config.Provider = .{ .name = "djehuty-test-no-such-provider", .kind = .openai, .base_url = "http://localhost:1234/v1", .api_key_env = "OPENAI_API_KEY" };
    try std.testing.expect(try resolveKey(gpa, &env, &p) == null);
    try std.testing.expect(!keySourceEnv(&env, &p));

    // The config names the variable, so the user asked for it.
    p.key_env_in_file = true;
    const key = (try resolveKey(gpa, &env, &p)).?;
    defer gpa.free(key);
    try std.testing.expectEqualStrings("sk-real-key", key);

    // https is always fine.
    p.key_env_in_file = false;
    p.base_url = "https://api.openai.com/v1";
    const sent = (try resolveKey(gpa, &env, &p)).?;
    defer gpa.free(sent);
    try std.testing.expectEqualStrings("sk-real-key", sent);

    // A value we can't send is no key, and `doctor` must not say it comes from the variable.
    try env.put("OPENAI_API_KEY", "sk broken key");
    try std.testing.expect(try resolveKey(gpa, &env, &p) == null);
    try std.testing.expect(!keySourceEnv(&env, &p));
    try env.put("OPENAI_API_KEY", " sk-real-key\n");
    try std.testing.expect(keySourceEnv(&env, &p));
}

test "a key with a line break is not a key" {
    try std.testing.expect(keyLooksValid("sk-ant-abc123"));
    try std.testing.expect(!keyLooksValid("abc\nX-Injected: yes"));
    try std.testing.expect(!keyLooksValid("abc\r\nX: y"));
    try std.testing.expect(!keyLooksValid("two words"));
    try std.testing.expect(!keyLooksValid(""));
}
