const std = @import("std");
const testing = std.testing;
const llm = @import("llm.zig");
const Role = llm.Role;
const prepare = llm.prepare;
const config = @import("config.zig");
const keyLooksValid = llm.keyLooksValid;
const Request = llm.Request;
const Diag = llm.Diag;
const Collector = llm.Collector;

test "secrets are hidden for cloud providers only" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const req: Request = .{
        .system = "sys",
        .messages = &.{
            .{ .role = .user, .content = "why does DB_PASSWORD=hunter2 ./run fail" },
            .{ .role = .assistant, .content = "ok" },
        },
    };
    const cloud: config.Provider = .{ .name = "anthropic", .kind = .anthropic, .base_url = config.anthropic_url };
    const local: config.Provider = .{ .name = "lm", .kind = .openai, .base_url = "http://localhost:1234/v1" };
    const on_device: config.Provider = .{ .name = "apple", .kind = .apple };
    const program: config.Provider = .{ .name = "claude", .kind = .cli, .command = "claude -p" };
    var cfg: config.Config = .{};

    const sent = try prepare(arena, &cfg, &cloud, req);
    try std.testing.expectEqualStrings("why does DB_PASSWORD=[REDACTED] ./run fail", sent.messages[0].content);
    try std.testing.expectEqual(Role.assistant, sent.messages[1].role);
    // A program may send the text anywhere: it gets the same care as a cloud.
    try std.testing.expectEqualStrings(sent.messages[0].content, (try prepare(arena, &cfg, &program, req)).messages[0].content);

    try std.testing.expectEqualStrings(req.messages[0].content, (try prepare(arena, &cfg, &local, req)).messages[0].content);
    try std.testing.expectEqualStrings(req.messages[0].content, (try prepare(arena, &cfg, &on_device, req)).messages[0].content);

    cfg.redact = false;
    try std.testing.expectEqualStrings(req.messages[0].content, (try prepare(arena, &cfg, &cloud, req)).messages[0].content);
}

test "collector has a limit" {
    var c: Collector = .{ .gpa = std.testing.allocator, .limit = 8 };
    defer c.deinit();
    const s = c.sink();
    try s.write("12345");
    try std.testing.expectError(error.AnswerTooLong, s.write("6789"));
    try std.testing.expectEqualStrings("12345", c.list.items);
}

test "a key with a line break is not a key" {
    try std.testing.expect(keyLooksValid("sk-ant-abc123"));
    try std.testing.expect(!keyLooksValid("abc\nX-Injected: yes"));
    try std.testing.expect(!keyLooksValid("abc\r\nX: y"));
    try std.testing.expect(!keyLooksValid("two words"));
    try std.testing.expect(!keyLooksValid(""));
}

test "diag removes escape codes" {
    var d: Diag = .{};
    d.set("bad \x1b]0;x\x07\x1b[2A{s}", .{"end\nline"});
    try std.testing.expectEqualStrings("bad ]0;x[2Aend line", d.message());
}

test "diag truncates long text" {
    var d: Diag = .{};
    var long: [2000]u8 = undefined;
    @memset(&long, 'x');
    d.set("{s}", .{long[0..]});
    try std.testing.expect(d.message().len <= 700);
}
