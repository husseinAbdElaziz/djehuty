//! Anthropic Messages API over plain HTTP with streaming.

const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const llm = @import("llm.zig");
const sse = @import("sse.zig");

const api_version = "2026-10-21";
const fallback_beta = "server-side-fallback-2026-07-01";

/// These models think before they answer, and thinking uses output tokens.
/// A small limit would cut the answer off.
const max_tokens_main = 16000;
const max_tokens_fast = 8000;

/// Models where the server can hand a declined request to another model.
fn supportsFallback(model: []const u8) bool {
    const families = [_][]const u8{ "claude-fable-5", "claude-opus-5", "claude-sonnet-5-5", "claude-sonnet-5-6" };
    for (families) |f| {
        if (std.mem.startsWith(u8, model, f)) return true;
    }
    return false;
}

pub fn buildBody(
    arena: Allocator,
    p: *const config.Provider,
    model: []const u8,
    req: llm.Request,
    with_fallback: bool,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    write(&js, p, model, req, with_fallback) catch return error.OutOfMemory;
    return out.written();
}

fn write(js: *std.json.Stringify, p: *const config.Provider, model: []const u8, req: llm.Request, with_fallback: bool) !void {
    try js.beginObject();
    try js.objectField("model");
    try js.write(model);
    try js.objectField("max_tokens");
    try js.write(@as(u32, if (req.fast) max_tokens_fast else max_tokens_main));
    try js.objectField("stream");
    try js.write(true);
    if (req.system.len > 0) {
        try js.objectField("system");
        try js.write(req.system);
    }
    try js.objectField("messages");
    try js.beginArray();
    for (req.messages) |m| {
        try js.beginObject();
        try js.objectField("role");
        try js.write(@tagName(m.role));
        try js.objectField("content");
        try js.write(m.content);
        try js.endObject();
    }
    try js.endArray();
    // No temperature: the API refuses it on this version.
    if (!std.mem.eql(u8, p.effort, "none")) {
        try js.objectField("output_config");
        try js.beginObject();
        try js.objectField("effort");
        try js.write(p.effort);
        try js.endObject();
    }
    if (with_fallback) {
        try js.objectField("fallbacks");
        try js.write("default");
    }
    try js.endObject();
}

const Event = struct {
    type: []const u8 = "",
    delta: ?struct {
        type: []const u8 = "",
        text: []const u8 = "",
        stop_reason: ?[]const u8 = null,
    } = null,
    @"error": ?struct {
        type: []const u8 = "",
        message: []const u8 = "",
    } = null,
};

const State = struct {
    gpa: Allocator,
    sink: llm.Sink,
    diag: *llm.Diag,
    name: []const u8,
    refused: bool = false,
};

/// Handle one stream event. Returns true when the stream is done.
fn onEvent(state: *State, event: sse.Event) anyerror!bool {
    var arena_state = std.heap.ArenaAllocator.init(state.gpa);
    defer arena_state.deinit();
    const ev = std.json.parseFromSliceLeaky(Event, arena_state.allocator(), event.data, .{
        .ignore_unknown_fields = true,
    }) catch return false; // An event we do not know. Skip it.

    if (std.mem.eql(u8, ev.type, "content_block_delta")) {
        if (ev.delta) |d| {
            if (std.mem.eql(u8, d.type, "text_delta") and d.text.len > 0) try state.sink.write(d.text);
        }
    } else if (std.mem.eql(u8, ev.type, "message_delta")) {
        if (ev.delta) |d| {
            if (d.stop_reason) |reason| {
                if (std.mem.eql(u8, reason, "refusal")) state.refused = true;
            }
        }
    } else if (std.mem.eql(u8, ev.type, "error")) {
        const e = ev.@"error" orelse return error.ProviderFailed;
        state.diag.set("{s}: {s}: {s}", .{ state.name, e.type, e.message });
        return error.ProviderFailed;
    } else if (std.mem.eql(u8, ev.type, "message_stop")) {
        return true;
    }
    return false;
}

pub fn generate(
    engine: *llm.Engine,
    arena: Allocator,
    p: *const config.Provider,
    req: llm.Request,
    sink: llm.Sink,
    diag: *llm.Diag,
) anyerror!void {
    const key = try llm.resolveKey(arena, engine.env, p) orelse {
        diag.set("{s}: no API key. Run: djehuty key set {s}   (or set {s})", .{
            p.name,
            p.name,
            if (p.api_key_env.len > 0) p.api_key_env else "ANTHROPIC_API_KEY",
        });
        return error.ProviderFailed;
    };

    const model = if (req.fast) p.suggestModel() else p.model;
    // Only Anthropic's own endpoint knows this beta. A proxy may not.
    const with_fallback = supportsFallback(model) and std.mem.eql(u8, p.base_url, config.anthropic_url);
    const body = try buildBody(arena, p, model, req, with_fallback);
    const url = try std.fmt.allocPrint(arena, "{s}/v1/messages", .{p.base_url});

    var headers: std.ArrayList(llm.Header) = .empty;
    try headers.append(arena, .{ .name = "x-api-key", .value = key });
    try headers.append(arena, .{ .name = "anthropic-version", .value = api_version });
    if (with_fallback) try headers.append(arena, .{ .name = "anthropic-beta", .value = fallback_beta });

    var state: State = .{ .gpa = engine.gpa, .sink = sink, .diag = diag, .name = p.name };
    try llm.postSse(engine, arena, p.name, url, headers.items, body, diag, &state, onEvent);
    if (state.refused) {
        diag.set("{s}: the model declined this request", .{p.name});
        return error.ProviderFailed;
    }
}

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

const TestSink = struct {
    list: std.ArrayList(u8) = .empty,
    fn write(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        try self.list.appendSlice(std.testing.allocator, text);
    }
};

test "stream events" {
    var ts: TestSink = .{};
    defer ts.list.deinit(std.testing.allocator);
    var diag: llm.Diag = .{};
    var state: State = .{
        .gpa = std.testing.allocator,
        .sink = .{ .ctx = &ts, .func = TestSink.write },
        .diag = &diag,
        .name = "anthropic",
    };
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"message_start\",\"message\":{\"id\":\"m\"}}" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hm\"}}" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"ls \"}}" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"-la\"}}" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "not json" }));
    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}" }));
    try std.testing.expect(try onEvent(&state, .{ .name = "", .data = "{\"type\":\"message_stop\"}" }));
    try std.testing.expectEqualStrings("ls -la", ts.list.items);
    try std.testing.expect(!state.refused);

    try std.testing.expect(!try onEvent(&state, .{ .name = "", .data = "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\"}}" }));
    try std.testing.expect(state.refused);

    try std.testing.expectError(error.ProviderFailed, onEvent(&state, .{ .name = "error", .data = "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}" }));
    try std.testing.expectEqualStrings("anthropic: overloaded_error: Overloaded", diag.message());
}
