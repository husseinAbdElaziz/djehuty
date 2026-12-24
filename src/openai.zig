//! OpenAI chat completions API.
//! The same code talks to LM Studio, Ollama, llama.cpp and other servers that copy this API.

const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const llm = @import("llm.zig");
const sse = @import("sse.zig");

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
    var out: std.Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    write(&js, p, model, req) catch return error.OutOfMemory;
    return out.written();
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
    if (req.system.len > 0) {
        try js.beginObject();
        try js.objectField("role");
        try js.write("system");
        try js.objectField("content");
        try js.write(req.system);
        try js.endObject();
    }
    for (req.messages) |m| {
        try js.beginObject();
        try js.objectField("role");
        try js.write(@tagName(m.role));
        try js.objectField("content");
        try js.write(m.content);
        try js.endObject();
    }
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

const State = struct {
    gpa: Allocator,
    sink: llm.Sink,
    diag: *llm.Diag,
    name: []const u8,
};

fn onEvent(state: *State, event: sse.Event) anyerror!bool {
    if (std.mem.eql(u8, std.mem.trim(u8, event.data, " "), "[DONE]")) return true;
    var arena_state = std.heap.ArenaAllocator.init(state.gpa);
    defer arena_state.deinit();
    const chunk = std.json.parseFromSliceLeaky(Chunk, arena_state.allocator(), event.data, .{
        .ignore_unknown_fields = true,
    }) catch return false;
    if (chunk.@"error") |e| {
        state.diag.set("{s}: {s}", .{ state.name, e.message });
        return error.ProviderFailed;
    }
    for (chunk.choices) |choice| {
        if (choice.delta) |d| {
            if (d.content) |text| {
                if (text.len > 0) try state.sink.write(text);
            }
        }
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
    const key = try llm.resolveKey(arena, engine.env, p);
    if (key == null and !p.isLocal()) {
        diag.set("{s}: no API key. Run: djehuty key set {s}", .{ p.name, p.name });
        return error.ProviderFailed;
    }

    const model = if (req.fast) p.suggestModel() else p.model;
    const body = try buildBody(arena, p, model, req);
    const url = try std.fmt.allocPrint(arena, "{s}/chat/completions", .{p.base_url});

    var headers: std.ArrayList(llm.Header) = .empty;
    if (key) |k| {
        try headers.append(arena, .{
            .name = "authorization",
            .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{k}),
        });
    }

    var state: State = .{ .gpa = engine.gpa, .sink = sink, .diag = diag, .name = p.name };
    try llm.postSse(engine, arena, p.name, url, headers.items, body, diag, &state, onEvent);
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

const TestSink = struct {
    list: std.ArrayList(u8) = .empty,
    fn write(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        try self.list.appendSlice(std.testing.allocator, text);
    }
};

test "stream chunks" {
    var ts: TestSink = .{};
    defer ts.list.deinit(std.testing.allocator);
    var diag: llm.Diag = .{};
    var state: State = .{
        .gpa = std.testing.allocator,
        .sink = .{ .ctx = &ts, .func = TestSink.write },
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
