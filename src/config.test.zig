const std = @import("std");
const testing = std.testing;
const config = @import("config.zig");
const platform = @import("platform.zig");
const getValue = config.getValue;
const Kind = config.Kind;
const parse = config.parse;
const default_text = config.default_text;
const setValue = config.setValue;
const isLocalUrl = config.isLocalUrl;
const Diag = config.Diag;

test "defaults parse" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(), default_text, &diag);
    try std.testing.expectEqualStrings(config.default_provider, cfg.provider);
    try std.testing.expect(cfg.redact);
    try std.testing.expect(!cfg.cloud_suggestions);
    try std.testing.expect(!cfg.project_notes);
    try std.testing.expectEqual(@as(u32, 350), cfg.debounce_ms);
    // Apple model on a Mac, no model on Linux.
    try std.testing.expectEqual(platform.is_mac, cfg.active().?.isLocal());
    try std.testing.expectEqualStrings("claude-haiku-5-5", cfg.find("anthropic").?.suggestModel());
}

test "empty file gives defaults" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(), "", &diag);
    try std.testing.expectEqualStrings(config.default_provider, cfg.provider);
    try std.testing.expectEqual(@as(usize, 5), cfg.providers.len);
    try std.testing.expect(cfg.suggest_next);
    try std.testing.expect(cfg.learn);
    try std.testing.expectEqual(.word, cfg.tab);
}

test "the guess for an empty line can be turned off" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(), "suggest:\n  next: false\n", &diag);
    try std.testing.expect(!cfg.suggest_next);
}

test "custom provider" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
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
    try std.testing.expectEqual(Kind.openai, p.kind);
    try std.testing.expectEqualStrings("http://localhost:1234/v1", p.base_url);
    try std.testing.expectEqualStrings("qwen # not a comment", p.model);
    try std.testing.expect(p.isLocal());
    // localhost is just a port, and anyone on this machine can listen there.
    try std.testing.expect(!p.seesSecrets());
    try std.testing.expect(!p.maySendKey());
}

test "a key goes over plain http only when the config asks for it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    // Only the address changes, the built-in entry keeps OPENAI_API_KEY.
    var cfg = try parse(arena_state.allocator(),
        \\provider: openai
        \\providers:
        \\  openai:
        \\    base_url: http://localhost:1234/v1
    , &diag);
    try std.testing.expectEqualStrings("OPENAI_API_KEY", cfg.active().?.api_key_env);
    try std.testing.expect(!cfg.active().?.maySendKey());

    cfg = try parse(arena_state.allocator(),
        \\provider: openai
        \\providers:
        \\  openai:
        \\    base_url: http://localhost:1234/v1
        \\    api_key_env: LOCAL_KEY
    , &diag);
    try std.testing.expect(cfg.active().?.maySendKey());

    cfg = try parse(arena_state.allocator(), "provider: openai\n", &diag);
    try std.testing.expect(cfg.active().?.maySendKey());
}

test "errors carry a line number" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    try std.testing.expectError(error.InvalidConfig, parse(arena_state.allocator(), "provider: apple\nsuggest:\n  enabeld: true\n", &diag));
    try std.testing.expectEqual(@as(usize, 3), diag.line);
    try std.testing.expectError(error.InvalidConfig, parse(arena_state.allocator(), "provider: nope\n", &diag));
    try std.testing.expectError(error.InvalidConfig, parse(arena_state.allocator(), "suggest:\n  debounce_ms: fast\n", &diag));
}

test "plain http to a remote host is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    try std.testing.expectError(error.InvalidConfig, parse(arena_state.allocator(),
        \\provider: x
        \\providers:
        \\  x:
        \\    base_url: http://example.com/v1
        \\    model: m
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
    try std.testing.expect(std.mem.indexOf(u8, a, "provider: anthropic\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, a, "provider: apple") == null);
    try std.testing.expect(std.mem.indexOf(u8, a, "# Which provider answers") != null);

    // Replace inside a section, without adding quotes.
    const b = try setValue(gpa, a, "suggest.debounce_ms", "200");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("200", (try getValue(arena, b, "suggest.debounce_ms")).?);

    // A comment after the value stays too.
    const noted = try setValue(gpa, "provider: apple  # my laptop\nsuggest:\n  ai: \"yes # no\" # why\n", "provider", "openai");
    defer gpa.free(noted);
    try std.testing.expectEqualStrings("provider: openai  # my laptop\nsuggest:\n  ai: \"yes # no\" # why\n", noted);
    const noted2 = try setValue(gpa, noted, "suggest.ai", "false");
    defer gpa.free(noted2);
    try std.testing.expectEqualStrings("provider: openai  # my laptop\nsuggest:\n  ai: false # why\n", noted2);

    // A comment that touches the old value must not end up inside the new one.
    const glued = try setValue(gpa, "provider: # todo\nsuggest:\n  ai: \"yes\"#x\n", "provider", "openai");
    defer gpa.free(glued);
    const glued2 = try setValue(gpa, glued, "suggest.ai", "false");
    defer gpa.free(glued2);
    try std.testing.expectEqualStrings("provider: openai # todo\nsuggest:\n  ai: false #x\n", glued2);
    try std.testing.expectEqualStrings("openai", (try getValue(arena, glued2, "provider")).?);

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
    try std.testing.expectEqualStrings("provider: openai\n", a);
    const b = try setValue(gpa, "suggest:\n  ai: true\n", "provider", "openai");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("provider: openai\nsuggest:\n  ai: true\n", b);
    // A new provider goes under the existing "providers", with the same indent.
    const c = try setValue(gpa, "providers:\n    a:\n        model: m\n# end\n", "providers.b.model", "it's \"x\"");
    defer gpa.free(c);
    try std.testing.expectEqualStrings("providers:\n    a:\n        model: m\n    b:\n      model: \"it's \\\"x\\\"\"\n# end\n", c);
}

test "values: quotes, comments and types" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diag = .{};
    const cfg = try parse(arena,
        \\---
        \\provider: 'x' # mine
        \\suggest: # all of it
        \\    min_chars: 7
        \\providers:
        \\  x:
        \\    base_url: "http://localhost:1/v1"
        \\    model: 'it''s#1'
    , &diag);
    try std.testing.expectEqual(@as(u32, 7), cfg.min_chars);
    try std.testing.expectEqualStrings("it's#1", cfg.active().?.model);

    for ([_][]const u8{
        "suggest:\n\tai: true\n", // tab
        "suggest:\n  ai: \"true\"\n", // text, not true/false
        "suggest:\n  ai: yes\n",
        "suggest:\n  ai: true\n min_chars: 2\n", // indent matches nothing
        "provider: [apple]\n",
        "provider: \"apple\n",
        "provider:apple\n",
        "providers:\n  x: y\n",
    }) |bad| {
        try std.testing.expectError(error.InvalidConfig, parse(arena, bad, &diag));
    }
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

test "a program can be the provider" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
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
    try std.testing.expectEqual(Kind.cli, p.kind);
    try std.testing.expectEqualStrings("my-program --flag \"\"", p.command);
    // We can't know where a program sends the text, so it counts as cloud.
    try std.testing.expect(!p.isLocal());
    // The built-in one for Claude Code.
    try std.testing.expectEqualStrings(config.claude_command, cfg.find("claude").?.command);

    // Without a command there is nothing to run.
    try std.testing.expectError(error.InvalidConfig, parse(arena,
        \\provider: mine
        \\providers:
        \\  mine:
        \\    kind: cli
    , &diag));
    try std.testing.expectEqualStrings("the active provider has no command", diag.message);
}

test "provider none turns AI off" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(), "provider: none\n", &diag);
    try std.testing.expectEqual(Kind.none, cfg.active().?.kind);
}

test "what Tab does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    try std.testing.expectEqual(.word, (try parse(arena_state.allocator(), "", &diag)).tab);
    const cfg = try parse(arena_state.allocator(), "suggest:\n  tab: suggest\n", &diag);
    try std.testing.expectEqual(.suggest, cfg.tab);
    try std.testing.expectError(error.InvalidConfig, parse(arena_state.allocator(), "suggest:\n  tab: maybe\n", &diag));
    try std.testing.expectEqualStrings("tab must be word, suggest or shell", diag.message);
}
