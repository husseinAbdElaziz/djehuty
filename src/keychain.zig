//! API keys in the macOS Keychain.
//! One item per provider: service "djehuty", account = provider name.
//!
//! We only open the Security framework when we need a key.
//! Linking it adds about 5 ms to every start.

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");

pub const service = "djehuty";

pub const Error = error{ KeychainFailed, OutOfMemory };

const Ref = ?*const anyopaque;
const OSStatus = i32;
const err_success: OSStatus = 0;
const err_not_found: OSStatus = -25300;
const err_duplicate: OSStatus = -25299;
const utf8_encoding: u32 = 0x08000100;

/// The functions and constants we use, looked up by name at run time.
const Api = struct {
    CFStringCreateWithBytes: *const fn (Ref, [*]const u8, isize, u32, u8) callconv(.c) Ref,
    CFDataCreate: *const fn (Ref, [*]const u8, isize) callconv(.c) Ref,
    CFDataGetLength: *const fn (Ref) callconv(.c) isize,
    CFDataGetBytePtr: *const fn (Ref) callconv(.c) [*]const u8,
    CFDictionaryCreate: *const fn (Ref, [*]const Ref, [*]const Ref, isize, Ref, Ref) callconv(.c) Ref,
    CFRelease: *const fn (Ref) callconv(.c) void,
    SecItemCopyMatching: *const fn (Ref, *Ref) callconv(.c) OSStatus,
    SecItemAdd: *const fn (Ref, ?*Ref) callconv(.c) OSStatus,
    SecItemUpdate: *const fn (Ref, Ref) callconv(.c) OSStatus,
    SecItemDelete: *const fn (Ref) callconv(.c) OSStatus,

    // Addresses of the callback tables.
    kCFTypeDictionaryKeyCallBacks: Ref,
    kCFTypeDictionaryValueCallBacks: Ref,

    // Constant objects.
    kCFBooleanTrue: Ref,
    kSecClass: Ref,
    kSecClassGenericPassword: Ref,
    kSecAttrService: Ref,
    kSecAttrAccount: Ref,
    kSecReturnData: Ref,
    kSecMatchLimit: Ref,
    kSecMatchLimitOne: Ref,
    kSecValueData: Ref,
};

var api_cache: ?Api = null;
var api_lock: std.atomic.Mutex = .unlocked;

fn loadApi() Error!*const Api {
    // On Linux the keys come from environment variables.
    if (comptime !platform.is_mac) return error.KeychainFailed;

    while (!api_lock.tryLock()) std.atomic.spinLoopHint();
    defer api_lock.unlock();
    if (api_cache) |*a| return a;

    const cf = std.c.dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", .{ .LAZY = true }) orelse
        return error.KeychainFailed;
    const sec = std.c.dlopen("/System/Library/Frameworks/Security.framework/Security", .{ .LAZY = true }) orelse
        return error.KeychainFailed;

    var api: Api = undefined;
    inline for (comptime std.meta.fieldNames(Api)) |name| {
        const lib = if (comptime std.mem.startsWith(u8, name, "Sec") or std.mem.startsWith(u8, name, "kSec")) sec else cf;
        const sym = std.c.dlsym(lib, name) orelse return error.KeychainFailed;
        if (comptime std.mem.endsWith(u8, name, "CallBacks")) {
            // We want the address of the table itself.
            @field(api, name) = sym;
        } else if (comptime name[0] == 'k') {
            // The symbol is a variable that holds the object.
            const holder: *const Ref = @ptrCast(@alignCast(sym));
            @field(api, name) = holder.*;
        } else {
            @field(api, name) = @ptrCast(@alignCast(sym));
        }
    }
    api_cache = api;
    return &api_cache.?;
}

fn cfString(api: *const Api, s: []const u8) Error!Ref {
    return api.CFStringCreateWithBytes(null, s.ptr, @intCast(s.len), utf8_encoding, 0) orelse error.KeychainFailed;
}

fn dict(api: *const Api, keys: []const Ref, vals: []const Ref) Error!Ref {
    return api.CFDictionaryCreate(
        null,
        keys.ptr,
        vals.ptr,
        @intCast(keys.len),
        api.kCFTypeDictionaryKeyCallBacks,
        api.kCFTypeDictionaryValueCallBacks,
    ) orelse error.KeychainFailed;
}

/// Null when there is none. Caller frees.
pub fn get(gpa: Allocator, account: []const u8) Error!?[]u8 {
    const api = try loadApi();
    const svc = try cfString(api, service);
    defer api.CFRelease(svc);
    const acct = try cfString(api, account);
    defer api.CFRelease(acct);

    const keys = [_]Ref{ api.kSecClass, api.kSecAttrService, api.kSecAttrAccount, api.kSecReturnData, api.kSecMatchLimit };
    const vals = [_]Ref{ api.kSecClassGenericPassword, svc, acct, api.kCFBooleanTrue, api.kSecMatchLimitOne };
    const query = try dict(api, &keys, &vals);
    defer api.CFRelease(query);

    var out: Ref = null;
    const status = api.SecItemCopyMatching(query, &out);
    if (status == err_not_found) return null;
    if (status != err_success or out == null) return error.KeychainFailed;
    defer api.CFRelease(out);

    const len: usize = @intCast(api.CFDataGetLength(out));
    const copy = try gpa.alloc(u8, len);
    if (len > 0) @memcpy(copy, api.CFDataGetBytePtr(out)[0..len]);
    return copy;
}

/// Replaces the old key.
pub fn set(account: []const u8, secret: []const u8) Error!void {
    const api = try loadApi();
    const svc = try cfString(api, service);
    defer api.CFRelease(svc);
    const acct = try cfString(api, account);
    defer api.CFRelease(acct);
    const data = api.CFDataCreate(null, secret.ptr, @intCast(secret.len)) orelse return error.KeychainFailed;
    defer api.CFRelease(data);

    const add_keys = [_]Ref{ api.kSecClass, api.kSecAttrService, api.kSecAttrAccount, api.kSecValueData };
    const add_vals = [_]Ref{ api.kSecClassGenericPassword, svc, acct, data };
    const add = try dict(api, &add_keys, &add_vals);
    defer api.CFRelease(add);

    var status = api.SecItemAdd(add, null);
    if (status == err_duplicate) {
        const q_keys = [_]Ref{ api.kSecClass, api.kSecAttrService, api.kSecAttrAccount };
        const q_vals = [_]Ref{ api.kSecClassGenericPassword, svc, acct };
        const query = try dict(api, &q_keys, &q_vals);
        defer api.CFRelease(query);
        const u_keys = [_]Ref{api.kSecValueData};
        const u_vals = [_]Ref{data};
        const update = try dict(api, &u_keys, &u_vals);
        defer api.CFRelease(update);
        status = api.SecItemUpdate(query, update);
    }
    if (status != err_success) return error.KeychainFailed;
}

/// False when there was none.
pub fn delete(account: []const u8) Error!bool {
    const api = try loadApi();
    const svc = try cfString(api, service);
    defer api.CFRelease(svc);
    const acct = try cfString(api, account);
    defer api.CFRelease(acct);
    const keys = [_]Ref{ api.kSecClass, api.kSecAttrService, api.kSecAttrAccount };
    const vals = [_]Ref{ api.kSecClassGenericPassword, svc, acct };
    const query = try dict(api, &keys, &vals);
    defer api.CFRelease(query);
    const status = api.SecItemDelete(query);
    if (status == err_not_found) return false;
    if (status != err_success) return error.KeychainFailed;
    return true;
}

test "missing key reads as null" {
    const got = get(std.testing.allocator, "djehuty-test-account-that-does-not-exist") catch |err| switch (err) {
        // There's no Keychain in CI or a sandbox.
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
