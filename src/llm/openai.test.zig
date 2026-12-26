const std = @import("std");
const testing = std.testing;
const openai = @import("openai.zig");
const onEvent = openai.onEvent;
const buildBody = openai.buildBody;
const State = @import("http.zig").Stream;
const llm = @import("../llm.zig");
const config = @import("../config.zig");

test "body for a local server" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const p: config.Provider = .{ .name = "lmstudio", .kind = .openai, .model = "qwen", .base_url = "http://localhost:1234/v1" };
    const body = try buildBody(arena_state.allocator(), &p, p.model, .{
        .system = "sys",
        .messages = &.{.{ .role = .user, .content = "hi" }},
        .max_tokens = 64,
    });
    try std.testing.expectEqualStrings(
        "{\"model\":\"qwen\",\"stream\":true,\"max_tokens\":64,\"temperature\":0.2," ++
            "\"messages\":[{\"role\":\"system\",\"content\":\"sys\"},{\"role\":\"user\",\"content\":\"hi\"}]}",
        body,
    );
}

test "body for the hosted API" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const p: config.Provider = .{ .name = "openai", .kind = .openai, .model = "gpt-5-mini", .base_url = config.openai_url };
    const body = try buildBody(arena_state.allocator(), &p, p.model, .{
        .messages = &.{.{ .role = .user, .content = "hi" }},
    });
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_completion_tokens\":16000") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "temperature") == null);
}

test "stream chunks" {
    var ts: llm.Collector = .{ .gpa = std.testing.allocator, .limit = 1024 };
    defer ts.deinit();
    var diag: llm.Diag = .{};
    var state: State = .{
        .gpa = std.testing.allocator,
        .sink = ts.sink(),
        .diag = &diag,
        .name = "openai",
    };
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":null}}]}" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"choices\":[{\"delta\":{\"content\":\"ls\"},\"finish_reason\":null}]}" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"choices\":[{\"delta\":{\"content\":\" -la\"}}]}" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"choices\":[],\"usage\":{\"total_tokens\":9}}" }));
    try std.testing.expect(try onEvent(&state, .{ .name = "", .data = "[DONE]" }));
    try std.testing.expectEqualStrings("ls -la", ts.list.items);

    try std.testing.expectError(error.ProviderFailed, onEvent(&state, .{ .name = "", .data = "{\"error\":{\"message\":\"model not loaded\"}}" }));
    try std.testing.expectEqualStrings("openai: model not loaded", diag.message());
}

test "a cut answer is not a whole one" {
    var ts: llm.Collector = .{ .gpa = testing.allocator, .limit = 1024 };
    defer ts.deinit();
    var diag: llm.Diag = .{};
    var state: State = .{ .gpa = testing.allocator, .sink = ts.sink(), .diag = &diag, .name = "local" };

    // The connection was lost: no reason and no [DONE].
    _ = try onEvent(&state, .{ .name = "", .data = "{\"choices\":[{\"delta\":{\"content\":\"rm -rf ./build\"},\"finish_reason\":null}]}" });
    try testing.expectError(error.ProviderFailed, state.checkEnd(false));

    // The token limit: fine for a chat, not for a command.
    _ = try onEvent(&state, .{ .name = "", .data = "{\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}" });
    try state.checkEnd(false);
    try testing.expectError(error.ProviderFailed, state.checkEnd(true));

    state.cut = false;
    try state.checkEnd(true);
}
