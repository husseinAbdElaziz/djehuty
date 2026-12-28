//! The config file, a small subset of YAML:
//! nested keys, text, numbers and true/false.

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");

/// cli: a program on this machine answers. none: no model, AI is off.
pub const Kind = enum { apple, anthropic, openai, cli, none };

pub const Provider = struct {
    name: []const u8,
    kind: Kind,
    /// Model for ask, chat, explain and cmd.
    model: []const u8 = "",
    /// Model for inline suggestions. Falls back to `model` when empty.
    fast_model: []const u8 = "",
    base_url: []const u8 = "",
    /// Name of the environment variable that holds the key.
    api_key_env: []const u8 = "",
    /// True when that name comes from the config file.
    key_env_in_file: bool = false,
    /// Anthropic only: low, medium, high, xhigh, max. "none" leaves it out.
    effort: []const u8 = "low",
    /// cli only: the command to run. It gets the prompt on stdin and prints the answer.
    command: []const u8 = "",

    /// True when requests stay on this machine.
    pub fn isLocal(self: *const Provider) bool {
        if (self.kind == .apple) return true;
        return isLocalUrl(self.base_url);
    }

    /// Only the Apple model sees secrets as they are. A local server is just a port,
    /// and another user can take it while the server isn't running.
    pub fn seesSecrets(self: *const Provider) bool {
        return self.kind == .apple;
    }

    pub fn isPlainHttp(self: *const Provider) bool {
        return std.mem.startsWith(u8, self.base_url, "http://");
    }

    /// Over plain http we only send a key that the config names for this provider.
    /// Otherwise a changed base_url could send the real OpenAI key to any local port.
    pub fn maySendKey(self: *const Provider) bool {
        return !self.isPlainHttp() or self.key_env_in_file;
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

/// Linux has no Apple model, so AI stays off until the user picks one.
pub const default_provider = if (platform.is_mac) "apple" else "none";

/// No tools and no saved session, so claude can only answer.
/// Safe mode skips the user's CLAUDE.md, hooks and plugins, and starts faster.
pub const claude_command = "claude -p --tools \"\" --no-session-persistence --model haiku --safe-mode";

/// What Tab does when no row of the menu is picked.
pub const Tab = enum {
    /// Complete the current word.
    word,
    /// Take all of the grey text, or else the first row.
    suggest,
    /// The shell completes, as always.
    shell,
};

pub const Config = struct {
    provider: []const u8 = default_provider,

    suggest_enabled: bool = true,
    /// Ask the model when history has no answer.
    suggest_ai: bool = true,
    /// Wait this long after the last key before asking the model.
    debounce_ms: u32 = 350,
    /// Don't ask the model for shorter lines.
    min_chars: u32 = 4,
    /// Show the menu.
    hints: bool = true,
    /// On an empty line, show the command that usually comes after the last one.
    suggest_next: bool = true,
    /// After the user runs the help of a tool, run it once more and read its flags.
    learn: bool = true,
    tab: Tab = .word,

    /// Hide secrets in requests.
    redact: bool = true,
    /// Let inline suggestions use a cloud provider.
    /// Off by default, because it sends your command line away while you type.
    cloud_suggestions: bool = false,
    /// Give the model the AGENTS.md or CLAUDE.md of the project.
    /// Off by default, because a cloud provider gets that text too.
    project_notes: bool = false,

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
    // For Claude Code users, no API key needed.
    .{ .name = "claude", .kind = .cli, .command = claude_command },
    .{ .name = "none", .kind = .none },
};

pub const default_text = std.fmt.comptimePrint(
    \\# Djehuty config. Every line is optional.
    \\# Change a value with:  djehuty config set <key> <value>
    \\
    \\# Which provider answers: {s}anthropic, openai, claude, or a name you add below.
    \\# "none" turns AI off. Suggestions from your history and the menu still work.
    \\provider: {s}
    \\
    \\suggest:
    \\  enabled: true
    \\  # Ask the model when your history has no match.
    \\  ai: true
    \\  debounce_ms: 350
    \\  min_chars: 4
    \\  # Show the menu under the cursor (sub-commands, flags, files, branches).
    \\  hints: true
    \\  # On an empty line, show the command you usually run after the last one.
    \\  next: true
    \\  # After you run the help of a tool, like "mytool --help", run it once more
    \\  # and read its sub-commands and flags for the menu.
    \\  learn: true
    \\  # Tab, when you picked no row with the arrow keys.
    \\  # word: complete the current word. suggest: take all of the grey text, or the first row.
    \\  # shell: the completion of your shell.
    \\  tab: word
    \\
    \\privacy:
    \\  # Hide passwords, tokens and keys before a request to a cloud or a local server.
    \\  redact: true
    \\  # Let inline suggestions use a cloud provider.
    \\  # Off: only a local model sees what you type.
    \\  cloud_suggestions: false
    \\  # Give the model the AGENTS.md or CLAUDE.md of your project.
    \\  # With a cloud provider, that text goes to the cloud too.
    \\  project_notes: false
    \\
    \\# providers:
    \\#   anthropic:
    \\#     model: claude-opus-5-6
    \\#     fast_model: claude-haiku-5-5
    \\#     effort: low
    \\#   openai:
    \\#     model: gpt-5-mini
    \\#   # A local server that speaks the OpenAI API (LM Studio, Ollama, llama.cpp):
    \\#   lmstudio:
    \\#     kind: openai
    \\#     base_url: http://localhost:1234/v1
    \\#     model: qwen2.5-coder-7b-instruct
    \\#   # A program on this machine. It gets the prompt on its input and prints the answer.
    \\#   # No API key. "claude" is ready to use, this is how to change it or add another:
    \\#   claude:
    \\#     command: claude -p --tools "" --no-session-persistence --model sonnet --safe-mode
    \\#   mine:
    \\#     kind: cli
    \\#     command: my-program --some-flag
    \\
, .{ if (platform.is_mac) "apple, " else "", default_provider });

pub const Diag = struct {
    line: usize = 0,
    message: []const u8 = "",
};

pub const ParseError = error{ InvalidConfig, OutOfMemory };

fn fail(diag: *Diag, line: usize, message: []const u8) ParseError {
    diag.* = .{ .line = line, .message = message };
    return error.InvalidConfig;
}

/// One "key: value" line.
pub const Line = struct {
    indent: usize,
    key: []const u8,
    /// As written, without the comment. Empty when the line opens a section.
    value: []const u8,
};

pub const LineError = error{ BadIndent, BadLine };

/// Null for empty lines and comments.
pub fn splitLine(raw: []const u8) LineError!?Line {
    const line = std.mem.trimEnd(u8, raw, " \t\r");
    var indent: usize = 0;
    while (indent < line.len and line[indent] == ' ') indent += 1;
    const body = line[indent..];
    if (body.len == 0 or body[0] == '#') return null;
    if (body[0] == '\t') return error.BadIndent;
    // YAML's "start of document" line.
    if (indent == 0 and std.mem.eql(u8, body, "---")) return null;

    const colon = std.mem.indexOfScalar(u8, body, ':') orelse return error.BadLine;
    const key = body[0..colon];
    if (!validName(key)) return error.BadLine;
    const rest = body[colon + 1 ..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\t') return error.BadLine;
    const value = cutComment(std.mem.trimStart(u8, rest, " \t")) orelse return error.BadLine;
    return .{ .indent = indent, .key = key, .value = value };
}

/// Cut the comment after a value. Null when a quote isn't closed.
fn cutComment(v: []const u8) ?[]const u8 {
    if (v.len == 0) return v;
    if (v[0] == '#') return v[0..0];
    if (v[0] == '"' or v[0] == '\'') {
        const quote = v[0];
        var i: usize = 1;
        while (i < v.len) : (i += 1) {
            if (quote == '"' and v[i] == '\\') {
                i += 1;
            } else if (v[i] == quote) {
                // '' inside single quotes means one quote.
                if (quote == '\'' and i + 1 < v.len and v[i + 1] == '\'') {
                    i += 1;
                    continue;
                }
                const tail = std.mem.trimStart(u8, v[i + 1 ..], " \t");
                if (tail.len > 0 and tail[0] != '#') return null;
                return v[0 .. i + 1];
            }
        }
        return null;
    }
    // Without quotes, a '#' starts a comment only after a space.
    var i: usize = 1;
    while (i < v.len) : (i += 1) {
        if (v[i] == '#' and (v[i - 1] == ' ' or v[i - 1] == '\t')) {
            return std.mem.trimEnd(u8, v[0..i], " \t");
        }
    }
    return v;
}

pub const Scalar = struct {
    text: []const u8,
    /// Quoted text is never a number or true/false.
    quoted: bool = false,
};

/// Read a value from `splitLine`: "text", 'text' or plain text.
pub fn parseScalar(arena: Allocator, raw: []const u8) error{ BadValue, OutOfMemory }!Scalar {
    if (raw.len == 0) return error.BadValue;
    if (raw[0] == '"' or raw[0] == '\'') {
        const quote = raw[0];
        if (raw.len < 2 or raw[raw.len - 1] != quote) return error.BadValue;
        const inner = raw[1 .. raw.len - 1];
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            const c = inner[i];
            if (c == quote) {
                // Only '' is allowed, and only inside single quotes.
                i += 1;
                if (quote == '"' or i >= inner.len or inner[i] != quote) return error.BadValue;
                try out.append(arena, quote);
            } else if (c == '\\' and quote == '"') {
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
        return .{ .text = out.items, .quoted = true };
    }
    // No lists, inline maps or other YAML features.
    if (std.mem.indexOfScalar(u8, "[]{}&*!|>%@`", raw[0]) != null) return error.BadValue;
    // "a: b" inside a plain value isn't valid YAML.
    if (std.mem.indexOf(u8, raw, ": ") != null or raw[raw.len - 1] == ':') return error.BadValue;
    return .{ .text = raw };
}

fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 48) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// Everything is allocated in `arena`.
pub fn parse(arena: Allocator, text: []const u8, diag: *Diag) ParseError!Config {
    var cfg: Config = .{};
    var providers: std.ArrayList(Provider) = .empty;
    try providers.appendSlice(arena, &builtin);

    const eql = std.mem.eql;
    const Section = union(enum) { top, suggest, privacy, providers, provider: usize };
    const Level = struct { indent: usize, section: Section };
    // The deepest path is providers > name > key.
    var stack: [3]Level = undefined;
    stack[0] = .{ .indent = 0, .section = .top };
    var depth: usize = 1;
    // Set by a "name:" line. The next line shows how far its keys are indented.
    var opened: ?Section = null;

    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        line_no += 1;
        const line = (splitLine(raw_line) catch |err| return fail(diag, line_no, switch (err) {
            error.BadIndent => "indent with spaces, not tabs",
            error.BadLine => "expected: key: value",
        })) orelse continue;

        if (opened) |s| {
            if (line.indent > stack[depth - 1].indent) {
                stack[depth] = .{ .indent = line.indent, .section = s };
                depth += 1;
            }
            opened = null;
        }
        while (depth > 1 and line.indent < stack[depth - 1].indent) depth -= 1;
        if (line.indent != stack[depth - 1].indent) return fail(diag, line_no, "bad indentation");
        const section = stack[depth - 1].section;
        const key = line.key;

        if (line.value.len == 0) {
            switch (section) {
                .top => {
                    if (eql(u8, key, "suggest")) {
                        opened = .suggest;
                    } else if (eql(u8, key, "privacy")) {
                        opened = .privacy;
                    } else if (eql(u8, key, "providers")) {
                        opened = .providers;
                    } else if (eql(u8, key, "provider")) {
                        return fail(diag, line_no, "expected a value after ':'");
                    } else return fail(diag, line_no, "unknown section");
                },
                .providers => {
                    var idx: ?usize = null;
                    for (providers.items, 0..) |p, i| {
                        if (eql(u8, p.name, key)) idx = i;
                    }
                    if (idx == null) {
                        try providers.append(arena, .{
                            .name = try arena.dupe(u8, key),
                            .kind = .openai,
                        });
                        idx = providers.items.len - 1;
                    }
                    opened = .{ .provider = idx.? };
                },
                else => return fail(diag, line_no, "expected a value after ':'"),
            }
            continue;
        }

        const value = parseScalar(arena, line.value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadValue => return fail(diag, line_no, "bad value (put text with special characters in \"quotes\")"),
        };

        switch (section) {
            .top => {
                if (eql(u8, key, "provider")) {
                    cfg.provider = try wantString(diag, line_no, value);
                } else return fail(diag, line_no, "unknown key");
            },
            .suggest => {
                if (eql(u8, key, "enabled")) {
                    cfg.suggest_enabled = try wantBool(diag, line_no, value);
                } else if (eql(u8, key, "ai")) {
                    cfg.suggest_ai = try wantBool(diag, line_no, value);
                } else if (eql(u8, key, "hints")) {
                    cfg.hints = try wantBool(diag, line_no, value);
                } else if (eql(u8, key, "next")) {
                    cfg.suggest_next = try wantBool(diag, line_no, value);
                } else if (eql(u8, key, "learn")) {
                    cfg.learn = try wantBool(diag, line_no, value);
                } else if (eql(u8, key, "tab")) {
                    cfg.tab = std.meta.stringToEnum(Tab, try wantString(diag, line_no, value)) orelse
                        return fail(diag, line_no, "tab must be word, suggest or shell");
                } else if (eql(u8, key, "debounce_ms")) {
                    cfg.debounce_ms = try wantInt(diag, line_no, value, 0, 10_000);
                } else if (eql(u8, key, "min_chars")) {
                    cfg.min_chars = try wantInt(diag, line_no, value, 1, 1000);
                } else return fail(diag, line_no, "unknown key");
            },
            .privacy => {
                if (eql(u8, key, "redact")) {
                    cfg.redact = try wantBool(diag, line_no, value);
                } else if (eql(u8, key, "cloud_suggestions")) {
                    cfg.cloud_suggestions = try wantBool(diag, line_no, value);
                } else if (eql(u8, key, "project_notes")) {
                    cfg.project_notes = try wantBool(diag, line_no, value);
                } else return fail(diag, line_no, "unknown key");
            },
            .providers => return fail(diag, line_no, "expected a provider name, with its keys on the next lines"),
            .provider => |i| {
                const p = &providers.items[i];
                if (eql(u8, key, "kind")) {
                    const s = try wantString(diag, line_no, value);
                    p.kind = std.meta.stringToEnum(Kind, s) orelse
                        return fail(diag, line_no, "kind must be apple, anthropic, openai or cli");
                } else if (eql(u8, key, "model")) {
                    p.model = try wantString(diag, line_no, value);
                } else if (eql(u8, key, "fast_model")) {
                    p.fast_model = try wantString(diag, line_no, value);
                } else if (eql(u8, key, "base_url")) {
                    const s = try wantString(diag, line_no, value);
                    if (!std.mem.startsWith(u8, s, "https://") and !std.mem.startsWith(u8, s, "http://"))
                        return fail(diag, line_no, "base_url must start with http:// or https://");
                    p.base_url = std.mem.trimEnd(u8, s, "/");
                } else if (eql(u8, key, "api_key_env")) {
                    p.api_key_env = try wantString(diag, line_no, value);
                    p.key_env_in_file = true;
                } else if (eql(u8, key, "command")) {
                    p.command = try wantString(diag, line_no, value);
                } else if (eql(u8, key, "effort")) {
                    const s = try wantString(diag, line_no, value);
                    const ok = for ([_][]const u8{ "low", "medium", "high", "xhigh", "max", "none" }) |e| {
                        if (eql(u8, e, s)) break true;
                    } else false;
                    if (!ok) return fail(diag, line_no, "effort must be low, medium, high, xhigh, max or none");
                    p.effort = s;
                } else return fail(diag, line_no, "unknown key");
            },
        }
    }

    cfg.providers = providers.items;

    const act = cfg.active() orelse return fail(diag, 0, "provider isn't defined (add it under providers:)");
    switch (act.kind) {
        .apple, .none => {},
        .cli => if (act.command.len == 0) return fail(diag, 0, "the active provider has no command"),
        .anthropic, .openai => {
            if (act.model.len == 0) return fail(diag, 0, "the active provider has no model");
            if (act.base_url.len == 0) return fail(diag, 0, "the active provider has no base_url");
            // Anyone on the way can read a key sent over plain http.
            if (std.mem.startsWith(u8, act.base_url, "http://") and !act.isLocal())
                return fail(diag, 0, "base_url must use https:// unless it points to this machine");
        },
    }
    return cfg;
}

fn wantString(diag: *Diag, line: usize, v: Scalar) ParseError![]const u8 {
    // These values go into URLs and HTTP headers.
    for (v.text) |c| {
        if (c < 0x20 or c == 0x7f) return fail(diag, line, "text must not contain line breaks or control characters");
    }
    return v.text;
}

fn wantBool(diag: *Diag, line: usize, v: Scalar) ParseError!bool {
    if (!v.quoted and std.mem.eql(u8, v.text, "true")) return true;
    if (!v.quoted and std.mem.eql(u8, v.text, "false")) return false;
    return fail(diag, line, "expected true or false");
}

fn wantInt(diag: *Diag, line: usize, v: Scalar, min: i64, max: i64) ParseError!u32 {
    if (v.quoted) return fail(diag, line, "expected a number");
    const n = std.fmt.parseInt(i64, v.text, 10) catch return fail(diag, line, "expected a number");
    return if (n >= min and n <= max) @intCast(n) else fail(diag, line, "number is out of range");
}

const edit = @import("config/edit.zig");
pub const getValue = edit.getValue;
pub const setValue = edit.setValue;
