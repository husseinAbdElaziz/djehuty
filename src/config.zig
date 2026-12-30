//! The config file, a small subset of YAML:
//! nested keys, text, numbers and true/false.

const std = @import("std");
const testing = std.testing;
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
    /// Let a cloud provider read the git changes, for commit messages and branch names.
    /// Off by default, because it sends the user's code away. Needs `cloud_suggestions` too.
    cloud_changes: bool = false,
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

    /// True when this model may read the git changes.
    pub fn seesChanges(self: *const Config, p: *const Provider) bool {
        return p.isLocal() or (self.cloud_suggestions and self.cloud_changes);
    }
};

pub const anthropic_url = "https://api.anthropic.com";
pub const openai_url = "https://api.openai.com/v1";

/// The providers you can use without adding them to the file.
pub const builtin = [_]Provider{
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
    \\  # Let a cloud provider read your git changes, to write commit messages and branch names.
    \\  # It sends your code to the cloud. Needs cloud_suggestions too.
    \\  cloud_changes: false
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

const parser = @import("config/parse.zig");
pub const Diag = parser.Diag;
pub const ParseError = parser.ParseError;
pub const parse = parser.parse;

const edit = @import("config/edit.zig");
pub const getValue = edit.getValue;
pub const setValue = edit.setValue;

test "defaults parse" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(), default_text, &diag);
    try testing.expectEqualStrings(default_provider, cfg.provider);
    try testing.expect(cfg.redact);
    try testing.expect(!cfg.cloud_suggestions);
    try testing.expect(!cfg.cloud_changes);
    try testing.expect(!cfg.project_notes);
    try testing.expectEqual(@as(u32, 350), cfg.debounce_ms);
    // Apple model on a Mac, no model on Linux.
    try testing.expectEqual(platform.is_mac, cfg.active().?.isLocal());
    try testing.expectEqualStrings("claude-haiku-5-5", cfg.find("anthropic").?.suggestModel());
}

test "custom provider" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(),
        \\provider: lmstudio # local
        \\providers:
        \\  lmstudio:
        \\    base_url: http://localhost:1234/v1/
        \\    model: "qwen # not a comment"
    , &diag);
    const p = cfg.active().?;
    try testing.expectEqual(Kind.openai, p.kind);
    try testing.expectEqualStrings("http://localhost:1234/v1", p.base_url);
    try testing.expectEqualStrings("qwen # not a comment", p.model);
    try testing.expect(p.isLocal());
    // localhost is just a port, and anyone on this machine can listen there.
    try testing.expect(!p.seesSecrets());
    try testing.expect(!p.maySendKey());
}

test "a key goes over plain http only when the config asks for it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    // Only the address changes, the built-in entry keeps OPENAI_API_KEY.
    var cfg = try parse(arena_state.allocator(),
        \\provider: openai
        \\providers:
        \\  openai:
        \\    base_url: http://localhost:1234/v1
    , &diag);
    try testing.expectEqualStrings("OPENAI_API_KEY", cfg.active().?.api_key_env);
    try testing.expect(!cfg.active().?.maySendKey());

    cfg = try parse(arena_state.allocator(),
        \\provider: openai
        \\providers:
        \\  openai:
        \\    base_url: http://localhost:1234/v1
        \\    api_key_env: LOCAL_KEY
    , &diag);
    try testing.expect(cfg.active().?.maySendKey());

    cfg = try parse(arena_state.allocator(), "provider: openai\n", &diag);
    try testing.expect(cfg.active().?.maySendKey());
}

test "a cloud reads the git changes only with both settings on" {
    const apple: Provider = .{ .name = "apple", .kind = .apple };
    const local: Provider = .{ .name = "lmstudio", .kind = .openai, .base_url = "http://localhost:1234/v1" };
    const cloud: Provider = .{ .name = "anthropic", .kind = .anthropic, .base_url = anthropic_url };
    const program: Provider = .{ .name = "claude", .kind = .cli, .command = claude_command };
    for ([_]bool{ false, true }) |typing| for ([_]bool{ false, true }) |changes| {
        const cfg: Config = .{ .cloud_suggestions = typing, .cloud_changes = changes };
        try testing.expect(cfg.seesChanges(&apple));
        try testing.expect(cfg.seesChanges(&local));
        try testing.expectEqual(typing and changes, cfg.seesChanges(&cloud));
        try testing.expectEqual(typing and changes, cfg.seesChanges(&program));
    };
}

test "isLocalUrl" {
    try testing.expect(isLocalUrl("http://localhost:1234/v1"));
    try testing.expect(isLocalUrl("http://127.0.0.1"));
    try testing.expect(isLocalUrl("http://[::1]:8080/v1"));
    try testing.expect(!isLocalUrl("https://api.openai.com/v1"));
    try testing.expect(!isLocalUrl("http://localhost.evil.com/v1"));
    try testing.expect(!isLocalUrl("http://localhost@evil.com/v1"));
}

test "a program can be the provider" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diag = .{};
    const cfg = try parse(arena,
        \\provider: mine
        \\providers:
        \\  mine:
        \\    kind: cli
        \\    command: my-program --flag ""
    , &diag);
    const p = cfg.active().?;
    try testing.expectEqual(Kind.cli, p.kind);
    try testing.expectEqualStrings("my-program --flag \"\"", p.command);
    // We can't know where a program sends the text, so it counts as cloud.
    try testing.expect(!p.isLocal());
    // The built-in one for Claude Code.
    try testing.expectEqualStrings(claude_command, cfg.find("claude").?.command);

    // Without a command there is nothing to run.
    try testing.expectError(error.InvalidConfig, parse(arena,
        \\provider: mine
        \\providers:
        \\  mine:
        \\    kind: cli
    , &diag));
    try testing.expectEqualStrings("the active provider has no command", diag.message);
}

test "provider none turns AI off" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(), "provider: none\n", &diag);
    try testing.expectEqual(Kind.none, cfg.active().?.kind);
}
