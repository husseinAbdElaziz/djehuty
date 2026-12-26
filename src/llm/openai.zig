//! OpenAI chat completions API.
//! The same code talks to LM Studio, Ollama, llama.cpp and other servers that copy this API.

const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("../config.zig");
const llm = @import("../llm.zig");
const sse = @import("../sse.zig");
const http = @import("http.zig");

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

/// Handle one stream event. Returns true when the stream is done.
pub fn onEvent(stream: *http.Stream, event: sse.Event) anyerror!bool {
    if (std.mem.eql(u8, std.mem.trim(u8, event.data, " "), "[DONE]")) {
        stream.complete = true;
        return true;
    }
    const parsed = http.parseEvent(Chunk, stream.gpa, event.data) orelse return false;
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
    const key = try llm.resolveKey(arena, engine.env, p);
    if (key == null and !p.isLocal()) {
        diag.set("{s}: no API key. {s}", .{ p.name, try llm.keyHint(arena, .of(engine.env), p.name, p.api_key_env) });
        return error.ProviderFailed;
    }

    const model = if (req.fast) p.suggestModel() else p.model;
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
