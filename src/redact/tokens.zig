//! Known token shapes, like "ghp_..." and "sk-...", and JWTs.

const std = @import("std");
const helpers = @import("test_helpers.zig");
const expectRedacted = helpers.expectRedacted;
const gh_token = helpers.gh_token;
const jwt = helpers.jwt;

const Body = enum {
    /// Letters and digits only.
    solid,
    /// Letters, digits, "_", "-" and ".".
    dashed,
};

const Need = enum {
    /// A digit, so words like "sk-toggle-button-group" stay.
    digit,
    /// A digit, or upper and lower case mixed.
    digit_or_case,
    /// The prefix and the length are enough.
    nothing,
};

const Prefix = struct {
    text: []const u8,
    /// The whole token length.
    min_len: usize,
    body: Body = .dashed,
    need: Need = .digit,
};

/// Well known token shapes.
const prefixes = [_]Prefix{
    .{ .text = "sk-ant-", .min_len = 20 },
    .{ .text = "sk-proj-", .min_len = 20 },
    .{ .text = "sk-", .min_len = 20 },
    .{ .text = "sk_live_", .min_len = 16, .body = .solid, .need = .digit_or_case },
    .{ .text = "sk_test_", .min_len = 16, .body = .solid, .need = .digit_or_case },
    .{ .text = "rk_live_", .min_len = 16, .body = .solid, .need = .digit_or_case },
    .{ .text = "rk_test_", .min_len = 16, .body = .solid, .need = .digit_or_case },
    .{ .text = "pk_live_", .min_len = 16, .body = .solid, .need = .digit_or_case },
    .{ .text = "ghp_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "gho_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "ghu_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "ghs_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "ghr_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "github_pat_", .min_len = 20, .need = .digit_or_case },
    .{ .text = "glpat-", .min_len = 16, .need = .digit_or_case },
    .{ .text = "glptt-", .min_len = 16, .need = .digit_or_case },
    .{ .text = "glrt-", .min_len = 16, .need = .digit_or_case },
    .{ .text = "gldt-", .min_len = 16, .need = .digit_or_case },
    .{ .text = "xoxb-", .min_len = 16 },
    .{ .text = "xoxp-", .min_len = 16 },
    .{ .text = "xoxa-", .min_len = 16 },
    .{ .text = "xoxs-", .min_len = 16 },
    .{ .text = "xoxe-", .min_len = 16 },
    .{ .text = "xoxr-", .min_len = 16 },
    .{ .text = "xapp-", .min_len = 16 },
    // An AWS key id is 20 capital letters and digits. Some have no digit at all.
    .{ .text = "AKIA", .min_len = 20, .body = .solid, .need = .nothing },
    .{ .text = "ASIA", .min_len = 20, .body = .solid, .need = .nothing },
    .{ .text = "AIza", .min_len = 30, .need = .digit_or_case },
    // Hugging Face: "hf_" and 34 letters, without digits.
    .{ .text = "hf_", .min_len = 30, .body = .solid, .need = .digit_or_case },
    .{ .text = "npm_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "pypi-", .min_len = 20, .need = .digit_or_case },
    .{ .text = "dop_v1_", .min_len = 20, .body = .solid },
    .{ .text = "doo_v1_", .min_len = 20, .body = .solid },
    .{ .text = "dor_v1_", .min_len = 20, .body = .solid },
    .{ .text = "SG.", .min_len = 20 },
    .{ .text = "hvs.", .min_len = 20, .need = .digit_or_case },
    .{ .text = "hvb.", .min_len = 20, .need = .digit_or_case },
    .{ .text = "ya29.", .min_len = 20, .need = .digit_or_case },
    .{ .text = "GOCSPX-", .min_len = 20, .need = .digit_or_case },
    .{ .text = "dckr_pat_", .min_len = 20, .need = .digit_or_case },
    .{ .text = "shpat_", .min_len = 20, .body = .solid },
    .{ .text = "shpss_", .min_len = 20, .body = .solid },
    .{ .text = "shpca_", .min_len = 20, .body = .solid },
    .{ .text = "shppa_", .min_len = 20, .body = .solid },
    .{ .text = "gsk_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "xai-", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "r8_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "pplx-", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "whsec_", .min_len = 20, .need = .digit_or_case },
    .{ .text = "tskey-", .min_len = 20, .need = .digit_or_case },
    .{ .text = "dapi", .min_len = 36, .body = .solid },
};

/// True for a byte that can start a known token, so we skip the search on most bytes.
const token_start: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for (prefixes) |p| table[p.text[0]] = true;
    // "eyJ...": a JWT.
    table['e'] = true;
    break :blk table;
};

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn tokenEnd(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and isTokenChar(s[i])) i += 1;
    return i;
}

fn alnumEnd(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and std.ascii.isAlphanumeric(s[i])) i += 1;
    return i;
}

fn hasDigit(s: []const u8) bool {
    for (s) |c| {
        if (std.ascii.isDigit(c)) return true;
    }
    return false;
}

fn hasBothCases(s: []const u8) bool {
    var lower = false;
    var upper = false;
    for (s) |c| {
        if (std.ascii.isLower(c)) lower = true;
        if (std.ascii.isUpper(c)) upper = true;
    }
    return lower and upper;
}

/// "eyJ..." with two dots is a JWT.
fn jwtEnd(s: []const u8, start: usize) ?usize {
    if (!std.mem.startsWith(u8, s[start..], "eyJ")) return null;
    var i = start;
    var dots: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '.') {
            dots += 1;
        } else if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '=')) {
            break;
        }
    }
    if (dots >= 2 and i - start >= 30) return i;
    return null;
}

/// A token can't start in the middle of a word, but it can come right after an escape
/// like "\n" or "%20". `fresh` is the place after a color code.
fn tokenBoundary(s: []const u8, i: usize, fresh: usize) bool {
    if (i == 0 or i == fresh) return true;
    const p = s[i - 1];
    if (!std.ascii.isAlphanumeric(p)) return true;
    if (i >= 2 and s[i - 2] == '\\' and (p == 'n' or p == 't' or p == 'r')) return true;
    return i >= 3 and s[i - 3] == '%' and std.ascii.isHex(s[i - 2]) and std.ascii.isHex(p);
}

/// The end of the token or JWT that starts at `i`, or null.
pub fn tokenAt(s: []const u8, i: usize, fresh: usize) ?usize {
    if (!token_start[s[i]] or !tokenBoundary(s, i, fresh)) return null;
    for (prefixes) |p| {
        if (!std.mem.startsWith(u8, s[i..], p.text)) continue;
        const from = i + p.text.len;
        const end = if (p.body == .solid) alnumEnd(s, from) else tokenEnd(s, from);
        const body = s[from..end];
        const fits = switch (p.need) {
            .digit => hasDigit(body),
            .digit_or_case => hasDigit(body) or hasBothCases(body),
            .nothing => true,
        };
        if (end - i >= p.min_len and fits) return end;
        break;
    }
    return jwtEnd(s, i);
}

test "known token prefixes" {
    try expectRedacted(
        "curl -H x-api-key:sk-ant-api03-abcdefghijklmnopqrstuvwxyz https://x",
        "curl -H x-api-key:[REDACTED] https://x",
    );
    try expectRedacted("export GH=ghp_0123456789abcdefghijklmnopqrstuvwxyz", "export GH=[REDACTED]");
    try expectRedacted("AKIAIOSFODNN7EXAMPLE is my key", "[REDACTED] is my key");
}

test "short look-alikes are kept" {
    try expectRedacted("sk-learn is a library", "sk-learn is a library");
    try expectRedacted("ls ghp_", "ls ghp_");
}

test "jwt" {
    try expectRedacted(
        "t eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcDEF123_-x end",
        "t [REDACTED] end",
    );
}

test "scan: known tokens in odd places" {
    try expectRedacted("login('hf_AbCdEfGhIjKlMnOpQrStUvWxYzAbCdEfGh')", "login('[REDACTED]')");
    try expectRedacted("-" ++ gh_token, "-[REDACTED]");
    try expectRedacted("\x1b[32m" ++ gh_token ++ "\x1b[0m", "\x1b[32m[REDACTED]\x1b[0m");
    try expectRedacted("\x1b[31mpassword=hunter2", "\x1b[31mpassword=[REDACTED]");
    try expectRedacted("a\\nsk-ant-api03-abcdefghijklmnopqrstuvwxyz", "a\\n[REDACTED]");
    try expectRedacted("x%20" ++ jwt, "x%20[REDACTED]");
    try expectRedacted("xoxe.xoxp-1-abcdef0123456789", "xoxe.[REDACTED]");
    try expectRedacted("vault login hvs.CAESIabcdefghij0123456789", "vault login [REDACTED]");
    try expectRedacted("echo dckr_pat_abcDEF0123456789xyz | docker login -u bob --password-stdin", "echo [REDACTED] | docker login -u bob --password-stdin");
    try expectRedacted("Bearer ya29.a0AbCdEf0123456789-xyz", "Bearer [REDACTED]");
}
