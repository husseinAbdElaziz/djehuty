const std = @import("std");
const testing = std.testing;
const keys = @import("keys.zig");
const paint = @import("paint.zig");
const state = @import("state.zig");
const State = state.State;

/// The daemon's answer for the current line.
fn answer(s: *State, comptime rest: []const u8) !bool {
    var buf: [1024]u8 = undefined;
    return s.answer(try std.fmt.bufPrint(&buf, "s\t{d}\t" ++ rest, .{s.seq}));
}

const git_ch = "eckout\tspec\tp\t2\ts\x02checkout\x02\x02Switch branches\ts\x02cherry-pick\x02\x02Apply commits";

fn typedGitCh(s: *State) !void {
    s.* = .{};
    s.typed("git ch");
    try testing.expect(try answer(s, git_ch));
}

test "an answer gives the grey text and the rows" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    try typedGitCh(s);
    try testing.expectEqualStrings("eckout", s.ghost());
    try testing.expectEqual(2, s.list().len);
    try testing.expectEqualStrings("cherry-pick", s.list()[1].text);
    try testing.expectEqualStrings("cherry-pick", s.list()[1].label);
    try testing.expectEqualStrings("Apply commits", s.list()[1].desc);
    try testing.expectEqualStrings("ch", s.word());
}

test "an old answer is dropped" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    try typedGitCh(s);
    s.typed("git che");
    var buf: [64]u8 = undefined;
    try testing.expect(!s.answer(try std.fmt.bufPrint(&buf, "s\t{d}\told\thistory\tp", .{s.seq - 1})));
    try testing.expectEqualStrings("ckout", s.ghost());
}

test "typing on keeps what still fits" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    try typedGitCh(s);
    s.typed("git chec");
    try testing.expectEqualStrings("kout", s.ghost());
    try testing.expectEqual(1, s.list().len);
    try testing.expectEqualStrings("chec", s.word());

    // A different letter than the grey text.
    try typedGitCh(s);
    s.typed("git cher");
    try testing.expectEqualStrings("", s.ghost());
    try testing.expectEqualStrings("cherry-pick", s.list()[0].text);

    // Delete a letter and the rows stay. Start a new word and they go.
    s.typed("git c");
    try testing.expectEqual(1, s.list().len);
    s.typed("git c ");
    try testing.expectEqual(0, s.list().len);
}

test "taking a row replaces the word, and a folder gets no space" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    try typedGitCh(s);
    // Down goes around, and Up from the first row goes back to typing.
    s.down();
    s.down();
    const edit = s.takeRow().?;
    try testing.expectEqual(2, edit.drop);
    try testing.expectEqualStrings("cherry-pick", edit.text);
    try testing.expect(edit.space);
    s.down();
    try testing.expectEqual(1, s.sel);
    try testing.expect(s.up());
    try testing.expect(!s.up());

    s.typed("ls s");
    try testing.expect(try answer(s, "\t\tp\t1\td\x02src/\x02\x02folder"));
    try testing.expect(!s.takeRow().?.space);
}

test "Tab only takes a picked row, unless the setting says more" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    const rows = "\tpt\t3\th\x02claude init\x02\x02history\tc\x02claude\x02\x02";
    s.typed("cla");
    try testing.expect(try answer(s, "ude\thistory\tp\t3\th\x02claude init\x02\x02history"));
    try testing.expectEqual(null, s.takeTab());
    s.down();
    try testing.expectEqualStrings("claude init", s.takeTab().?.text);

    s.typed("clau");
    s.typed("cla");
    // The second row says the same as the grey text, so it adds the space.
    try testing.expect(try answer(s, "ude\thistory" ++ rows));
    const same = s.takeTab().?;
    try testing.expectEqualStrings("claude", same.text);
    try testing.expect(same.space);

    s.typed("clau");
    s.typed("cla");
    try testing.expect(try answer(s, "ng -v\thistory" ++ rows));
    const grey = s.takeTab().?;
    try testing.expectEqualStrings("ng -v", grey.text);
    try testing.expectEqual(0, grey.drop);
    s.down();
    try testing.expectEqualStrings("claude init", s.takeTab().?.text);
    // After Esc, Tab is for bash.
    s.hidden = true;
    s.clearList();
    try testing.expectEqual(null, s.takeTab());
    s.hidden = false;

    s.typed("clau");
    s.typed("cla");
    try testing.expect(try answer(s, "\t" ++ rows));
    try testing.expectEqualStrings("claude init", s.takeTab().?.text);
}

test "a word of the grey text" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    s.typed("git");
    try testing.expect(try answer(s, " commit -m x\thistory\tp"));
    try testing.expectEqualStrings(" commit", s.takeWord().?.text);
    try testing.expectEqualStrings(" commit -m x", s.takeGhost().?.text);

    var buf: [100]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.takeCounts(&w);
    try testing.expectEqualStrings("history:1:19", w.buffered());
}

test "text of the model does not replace grey text, and Esc keeps the list away" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    try typedGitCh(s);
    var buf: [64]u8 = undefined;
    try testing.expect(!s.answer(try std.fmt.bufPrint(&buf, "a\t{d}\tmodel", .{s.seq})));
    s.typed("git x");
    try testing.expect(s.answer(try std.fmt.bufPrint(&buf, "a\t{d}\tmodel", .{s.seq})));
    try testing.expectEqualStrings("model", s.ghost());

    s.hidden = true;
    try testing.expect(try answer(s, git_ch));
    try testing.expectEqual(0, s.list().len);
    s.newPrompt();
    try testing.expect(!s.hidden);
}

test "nothing from the socket can drive the terminal" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    s.typed("x");
    try testing.expect(try answer(s, "\x1b[31mred\\n\x07two\thistory\tp\t0\tF\x02a\x1bb\x02l\x1b]0;x\x07\x02d\x9b1"));
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try paint.draw(&w, s, &.{}, .{ .cols = 80, .lines = 24, .col = 3, .used = 1 });
    const out = w.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[31m") == null);
    try testing.expect(std.mem.indexOfAny(u8, out, "\x07\x9b") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\x1b]") == null);
    try testing.expect(std.mem.indexOf(u8, out, "red↵two") != null);
}

test "any bytes from the socket, any line and any screen are safe" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    var random_state: std.Random.DefaultPrng = .init(7);
    const random = random_state.random();
    const parts = [_][]const u8{ "\t", "\x02", "\\", "\\t", "\\n", "s", "a", "p", "j", "2", "99999999999999999999", "é", "日本", "\xe6", "\xff", "/", " ", "ch", "git ", "\x1b", "" };
    var line: [state.max_line]u8 = undefined;
    var msg: [4096]u8 = undefined;
    const draw_buf = try testing.allocator.alloc(u8, 128 * 1024);
    defer testing.allocator.free(draw_buf);
    for (0..20_000) |_| {
        switch (random.uintLessThan(u8, 8)) {
            0, 1, 2 => {
                // Add letters, delete some, or use another line.
                var len = if (random.boolean()) s.line_len else random.uintAtMost(usize, s.line_len);
                @memcpy(line[0..len], s.line()[0..len]);
                for (0..random.uintLessThan(usize, 4)) |_| {
                    const part = parts[random.uintLessThan(usize, parts.len)];
                    if (len + part.len > line.len) break;
                    @memcpy(line[len..][0..part.len], part);
                    len += part.len;
                }
                if (!s.isFor(line[0..len])) s.typed(line[0..len]);
            },
            3, 4 => {
                var w: std.Io.Writer = .fixed(&msg);
                try w.print("{s}\t{d}\t", .{ if (random.boolean()) "s" else "a", s.seq });
                if (random.boolean()) try w.print("x\thistory\tp\t{d}\t", .{random.uintAtMost(usize, s.line_len + 1)});
                for (0..random.uintLessThan(usize, 200)) |_| try w.writeAll(parts[random.uintLessThan(usize, parts.len)]);
                _ = s.answer(w.buffered());
            },
            5 => s.down(),
            6 => _ = if (random.boolean()) s.takeRow() else s.takeWord(),
            else => if (random.uintLessThan(u8, 9) == 0) s.newPrompt() else {
                _ = s.up();
            },
        }
        var w: std.Io.Writer = .fixed(draw_buf);
        const screen: paint.Screen = .{
            .cols = random.uintAtMost(usize, 120) + 1,
            .lines = random.uintAtMost(usize, 40) + 1,
            .col = random.uintAtMost(usize, 130),
            .used = random.uintAtMost(usize, 50),
        };
        try paint.draw(&w, s, &.{ .rows = random.uintAtMost(usize, 20) }, screen);
        try testing.expect(std.unicode.utf8ValidateSlice(w.buffered()));
        try testing.expect(s.tok <= s.line_len);
    }
}

test "every row of the box is as wide as the others" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    s.typed("ls ");
    try testing.expect(try answer(s, "\t\tp\t0\tF\x02short\x02\x02file\tF\x02" ++ "a-very-long-name-that-is-wider-than-the-column-can-ever-be-in-the-box" ++ "\x02\x02a long text that does not fit in a small window"));
    var buf: [8192]u8 = undefined;
    for (1..100) |cols| {
        s.min_name = 0;
        s.min_desc = 0;
        var w: std.Io.Writer = .fixed(&buf);
        try paint.draw(&w, s, &.{}, .{ .cols = cols, .lines = 24, .col = 5 % cols, .used = 1 });
        var rows = std.mem.splitSequence(u8, w.buffered(), "\r\n");
        _ = rows.first();
        var width: ?usize = null;
        while (rows.next()) |row| {
            // Without the colors. The indent is a cursor move, so it isn't counted.
            var plain: [2048]u8 = undefined;
            var n: usize = 0;
            var i: usize = 0;
            const end = std.mem.indexOf(u8, row, "\x1b[0m").?;
            while (i < end) {
                if (row[i] == 0x1b) {
                    while (!std.ascii.isAlphabetic(row[i])) i += 1;
                } else {
                    plain[n] = row[i];
                    n += 1;
                }
                i += 1;
            }
            const got = paint.cells(plain[0..n]);
            try testing.expect(got < cols);
            if (width) |first| try testing.expectEqual(first, got) else width = got;
        }
    }
}

test "colors are written like in zsh" {
    try testing.expectEqual(paint.Color{ .table = 236 }, paint.Color.parse("236"));
    try testing.expectEqual(paint.Color{ .table = 1 }, paint.Color.parse("red"));
    try testing.expectEqual(paint.Color{ .rgb = .{ 255, 136, 0 } }, paint.Color.parse("#ff8800"));
    try testing.expectEqual(paint.Color.none, paint.Color.parse("what"));
    const look: paint.Look = .parse("fg=244,underline");
    try testing.expectEqual(paint.Color{ .table = 244 }, look.fg);
    try testing.expect(look.underline and !look.bold);
}

test "our keys, and all others go to bash" {
    try testing.expectEqual(keys.Found{ .key = .up }, keys.find("[A"));
    try testing.expectEqual(keys.Found{ .key = .end }, keys.find("[4~"));
    try testing.expectEqual(keys.Found.more, keys.find(""));
    try testing.expectEqual(keys.Found.more, keys.find("[4"));
    try testing.expectEqual(keys.Found.other, keys.find("[2"));
    try testing.expectEqual(keys.Found.other, keys.find("b"));
}

test "Tab completes the current word" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    s.typed("cl");
    try testing.expect(try answer(s, "aude init\thistory\tpwaude \t2\tc\x02clang\x02\x02"));
    // Typing along keeps the rest of the word.
    s.typed("cla");
    try testing.expectEqualStrings("ude ", s.takeTab().?.text);
    s.typed("clx");
    try testing.expectEqual(null, s.takeTab());

    // No word yet: go to the first row, and then take it.
    s.typed("git ");
    try testing.expect(try answer(s, "\t\tpw\t0\ts\x02status\x02\x02"));
    try testing.expect(s.tabPicks());
    s.down();
    try testing.expect(!s.tabPicks());
    try testing.expectEqualStrings("status", s.takeTab().?.text);

    // After Esc, Tab is for bash.
    s.typed("cla");
    try testing.expect(try answer(s, "ude\thistory\tpwude "));
    s.hidden = true;
    try testing.expectEqual(null, s.takeTab());
}
