//! Reads the config file.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const config = @import("../config.zig");
const Config = config.Config;
const Provider = config.Provider;
const line_mod = @import("line.zig");
const Scalar = line_mod.Scalar;

pub const Diag = struct {
    line: usize = 0,
    message: []const u8 = "",
};

pub const ParseError = error{ InvalidConfig, OutOfMemory };

/// Everything is allocated in `arena`.
pub fn parse(arena: Allocator, text: []const u8, diag: *Diag) ParseError!Config {
    var parser: Parser = .{ .arena = arena, .diag = diag };
    try parser.providers.appendSlice(arena, &config.builtin);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        parser.line_no += 1;
        try parser.readLine(raw);
    }
    parser.cfg.providers = parser.providers.items;
    try parser.checkActive();
    return parser.cfg;
}

const Section = union(enum) {
    top,
    suggest,
    privacy,
    providers,
    /// Index in `Parser.providers`.
    provider: usize,
};

const Parser = struct {
    arena: Allocator,
    diag: *Diag,
    cfg: Config = .{},
    providers: std.ArrayList(Provider) = .empty,
    line_no: usize = 0,

    /// The sections around this line. The deepest path is providers > name > key.
    stack: [3]Level = .{ .{ .indent = 0, .section = .top }, undefined, undefined },
    depth: usize = 1,
    /// Set by a "name:" line. The next line shows how far its keys are indented.
    opened: ?Section = null,

    const Level = struct { indent: usize, section: Section };

    fn fail(self: *Parser, message: []const u8) ParseError {
        self.diag.* = .{ .line = self.line_no, .message = message };
        return error.InvalidConfig;
    }

    fn readLine(self: *Parser, raw: []const u8) ParseError!void {
        const line = (line_mod.splitLine(raw) catch |err| return self.fail(switch (err) {
            error.BadIndent => "indent with spaces, not tabs",
            error.BadLine => "expected: key: value",
        })) orelse return;
        const section = try self.sectionAt(line.indent);
        if (line.value.len == 0) {
            self.opened = try self.openSection(section, line.key);
            return;
        }

        const value = line_mod.parseScalar(self.arena, line.value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadValue => return self.fail("bad value (put text with special characters in \"quotes\")"),
        };
        switch (section) {
            .top => {
                if (!eql(line.key, "provider")) return self.fail("unknown key");
                self.cfg.provider = try self.wantString(value);
            },
            .suggest => try self.setSuggest(line.key, value),
            .privacy => try self.setPrivacy(line.key, value),
            .providers => return self.fail("expected a provider name, with its keys on the next lines"),
            .provider => |i| try self.setProvider(&self.providers.items[i], line.key, value),
        }
    }

    /// The section that a line with this indent belongs to.
    fn sectionAt(self: *Parser, indent: usize) ParseError!Section {
        if (self.opened) |section| {
            if (indent > self.stack[self.depth - 1].indent) {
                self.stack[self.depth] = .{ .indent = indent, .section = section };
                self.depth += 1;
            }
            self.opened = null;
        }
        while (self.depth > 1 and indent < self.stack[self.depth - 1].indent) self.depth -= 1;
        const level = self.stack[self.depth - 1];
        if (indent != level.indent) return self.fail("bad indentation");
        return level.section;
    }

    /// For a "name:" line without a value.
    fn openSection(self: *Parser, parent: Section, name: []const u8) ParseError!Section {
        switch (parent) {
            .top => {
                if (eql(name, "suggest")) return .suggest;
                if (eql(name, "privacy")) return .privacy;
                if (eql(name, "providers")) return .providers;
                if (eql(name, "provider")) return self.fail("expected a value after ':'");
                return self.fail("unknown section");
            },
            .providers => {
                for (self.providers.items, 0..) |p, i| {
                    if (eql(p.name, name)) return .{ .provider = i };
                }
                try self.providers.append(self.arena, .{ .name = try self.arena.dupe(u8, name), .kind = .openai });
                return .{ .provider = self.providers.items.len - 1 };
            },
            else => return self.fail("expected a value after ':'"),
        }
    }

    fn setSuggest(self: *Parser, key: []const u8, value: Scalar) ParseError!void {
        const cfg = &self.cfg;
        if (eql(key, "enabled")) {
            cfg.suggest_enabled = try self.wantBool(value);
        } else if (eql(key, "ai")) {
            cfg.suggest_ai = try self.wantBool(value);
        } else if (eql(key, "hints")) {
            cfg.hints = try self.wantBool(value);
        } else if (eql(key, "next")) {
            cfg.suggest_next = try self.wantBool(value);
        } else if (eql(key, "learn")) {
            cfg.learn = try self.wantBool(value);
        } else if (eql(key, "tab")) {
            cfg.tab = std.meta.stringToEnum(config.Tab, try self.wantString(value)) orelse
                return self.fail("tab must be word, suggest or shell");
        } else if (eql(key, "debounce_ms")) {
            cfg.debounce_ms = try self.wantInt(value, 0, 10_000);
        } else if (eql(key, "min_chars")) {
            cfg.min_chars = try self.wantInt(value, 1, 1000);
        } else return self.fail("unknown key");
    }

    fn setPrivacy(self: *Parser, key: []const u8, value: Scalar) ParseError!void {
        const cfg = &self.cfg;
        if (eql(key, "redact")) {
            cfg.redact = try self.wantBool(value);
        } else if (eql(key, "cloud_suggestions")) {
            cfg.cloud_suggestions = try self.wantBool(value);
        } else if (eql(key, "cloud_changes")) {
            cfg.cloud_changes = try self.wantBool(value);
        } else if (eql(key, "project_notes")) {
            cfg.project_notes = try self.wantBool(value);
        } else return self.fail("unknown key");
    }

    fn setProvider(self: *Parser, p: *Provider, key: []const u8, value: Scalar) ParseError!void {
        if (eql(key, "kind")) {
            p.kind = std.meta.stringToEnum(config.Kind, try self.wantString(value)) orelse
                return self.fail("kind must be apple, anthropic, openai or cli");
        } else if (eql(key, "model")) {
            p.model = try self.wantString(value);
        } else if (eql(key, "fast_model")) {
            p.fast_model = try self.wantString(value);
        } else if (eql(key, "base_url")) {
            const url = try self.wantString(value);
            if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://"))
                return self.fail("base_url must start with http:// or https://");
            p.base_url = std.mem.trimEnd(u8, url, "/");
        } else if (eql(key, "api_key_env")) {
            p.api_key_env = try self.wantString(value);
            p.key_env_in_file = true;
        } else if (eql(key, "command")) {
            p.command = try self.wantString(value);
        } else if (eql(key, "effort")) {
            const effort = try self.wantString(value);
            for ([_][]const u8{ "low", "medium", "high", "xhigh", "max", "none" }) |known| {
                if (eql(known, effort)) break;
            } else return self.fail("effort must be low, medium, high, xhigh, max or none");
            p.effort = effort;
        } else return self.fail("unknown key");
    }

    /// The chosen provider must have all it needs. This isn't about one line, so there's no number.
    fn checkActive(self: *Parser) ParseError!void {
        self.line_no = 0;
        const p = self.cfg.active() orelse return self.fail("provider isn't defined (add it under providers:)");
        switch (p.kind) {
            .apple, .none => {},
            .cli => if (p.command.len == 0) return self.fail("the active provider has no command"),
            .anthropic, .openai => {
                if (p.model.len == 0) return self.fail("the active provider has no model");
                if (p.base_url.len == 0) return self.fail("the active provider has no base_url");
                // Anyone on the way can read a key sent over plain http.
                if (p.isPlainHttp() and !p.isLocal())
                    return self.fail("base_url must use https:// unless it points to this machine");
            },
        }
    }

    fn wantString(self: *Parser, v: Scalar) ParseError![]const u8 {
        // These values go into URLs and HTTP headers.
        for (v.text) |c| {
            if (c < 0x20 or c == 0x7f) return self.fail("text must not contain line breaks or control characters");
        }
        return v.text;
    }

    fn wantBool(self: *Parser, v: Scalar) ParseError!bool {
        if (!v.quoted and eql(v.text, "true")) return true;
        if (!v.quoted and eql(v.text, "false")) return false;
        return self.fail("expected true or false");
    }

    fn wantInt(self: *Parser, v: Scalar, min: i64, max: i64) ParseError!u32 {
        if (v.quoted) return self.fail("expected a number");
        const n = std.fmt.parseInt(i64, v.text, 10) catch return self.fail("expected a number");
        return if (n >= min and n <= max) @intCast(n) else self.fail("number is out of range");
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "empty file gives defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(), "", &diag);
    try testing.expectEqualStrings(config.default_provider, cfg.provider);
    try testing.expectEqual(@as(usize, 5), cfg.providers.len);
    try testing.expect(cfg.suggest_next);
    try testing.expect(cfg.learn);
    try testing.expectEqual(.word, cfg.tab);
}

test "the guess for an empty line can be turned off" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const cfg = try parse(arena_state.allocator(), "suggest:\n  next: false\n", &diag);
    try testing.expect(!cfg.suggest_next);
}

test "errors carry a line number" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    try testing.expectError(error.InvalidConfig, parse(arena_state.allocator(), "provider: apple\nsuggest:\n  enabeld: true\n", &diag));
    try testing.expectEqual(@as(usize, 3), diag.line);
    try testing.expectError(error.InvalidConfig, parse(arena_state.allocator(), "provider: nope\n", &diag));
    try testing.expectError(error.InvalidConfig, parse(arena_state.allocator(), "suggest:\n  debounce_ms: fast\n", &diag));
}

test "plain http to a remote host is refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    try testing.expectError(error.InvalidConfig, parse(arena_state.allocator(),
        \\provider: x
        \\providers:
        \\  x:
        \\    base_url: http://example.com/v1
        \\    model: m
    , &diag));
}

test "values: quotes, comments and types" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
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
    try testing.expectEqual(@as(u32, 7), cfg.min_chars);
    try testing.expectEqualStrings("it's#1", cfg.active().?.model);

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
        try testing.expectError(error.InvalidConfig, parse(arena, bad, &diag));
    }
}

test "fuzz config parse" {
    try testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var buf: [512]u8 = undefined;
    const n = smith.valueRangeAtMost(u16, 0, buf.len);
    smith.bytes(buf[0..n]);
    var diag: Diag = .{};
    _ = parse(arena_state.allocator(), buf[0..n], &diag) catch {};
}

test "what Tab does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    try testing.expectEqual(.word, (try parse(arena_state.allocator(), "", &diag)).tab);
    const cfg = try parse(arena_state.allocator(), "suggest:\n  tab: suggest\n", &diag);
    try testing.expectEqual(.suggest, cfg.tab);
    try testing.expectError(error.InvalidConfig, parse(arena_state.allocator(), "suggest:\n  tab: maybe\n", &diag));
    try testing.expectEqualStrings("tab must be word, suggest or shell", diag.message);
}
