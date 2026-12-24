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
fn stripComment(line: []const u8) []const u8 {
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

fn parseValue(arena: Allocator, raw: []const u8) error{ BadValue, OutOfMemory }!Value {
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

/// Write a value the way the file wants it: bare for numbers and booleans, quoted for text.
fn formatValue(gpa: Allocator, out: *std.ArrayList(u8), value: []const u8) Allocator.Error!void {
    const is_int = if (std.fmt.parseInt(i64, value, 10)) |_| true else |_| false;
    const bare = is_int or std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false");
    if (bare) {
        try out.appendSlice(gpa, value);
        return;
    }
    try out.append(gpa, '"');
    for (value) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
}

/// Split "providers.x.model" into section "providers.x" and key "model".
fn splitKey(dotted: []const u8) struct { section: []const u8, key: []const u8 } {
    if (std.mem.lastIndexOfScalar(u8, dotted, '.')) |i| {
        return .{ .section = dotted[0..i], .key = dotted[i + 1 ..] };
    }
    return .{ .section = "", .key = dotted };
}

fn sectionName(line: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, stripComment(line), " \t\r");
    if (t.len >= 2 and t[0] == '[' and t[t.len - 1] == ']') {
        return std.mem.trim(u8, t[1 .. t.len - 1], " \t");
    }
    return null;
}

fn lineKey(line: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, stripComment(line), " \t\r");
    if (t.len == 0 or t[0] == '[') return null;
    const eq = std.mem.indexOfScalar(u8, t, '=') orelse return null;
    return std.mem.trim(u8, t[0..eq], " \t");
}

/// Read the raw value of a key, without quotes. Null when it is not set.
pub fn getValue(arena: Allocator, text: []const u8, dotted: []const u8) Allocator.Error!?[]const u8 {
    const want = splitKey(dotted);
    var current: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (sectionName(line)) |s| {
            current = s;
            continue;
        }
        if (!std.mem.eql(u8, current, want.section)) continue;
        const k = lineKey(line) orelse continue;
        if (!std.mem.eql(u8, k, want.key)) continue;
        const t = std.mem.trim(u8, stripComment(line), " \t\r");
        const raw = std.mem.trim(u8, t[std.mem.indexOfScalar(u8, t, '=').? + 1 ..], " \t");
        const v = parseValue(arena, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadValue => return raw,
        };
        return switch (v) {
            .string => |s| s,
            else => raw,
        };
    }
    return null;
}

/// Return new config text with one key changed. Comments and order are kept.
pub fn setValue(gpa: Allocator, text: []const u8, dotted: []const u8, value: []const u8) Allocator.Error![]u8 {
    const want = splitKey(dotted);

    var new_line: std.ArrayList(u8) = .empty;
    defer new_line.deinit(gpa);
    try new_line.appendSlice(gpa, want.key);
    try new_line.appendSlice(gpa, " = ");
    try formatValue(gpa, &new_line, value);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    // First pass: find where the line goes.
    var current: []const u8 = "";
    var in_section = want.section.len == 0;
    var section_found = in_section;
    var replace_at: ?usize = null; // line index to replace
    var insert_after: ?usize = null; // last useful line of the section
    var idx: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| : (idx += 1) {
        if (sectionName(line)) |s| {
            current = s;
            in_section = std.mem.eql(u8, current, want.section);
            if (in_section) {
                section_found = true;
                insert_after = idx;
            }
            continue;
        }
        if (!in_section) continue;
        if (lineKey(line)) |k| {
            insert_after = idx;
            if (std.mem.eql(u8, k, want.key) and replace_at == null) replace_at = idx;
        }
    }

    // Second pass: write.
    idx = 0;
    var wrote = false;
    it = std.mem.splitScalar(u8, text, '\n');
    const top_no_keys = want.section.len == 0 and insert_after == null and replace_at == null;
    if (top_no_keys) {
        try out.appendSlice(gpa, new_line.items);
        try out.append(gpa, '\n');
        wrote = true;
    }
    var first = true;
    while (it.next()) |line| : (idx += 1) {
        if (!first) try out.append(gpa, '\n');
        first = false;
        if (replace_at != null and replace_at.? == idx) {
            try out.appendSlice(gpa, new_line.items);
            wrote = true;
            continue;
        }
        try out.appendSlice(gpa, line);
        if (!wrote and replace_at == null and insert_after != null and insert_after.? == idx) {
            try out.append(gpa, '\n');
            try out.appendSlice(gpa, new_line.items);
            wrote = true;
        }
    }
    if (!wrote) {
        // The section does not exist yet.
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
        if (!section_found) {
            try out.append(gpa, '\n');
            try out.append(gpa, '[');
            try out.appendSlice(gpa, want.section);
            try out.appendSlice(gpa, "]\n");
        }
        try out.appendSlice(gpa, new_line.items);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

test "defaults parse" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(), default_text, &diag);
    try std.testing.expectEqualStrings("apple", cfg.provider);
    try std.testing.expect(cfg.redact);
    try std.testing.expect(!cfg.cloud_suggestions);
    try std.testing.expectEqual(@as(u32, 350), cfg.debounce_ms);
    try std.testing.expect(cfg.active().?.isLocal());
    try std.testing.expectEqualStrings("claude-haiku-5-5", cfg.find("anthropic").?.suggestModel());
}

test "empty file gives defaults" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(), "", &diag);
    try std.testing.expectEqualStrings("apple", cfg.provider);
    try std.testing.expectEqual(@as(usize, 3), cfg.providers.len);
}

test "custom provider" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(),
        \\provider = "lmstudio" # local
        \\[providers.lmstudio]
        \\base_url = "http://localhost:1234/v1/"
        \\model = "qwen # not a comment"
    , &diag);
    const p = cfg.active().?;
    try std.testing.expectEqual(Kind.openai, p.kind);
    try std.testing.expectEqualStrings("http://localhost:1234/v1", p.base_url);
    try std.testing.expectEqualStrings("qwen # not a comment", p.model);
    try std.testing.expect(p.isLocal());
}

test "errors carry a line number" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    try std.testing.expectError(error.InvalidConfig, parse(arena_state.allocator(), "provider = \"apple\"\n[suggest]\nenabeld = true\n", &diag));
    try std.testing.expectEqual(@as(usize, 3), diag.line);
    try std.testing.expectError(error.InvalidConfig, parse(arena_state.allocator(), "provider = \"nope\"\n", &diag));
    try std.testing.expectError(error.InvalidConfig, parse(arena_state.allocator(), "[suggest]\ndebounce_ms = \"fast\"\n", &diag));
}

test "plain http to a remote host is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    try std.testing.expectError(error.InvalidConfig, parse(arena_state.allocator(),
        \\provider = "x"
        \\[providers.x]
        \\base_url = "http://example.com/v1"
        \\model = "m"
    , &diag));
}

test "isLocalUrl" {
    try std.testing.expect(isLocalUrl("http://localhost:1234/v1"));
    try std.testing.expect(isLocalUrl("http://127.0.0.1"));
    try std.testing.expect(isLocalUrl("http://[::1]:8080/v1"));
    try std.testing.expect(!isLocalUrl("https://api.openai.com/v1"));
    try std.testing.expect(!isLocalUrl("http://localhost.evil.com/v1"));
    try std.testing.expect(!isLocalUrl("http://localhost@evil.com/v1"));
}

test "setValue replaces, inserts and appends" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Replace a top level key. The comment above it stays.
    const a = try setValue(gpa, default_text, "provider", "anthropic");
    defer gpa.free(a);
    try std.testing.expect(std.mem.indexOf(u8, a, "provider = \"anthropic\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, a, "provider = \"apple\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, a, "# Which provider answers") != null);

    // Replace inside a section, value stays bare.
    const b = try setValue(gpa, a, "suggest.debounce_ms", "200");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("200", (try getValue(arena, b, "suggest.debounce_ms")).?);

    // New section.
    const c = try setValue(gpa, b, "providers.anthropic.model", "claude-haiku-5-5");
    defer gpa.free(c);
    try std.testing.expectEqualStrings("claude-haiku-5-5", (try getValue(arena, c, "providers.anthropic.model")).?);

    // New key in a section that exists now.
    const d = try setValue(gpa, c, "providers.anthropic.effort", "medium");
    defer gpa.free(d);

    var diag: Diag = .{};
    const cfg = try parse(arena, d, &diag);
    try std.testing.expectEqualStrings("anthropic", cfg.provider);
    try std.testing.expectEqual(@as(u32, 200), cfg.debounce_ms);
    try std.testing.expectEqualStrings("claude-haiku-5-5", cfg.active().?.model);
    try std.testing.expectEqualStrings("medium", cfg.active().?.effort);
}

test "setValue on an empty file" {
    const gpa = std.testing.allocator;
    const a = try setValue(gpa, "", "provider", "openai");
    defer gpa.free(a);
    try std.testing.expectEqualStrings("provider = \"openai\"\n", a);
    const b = try setValue(gpa, "[suggest]\nai = true\n", "provider", "openai");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("provider = \"openai\"\n[suggest]\nai = true\n", b);
}

test "fuzz config parse" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var buf: [512]u8 = undefined;
    const n = smith.valueRangeAtMost(u16, 0, buf.len);
    smith.bytes(buf[0..n]);
    var diag: Diag = .{};
    _ = parse(arena_state.allocator(), buf[0..n], &diag) catch {};
}
