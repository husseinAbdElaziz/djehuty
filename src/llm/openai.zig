//! OpenAI chat completions API.
//! Also used for LM Studio, Ollama, llama.cpp and other servers with the same API.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const config = @import("../config.zig");
const llm = @import("../llm.zig");
const sse = @import("../sse.zig");
const http = @import("http.zig");
const State = @import("http.zig").Stream;

/// OpenAI's own models think first, so they need room. See anthropic.zig.
const max_tokens_hosted = 16000;

fn isOpenAiHost(base_url: []const u8) bool {
    return std.mem.startsWith(u8, base_url, "https://api.openai.com");
}

pub fn buildBody(
    arena: Allocator,
    p: *const config.Provider,
    model: []const u8,
    req: llm.Request,
) Allocator.Error![]u8 {
    return http.jsonBody(arena, write, .{ p, model, req });
}

fn write(js: *std.json.Stringify, p: *const config.Provider, model: []const u8, req: llm.Request) !void {
    try js.beginObject();
    try js.objectField("model");
    try js.write(model);
    try js.objectField("stream");
    try js.write(true);
    if (isOpenAiHost(p.base_url)) {
        // The hosted API wants this name and refuses a custom temperature on new models.
        try js.objectField("max_completion_tokens");
        try js.write(@as(u32, max_tokens_hosted));
    } else {
        try js.objectField("max_tokens");
        try js.write(req.max_tokens);
        try js.objectField("temperature");
        try js.write(@as(f64, 0.2));
    }
    try js.objectField("messages");
    try js.beginArray();
    if (req.system.len > 0) try http.writeMessage(js, "system", req.system);
    for (req.messages) |m| try http.writeMessage(js, @tagName(m.role), m.content);
    try js.endArray();
    try js.endObject();
}

const Chunk = struct {
    choices: []const struct {
        delta: ?struct {
            content: ?[]const u8 = null,
        } = null,
        finish_reason: ?[]const u8 = null,
    } = &.{},
    @"error": ?struct {
        message: []const u8 = "",
    } = null,
};

/// Returns true when the stream is done.
pub fn onEvent(stream: *http.Stream, event: sse.Event) anyerror!bool {
    if (std.mem.eql(u8, std.mem.trim(u8, event.data, " "), "[DONE]")) {
        stream.complete = true;
        return true;
    }
    const parsed = try http.parseEvent(Chunk, stream.gpa, event.data) orelse return false;
    defer parsed.deinit();

    if (parsed.value.@"error") |e| {
        stream.diag.set("{s}: {s}", .{ stream.name, e.message });
        return error.ProviderFailed;
    }
    for (parsed.value.choices) |choice| {
        if (choice.finish_reason) |reason| {
            stream.complete = true;
            if (std.mem.eql(u8, reason, "length")) stream.cut = true;
        }
        const delta = choice.delta orelse continue;
        const text = delta.content orelse continue;
        if (text.len > 0) try stream.sink.write(text);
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
    const key = llm.resolveKey(arena, engine.env, p) catch |err| switch (err) {
        // A local server works without a key.
        error.KeychainFailed => if (p.isLocal()) null else return err,
        error.OutOfMemory => return err,
    };
    if (key == null and !p.isLocal()) {
        diag.set("{s}: no API key. {s}", .{ p.name, try llm.keyHint(arena, .of(engine.env), p.name, p.api_key_env) });
        return error.ProviderFailed;
    }

    const model = req.modelOf(p);
    const body = try buildBody(arena, p, model, req);
    const url = try std.fmt.allocPrint(arena, "{s}/chat/completions", .{p.base_url});

    var headers: std.ArrayList(http.Header) = .empty;
    if (key) |k| {
        try headers.append(arena, .{
            .name = "authorization",
            .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{k}),
        });
    }

    var stream: http.Stream = .{ .gpa = engine.gpa, .sink = sink, .diag = diag, .name = p.name };
    try http.postSse(&engine.http, arena, p.name, url, headers.items, body, diag, &stream, onEvent);
    try stream.checkEnd(req.whole);
}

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
