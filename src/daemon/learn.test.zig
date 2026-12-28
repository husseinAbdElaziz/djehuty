const std = @import("std");
const testing = std.testing;

const learn = @import("learn.zig");
const menu = @import("../menu.zig");

test "only a plain help command is repeated" {
    const top = learn.helpCmd("mytool --help").?;
    try testing.expectEqualStrings("mytool", top.tool);
    try testing.expectEqual(@as(usize, 0), top.n_subs);

    const sub = learn.helpCmd("mytool remote add --help").?;
    try testing.expectEqual(@as(usize, 2), sub.n_subs);
    try testing.expectEqualStrings("add", sub.subs[1]);
    // A row taken from the menu leaves a space at the end.
    try testing.expect(learn.helpCmd(" mytool --help ") != null);

    for ([_][]const u8{
        "mytool",
        "mytool --help --all",
        "mytool run",
        "mytool --force --help",
        "mytool a b c --help",
        "./mytool --help",
        "/usr/bin/mytool --help",
        "mytool --help | less",
        "mytool $(id) --help",
        "mytool 'a b' --help",
        "FOO=1 mytool --help",
        // These don't ask for help: "du -h" shows sizes, "tee help" writes a file.
        "du -h",
        "mytool remote -h",
        "tee help",
        "mytool help",
        // These would run another program.
        "sudo mytool --help",
        "env mytool --help",
        "xargs --help",
    }) |cmd| try testing.expect(learn.helpCmd(cmd) == null);
}

fn expectFlag(help: learn.Help, name: []const u8, takes_arg: bool, desc: []const u8) !void {
    for (help.flags) |f| {
        if (!menu.inList(f.names, name)) continue;
        try testing.expectEqual(takes_arg, f.takes_arg);
        try testing.expectEqualStrings(desc, f.desc);
        return;
    }
    std.debug.print("no flag {s}\n", .{name});
    return error.NoFlag;
}

fn expectSub(help: learn.Help, name: []const u8, desc: []const u8) !void {
    for (help.subs) |s| {
        if (!std.mem.eql(u8, s.name, name)) continue;
        return testing.expectEqualStrings(desc, s.desc);
    }
    std.debug.print("no sub-command {s}\n", .{name});
    return error.NoSub;
}

test "help text the way Go tools print it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const help = try learn.parseHelp(arena_state.allocator(), "mytool",
        \\Does things with boxes.
        \\
        \\Usage:
        \\  mytool [command]
        \\
        \\Available Commands:
        \\  add         Add a box
        \\  completion  Generate the autocompletion script
        \\  list, ls    List the boxes
        \\
        \\Flags:
        \\  -c, --config string   Config file (default "~/.mytool")
        \\      --dry-run         Change nothing
        \\  -h, --help            help for mytool
        \\  -v, --verbose count   More output
        \\
        \\Use "mytool [command] --help" for more information about a command.
        \\
    );
    try testing.expectEqual(@as(usize, 3), help.subs.len);
    try expectSub(help, "add", "Add a box");
    try expectSub(help, "list", "List the boxes");
    try testing.expectEqual(@as(usize, 4), help.flags.len);
    try expectFlag(help, "--config", true, "Config file (default \"~/.mytool\")");
    try expectFlag(help, "-c", true, "Config file (default \"~/.mytool\")");
    try expectFlag(help, "--dry-run", false, "Change nothing");
    try expectFlag(help, "--help", false, "help for mytool");
}

test "help text in other common forms" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const help = try learn.parseHelp(arena_state.allocator(), "mytool",
        // Colors, and the way Rust, Python and Node tools write a value.
        "\x1b[1mCommands:\x1b[0m\n" ++
            \\  mytool build [project]   Build the project
            \\  mytool new <name>        Make a new one
            \\  see the docs for more
            \\
            \\Options:
            \\  -o, --output <FILE>      Where to write
            \\  -j JOBS, --jobs JOBS     How many at once
            \\      --color[=WHEN]       Use colors
            \\      --[no-]cache         Keep a cache
            \\      --name=VALUE         Set the name
            \\  -I<dir>                  Add a folder
            \\  -q
            \\          Print less
            \\  -x                       Tabs and a very long description that goes on and on and on and on and on and on and on
            \\
            \\Not a flag line:
            \\usage: mytool [-abc] file
            \\  mytool is free software - see the license
            \\
    );
    try testing.expectEqual(@as(usize, 2), help.subs.len);
    try expectSub(help, "build", "Build the project");
    try expectSub(help, "new", "Make a new one");
    try expectFlag(help, "--output", true, "Where to write");
    try expectFlag(help, "-j", true, "How many at once");
    try expectFlag(help, "--jobs", true, "How many at once");
    try expectFlag(help, "--color", false, "Use colors");
    try expectFlag(help, "--cache", false, "Keep a cache");
    try expectFlag(help, "--name", true, "Set the name");
    try expectFlag(help, "-I", true, "Add a folder");
    try expectFlag(help, "-q", false, "Print less");
    try testing.expectEqual(@as(usize, 8), help.flags.len);
    for (help.flags) |f| try testing.expect(f.desc.len <= 80);

    // A tab in the description would break our file.
    const tabs = try learn.parseHelp(arena_state.allocator(), "mytool", "Options:\n  -t  one\ttwo\n");
    try expectFlag(tabs, "-t", false, "one two");
}

test "a man page" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const help = try learn.parseHelp(arena_state.allocator(), "mytool",
        // Bold is a letter, a backspace and the same letter.
        "N\x08NA\x08AM\x08ME\x08E\n" ++
            "     mytool \xe2\x80\x93\x08\xe2\x80\x93 keeps boxes\n\n" ++
            "D\x08DE\x08ES\x08SC\x08CR\x08RI\x08IP\x08PT\x08TI\x08IO\x08ON\x08N\n" ++
            "     -\x08-a\x08a      Show all boxes. With the long form\n" ++
            "             -l) it also shows the size.\n" ++
            "     -D _\x08f_\x08o_\x08r_\x08m_\x08a_\x08t\n" ++
            "             How to print the date.\n" ++
            "     -2 \t   Use 256 colours.\n" ++
            "     --raw-output / -r:\n" ++
            "\n" ++
            "       Print the text as it is.\n" ++
            "\n" ++
            "     --last\n" ++
            "\n" ++
            "S\x08SE\x08EE\x08E A\x08AL\x08LS\x08SO\x08O\n" ++
            "     boxes(7)\n");
    try expectFlag(help, "-a", false, "Show all boxes. With the long form");
    try expectFlag(help, "-D", true, "How to print the date.");
    try expectFlag(help, "-2", false, "Use 256 colours.");
    try expectFlag(help, "--raw-output", false, "Print the text as it is.");
    try expectFlag(help, "-r", false, "Print the text as it is.");
    // The heading after an empty line is not its description.
    try expectFlag(help, "--last", false, "");
    // "-l)" is the rest of a sentence.
    try testing.expectEqual(@as(usize, 5), help.flags.len);
}

test "a wrapped description is not a sub-command" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const help = try learn.parseHelp(arena_state.allocator(), "mytool",
        \\Commands:
        \\  deploy      Deploy the app to the
        \\              cluster
        \\  status      Show it
        \\
    );
    try testing.expectEqual(@as(usize, 2), help.subs.len);
    try expectSub(help, "deploy", "Deploy the app to the");
    try expectSub(help, "status", "Show it");
}

test "a help we already read is not run again" {
    try testing.expect(!learn.hasRows("", ""));
    try testing.expect(learn.hasRows("s\t\tadd\tAdd one\n", ""));
    try testing.expect(!learn.hasRows("s\t\tadd\tAdd one\n", "add"));
    try testing.expect(learn.hasRows("f\tadd\t0\t--force\t\n", "add"));
    // Rows from the man page don't count for the top, because the help is better.
    try testing.expect(!learn.hasRows("f\t\t0\t--force\t\nm\n", ""));
    try testing.expect(learn.hasRows("f\t\t0\t--force\t\nm\nf\tadd\t0\t-x\t\n", "add"));
}

test "sub-commands under other headings than Commands" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const help = try learn.parseHelp(arena, "mytool",
        \\mytool - keeps boxes
        \\
        \\Set up
        \\  mytool install claude      connect your agent
        \\  mytool doctor              check that everything works
        \\
        \\Every day
        \\   gain               how much you saved
        \\   show <id>          open one
        \\
        \\Only one line here
        \\   alone              not enough to be sure
        \\
        \\Options
        \\   json               print JSON
        \\   yaml               print YAML
        \\
        \\All of them:    mytool help --all
        \\
    );
    try testing.expectEqual(@as(usize, 4), help.subs.len);
    try expectSub(help, "install", "connect your agent");
    try expectSub(help, "doctor", "check that everything works");
    try expectSub(help, "gain", "how much you saved");
    try expectSub(help, "show", "open one");

    // With a "Commands" heading we don't guess under the other ones.
    const strict = try learn.parseHelp(arena, "mytool",
        \\Commands:
        \\  add      Add a box
        \\
        \\Shapes:
        \\  round    A round box
        \\  square   A square box
        \\
    );
    try testing.expectEqual(@as(usize, 1), strict.subs.len);
    try expectSub(strict, "add", "Add a box");
}

test "text that is no help gives nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const help = try learn.parseHelp(arena_state.allocator(), "df",
        \\Filesystem      Size   Used  Avail Capacity  Mounted on
        \\/dev/disk3s1   460Gi   10Gi  120Gi     8%    /
        \\devfs          200Ki  200Ki    0Bi   100%    /dev
        \\
    );
    try testing.expectEqual(@as(usize, 0), help.subs.len + help.flags.len);
}

test "what we learned goes to a file and comes back as a spec" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const top: learn.Help = .{
        .subs = &.{ .{ .name = "add", .desc = "Add a box" }, .{ .name = "list" } },
        .flags = &.{.{ .names = &.{ "-c", "--config" }, .takes_arg = true, .desc = "Config file" }},
    };
    var text = try learn.merge(arena, "", "", top);
    // The help of a sub-command comes later, and is added to the same file.
    text = try learn.merge(arena, text, "add", .{ .flags = &.{.{ .names = &.{"--force"}, .desc = "Old one" }} });
    text = try learn.merge(arena, text, "add", .{ .flags = &.{.{ .names = &.{"--force"}, .desc = "Replace it" }} });

    const cmd = (try learn.load(arena, "mytool", text)).?;
    try testing.expectEqualStrings("mytool", cmd.name);
    try testing.expectEqual(@as(usize, 2), cmd.subs.len);
    try testing.expectEqualStrings("Add a box", cmd.subs[0].desc);
    try testing.expectEqual(@as(usize, 1), cmd.subs[0].opts.len);
    try testing.expectEqualStrings("Replace it", cmd.subs[0].opts[0].desc);
    try testing.expect(cmd.opts[0].takes_arg);
    try testing.expectEqualStrings("--config", cmd.opts[0].names[1]);

    // A name that the shell reads in a special way is never used.
    const bad = "s\t\t$(id)\tx\ns\t\tok\tfine\nf\t\t0\t--a;b -$x --good\tdesc\nf\t../x\t0\t--up\t\nnonsense\n";
    const safe = (try learn.load(arena, "mytool", bad)).?;
    try testing.expectEqual(@as(usize, 1), safe.subs.len);
    try testing.expectEqualStrings("ok", safe.subs[0].name);
    try testing.expectEqual(@as(usize, 1), safe.opts.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"--good"}), safe.opts[0].names);
    try testing.expect(try learn.load(arena, "mytool", "") == null);
}

test "a learned spec adds rows and takes nothing away" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = @import("../platform.zig").plainSlashes(buf[0..try tmp.dir.realPath(testing.io, &buf)]);

    const text = try learn.merge(arena, "", "", .{
        .subs = &.{.{ .name = "new", .desc = "Make one" }},
        .flags = &.{.{ .names = &.{"--force"}, .desc = "Replace it" }},
    });
    const list = [_]@import("../specs.zig").Cmd{(try learn.load(arena, "mytool", text)).?};
    const src: menu.Sources = .{ .io = testing.io, .cwd = root, .home = root, .spec_list = &list, .learned = true };

    var m = try menu.build(arena, src, "mytool n");
    try testing.expectEqual(@as(usize, 2), m.items.len);
    try testing.expectEqualStrings("new", m.items[0].text);
    try testing.expectEqualStrings("Make one", m.items[0].desc);
    // A file still fits, and so do the words from the history.
    try testing.expectEqualStrings("notes.txt", m.items[1].text);
    try testing.expect(m.open and !m.exact);

    m = try menu.build(arena, src, "mytool --f");
    try testing.expectEqualStrings("--force", m.items[0].text);
    // The help text can miss a flag, so the flags you typed before stay.
    try testing.expect(m.open);

    // A tool that works on files still shows them after a space.
    const cat = [_]@import("../specs.zig").Cmd{(try learn.load(arena, "cat", text)).?};
    m = try menu.build(arena, .{ .io = testing.io, .cwd = root, .home = root, .spec_list = &cat, .learned = true }, "cat ");
    try testing.expectEqualStrings("notes.txt", m.items[m.items.len - 1].text);
}
