//! What kind of file a changed file is. Code counts more than docs and tests.

const std = @import("std");

/// How much a changed line in this file counts.
pub fn weightOf(name: []const u8) usize {
    if (isNoise(name)) return 0;
    if (isDocs(name)) return 3;
    if (isTest(name)) return 1;
    return 10;
}

/// Lock files and minified files. Their text says nothing about the change.
pub fn isNoise(name: []const u8) bool {
    for ([_][]const u8{ ".lock", "-lock.json", "-lock.yaml", "go.sum", ".min.js" }) |end| {
        if (std.mem.endsWith(u8, name, end)) return true;
    }
    return false;
}

/// Files that are made to hold keys and passwords.
pub fn holdsSecrets(name: []const u8) bool {
    const base = std.fs.path.basenamePosix(name);
    for ([_][]const u8{ ".env", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", ".netrc", "_netrc", ".npmrc", ".pypirc", ".pgpass", ".htpasswd", "credentials", "secrets." }) |start| {
        if (std.ascii.startsWithIgnoreCase(base, start)) return true;
    }
    for ([_][]const u8{ ".env", ".pem", ".key", ".p8", ".p12", ".pfx", ".jks", ".keystore", ".ppk", ".tfvars" }) |end| {
        if (std.ascii.endsWithIgnoreCase(base, end)) return true;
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
