//! Config file: a small subset of TOML.
//! Sections, strings, numbers and true/false. Nothing else is needed.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { apple, anthropic, openai };

pub const Provider = struct {
    name: []const u8,
    kind: Kind,
    /// Model for ask, chat, explain and cmd.
    model: []const u8 = "",
    /// Model for inline suggestions. Empty means: use `model`.
    fast_model: []const u8 = "",
    base_url: []const u8 = "",
    /// Name of the environment variable that holds the key.
    api_key_env: []const u8 = "",
    /// Anthropic only: low, medium, high, xhigh, max. "none" leaves it out.
    effort: []const u8 = "low",

    /// True when requests stay on this machine.
    pub fn isLocal(self: *const Provider) bool {
        if (self.kind == .apple) return true;
        return isLocalUrl(self.base_url);
    }

    pub fn suggestModel(self: *const Provider) []const u8 {
        return if (self.fast_model.len > 0) self.fast_model else self.model;
    }
};

pub fn isLocalUrl(url: []const u8) bool {
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    if (std.mem.indexOfAny(u8, rest, "/?#")) |i| rest = rest[0..i];
    // user@host
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |i| rest = rest[i + 1 ..];
    if (std.mem.startsWith(u8, rest, "[")) {
        const end = std.mem.indexOfScalar(u8, rest, ']') orelse return false;
        return std.mem.eql(u8, rest[1..end], "::1");
    }
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |i| rest = rest[0..i];
    return std.ascii.eqlIgnoreCase(rest, "localhost") or
        std.mem.eql(u8, rest, "127.0.0.1") or
        std.mem.eql(u8, rest, "::1");
}

pub const Config = struct {
    provider: []const u8 = "apple",

    suggest_enabled: bool = true,
    /// Ask the model when history has no answer.
    suggest_ai: bool = true,
    /// Wait this long after the last key before asking the model.
    debounce_ms: u32 = 350,
    /// Do not ask the model for shorter lines.
    min_chars: u32 = 4,
    /// Show sub-commands and flags under the prompt.
    hints: bool = true,

    /// Hide secrets before a cloud request.
    redact: bool = true,
    /// Let inline suggestions use a cloud provider.
    /// Off by default: each key press would send your command line away.
    cloud_suggestions: bool = false,

    providers: []Provider = &.{},

    pub fn find(self: *const Config, name: []const u8) ?*const Provider {
        for (self.providers) |*p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }

    pub fn active(self: *const Config) ?*const Provider {
        return self.find(self.provider);
    }
};

pub const anthropic_url = "https://api.anthropic.com";
pub const openai_url = "https://api.openai.com/v1";

const builtin = [_]Provider{
    .{ .name = "apple", .kind = .apple },
    .{
        .name = "anthropic",
        .kind = .anthropic,
        .model = "claude-opus-5-6",
        .fast_model = "claude-haiku-5-5",
        .base_url = anthropic_url,
        .api_key_env = "ANTHROPIC_API_KEY",
    },
    .{
        .name = "openai",
        .kind = .openai,
        .model = "gpt-5-mini",
        .base_url = openai_url,
        .api_key_env = "OPENAI_API_KEY",
    },
};

pub const default_text =
    \\# Djehuty config. Every line is optional.
    \\# Change a value with:  djehuty config set <key> <value>
    \\
    \\# Which provider answers: apple, anthropic, openai, or a name you add below.
    \\provider = "apple"
    \\
    \\[suggest]
    \\enabled = true
    \\# Ask the model when your history has no match.
    \\ai = true
    \\debounce_ms = 350
    \\min_chars = 4
    \\# Show the drop-down list under the cursor (sub-commands, flags, files, branches).
    \\hints = true
    \\
    \\[privacy]
    \\# Hide passwords, tokens and keys before a cloud request.
    \\redact = true
    \\# Let inline suggestions use a cloud provider.
    \\# Off: only a local model sees what you type.
    \\cloud_suggestions = false
    \\
    \\# [providers.anthropic]
    \\# model = "claude-opus-5-6"
    \\# fast_model = "claude-haiku-5-5"
    \\# effort = "low"
    \\
    \\# [providers.openai]
    \\# model = "gpt-5-mini"
    \\
    \\# A local server that speaks the OpenAI API (LM Studio, Ollama, llama.cpp):
    \\# [providers.lmstudio]
    \\# kind = "openai"
    \\# base_url = "http://localhost:1234/v1"
    \\# model = "qwen2.5-coder-7b-instruct"
    \\
;

pub const Diag = struct {
    line: usize = 0,
    message: []const u8 = "",
};

pub const ParseError = error{ InvalidConfig, OutOfMemory };

fn fail(diag: *Diag, line: usize, message: []const u8) ParseError {
    diag.* = .{ .line = line, .message = message };
    return error.InvalidConfig;
}

const Value = union(enum) {
    string: []const u8,
    int: i64,
    boolean: bool,
};

/// Cut a comment that is not inside quotes.
pub fn stripComment(line: []const u8) []const u8 {
    var in_str = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_str) {
            if (c == '\\') {
                i += 1;
            } else if (c == '"') {
                in_str = false;
            }
        } else if (c == '"') {
            in_str = true;
        } else if (c == '#') {
            return line[0..i];
        }
    }
    return line;
}

pub fn parseValue(arena: Allocator, raw: []const u8) error{ BadValue, OutOfMemory }!Value {
    if (raw.len == 0) return error.BadValue;
    if (raw[0] == '"') {
        if (raw.len < 2 or raw[raw.len - 1] != '"') return error.BadValue;
        const inner = raw[1 .. raw.len - 1];
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            const c = inner[i];
            if (c == '"') return error.BadValue;
            if (c == '\\') {
                i += 1;
                if (i >= inner.len) return error.BadValue;
                switch (inner[i]) {
                    'n' => try out.append(arena, '\n'),
                    't' => try out.append(arena, '\t'),
                    '"' => try out.append(arena, '"'),
                    '\\' => try out.append(arena, '\\'),
                    else => return error.BadValue,
                }
            } else {
                try out.append(arena, c);
            }
        }
        return .{ .string = out.items };
    }
    if (std.mem.eql(u8, raw, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, raw, "false")) return .{ .boolean = false };
    const n = std.fmt.parseInt(i64, raw, 10) catch return error.BadValue;
    return .{ .int = n };
}

fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 48) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// Parse config text. Everything is allocated in `arena`.
pub fn parse(arena: Allocator, text: []const u8, diag: *Diag) ParseError!Config {
    var cfg: Config = .{};
    var providers: std.ArrayList(Provider) = .empty;
    try providers.appendSlice(arena, &builtin);

    const Section = union(enum) { top, suggest, privacy, provider: usize };
    var section: Section = .top;

    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        line_no += 1;
        const line = std.mem.trim(u8, stripComment(raw_line), " \t\r");
        if (line.len == 0) continue;

        if (line[0] == '[') {
            if (line[line.len - 1] != ']') return fail(diag, line_no, "missing ']'");
            const name = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (std.mem.eql(u8, name, "suggest")) {
                section = .suggest;
            } else if (std.mem.eql(u8, name, "privacy")) {
                section = .privacy;
            } else if (std.mem.startsWith(u8, name, "providers.")) {
                const pname = name["providers.".len..];
                if (!validName(pname)) return fail(diag, line_no, "bad provider name");
                var idx: ?usize = null;
                for (providers.items, 0..) |p, i| {
                    if (std.mem.eql(u8, p.name, pname)) idx = i;
                }
                if (idx == null) {
                    try providers.append(arena, .{
                        .name = try arena.dupe(u8, pname),
                        .kind = .openai,
                    });
                    idx = providers.items.len - 1;
                }
                section = .{ .provider = idx.? };
            } else {
                return fail(diag, line_no, "unknown section");
            }
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse
            return fail(diag, line_no, "expected: key = value");
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const raw_value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        const value = parseValue(arena, raw_value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadValue => return fail(diag, line_no, "bad value (use \"text\", a number, true or false)"),
        };

        switch (section) {
            .top => {
                if (std.mem.eql(u8, key, "provider")) {
                    cfg.provider = try wantString(diag, line_no, value);
                } else return fail(diag, line_no, "unknown key");
            },
            .suggest => {
                if (std.mem.eql(u8, key, "enabled")) {
                    cfg.suggest_enabled = try wantBool(diag, line_no, value);
                } else if (std.mem.eql(u8, key, "ai")) {
                    cfg.suggest_ai = try wantBool(diag, line_no, value);
                } else if (std.mem.eql(u8, key, "hints")) {
                    cfg.hints = try wantBool(diag, line_no, value);
                } else if (std.mem.eql(u8, key, "debounce_ms")) {
                    cfg.debounce_ms = try wantInt(diag, line_no, value, 0, 10_000);
                } else if (std.mem.eql(u8, key, "min_chars")) {
                    cfg.min_chars = try wantInt(diag, line_no, value, 1, 1000);
                } else return fail(diag, line_no, "unknown key");
            },
            .privacy => {
                if (std.mem.eql(u8, key, "redact")) {
                    cfg.redact = try wantBool(diag, line_no, value);
                } else if (std.mem.eql(u8, key, "cloud_suggestions")) {
                    cfg.cloud_suggestions = try wantBool(diag, line_no, value);
                } else return fail(diag, line_no, "unknown key");
            },
            .provider => |i| {
                const p = &providers.items[i];
                if (std.mem.eql(u8, key, "kind")) {
                    const s = try wantString(diag, line_no, value);
                    p.kind = std.meta.stringToEnum(Kind, s) orelse
                        return fail(diag, line_no, "kind must be apple, anthropic or openai");
                } else if (std.mem.eql(u8, key, "model")) {
                    p.model = try wantString(diag, line_no, value);
                } else if (std.mem.eql(u8, key, "fast_model")) {
                    p.fast_model = try wantString(diag, line_no, value);
                } else if (std.mem.eql(u8, key, "base_url")) {
                    const s = try wantString(diag, line_no, value);
                    if (!std.mem.startsWith(u8, s, "https://") and !std.mem.startsWith(u8, s, "http://"))
                        return fail(diag, line_no, "base_url must start with http:// or https://");
                    p.base_url = std.mem.trimEnd(u8, s, "/");
                } else if (std.mem.eql(u8, key, "api_key_env")) {
                    p.api_key_env = try wantString(diag, line_no, value);
                } else if (std.mem.eql(u8, key, "effort")) {
                    const s = try wantString(diag, line_no, value);
                    const ok = for ([_][]const u8{ "low", "medium", "high", "xhigh", "max", "none" }) |e| {
                        if (std.mem.eql(u8, e, s)) break true;
                    } else false;
                    if (!ok) return fail(diag, line_no, "effort must be low, medium, high, xhigh, max or none");
                    p.effort = s;
                } else return fail(diag, line_no, "unknown key");
            },
        }
    }

    cfg.providers = providers.items;

    const act = cfg.active() orelse return fail(diag, 0, "provider is not defined (add a [providers.<name>] section)");
    if (act.kind != .apple) {
        if (act.model.len == 0) return fail(diag, 0, "the active provider has no model");
        if (act.base_url.len == 0) return fail(diag, 0, "the active provider has no base_url");
        // A key sent over plain http to another machine can be read on the way.
        if (std.mem.startsWith(u8, act.base_url, "http://") and !act.isLocal())
            return fail(diag, 0, "base_url must use https:// unless it points to this machine");
    }
    return cfg;
}

fn wantString(diag: *Diag, line: usize, v: Value) ParseError![]const u8 {
    switch (v) {
        .string => |s| {
            // These values go into URLs and HTTP headers.
            for (s) |c| {
                if (c < 0x20 or c == 0x7f) return fail(diag, line, "text must not contain line breaks or control characters");
            }
            return s;
        },
        else => return fail(diag, line, "expected text in quotes"),
    }
}

fn wantBool(diag: *Diag, line: usize, v: Value) ParseError!bool {
    return switch (v) {
        .boolean => |b| b,
        else => fail(diag, line, "expected true or false"),
    };
}

fn wantInt(diag: *Diag, line: usize, v: Value, min: i64, max: i64) ParseError!u32 {
    return switch (v) {
        .int => |n| if (n >= min and n <= max) @intCast(n) else fail(diag, line, "number is out of range"),
        else => fail(diag, line, "expected a number"),
    };
}

const edit = @import("config/edit.zig");
pub const getValue = edit.getValue;
pub const setValue = edit.setValue;
