const std = @import("std");
const testing = std.testing;
const config = @import("config.zig");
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
