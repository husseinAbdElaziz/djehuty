const std = @import("std");
const testing = std.testing;
const anthropic = @import("anthropic.zig");
const onEvent = anthropic.onEvent;
const buildBody = anthropic.buildBody;
const State = anthropic.State;
const supportsFallback = anthropic.supportsFallback;
const llm = @import("../llm.zig");
const config = @import("../config.zig");

test "request body" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p: config.Provider = .{ .name = "anthropic", .kind = .anthropic, .model = "claude-opus-5-6", .effort = "low" };
    const body = try buildBody(arena, &p, p.model, .{
        .system = "be brief",
        .messages = &.{.{ .role = .user, .content = "say \"hi\"" }},
    }, true);
    try std.testing.expectEqualStrings(
        "{\"model\":\"claude-opus-5-6\",\"max_tokens\":16000,\"stream\":true,\"system\":\"be brief\"," ++
            "\"messages\":[{\"role\":\"user\",\"content\":\"say \\\"hi\\\"\"}]," ++
            "\"output_config\":{\"effort\":\"low\"},\"fallbacks\":\"default\"}",
        body,
    );
    try std.testing.expect(std.mem.indexOf(u8, body, "temperature") == null);
}

test "fallback only for models that have it" {
    try std.testing.expect(supportsFallback("claude-opus-5-6"));
    try std.testing.expect(supportsFallback("claude-fable-5-2"));
    try std.testing.expect(!supportsFallback("claude-haiku-5-5"));
    try std.testing.expect(!supportsFallback("claude-sonnet-5"));
}

test "stream events" {
    var ts: llm.Collector = .{ .gpa = std.testing.allocator, .limit = 1024 };
    defer ts.deinit();
    var diag: llm.Diag = .{};
    var state: State = .{ .stream = .{
        .gpa = std.testing.allocator,
        .sink = ts.sink(),
        .diag = &diag,
        .name = "anthropic",
    } };
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"message_start\",\"message\":{\"id\":\"m\"}}" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hm\"}}" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"ls \"}}" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"-la\"}}" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "not json" }));
    // Text alone does not make an answer whole. The stop reason does.
    try std.testing.expect(!state.stream.complete);
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}" }));
    try std.testing.expect(state.stream.complete);
    try std.testing.expect(try onEvent(&state, .{ .name = "", .data = "{\"type\":\"message_stop\"}" }));
    try std.testing.expectEqualStrings("ls -la", ts.list.items);
    try std.testing.expect(!state.refused);

    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\"}}" }));
    try std.testing.expect(state.refused);

    try std.testing.expect(!state.stream.cut);
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}" }));
    try std.testing.expect(state.stream.cut);

    try std.testing.expectError(error.ProviderFailed, onEvent(&state, .{ .name = "error", .data = "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}" }));
    try std.testing.expectEqualStrings("anthropic: overloaded_error: Overloaded", diag.message());
}
