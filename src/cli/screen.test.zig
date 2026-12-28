const std = @import("std");
const testing = std.testing;

const screen = @import("screen.zig");

test "cut: the output of the last command" {
    const text =
        \\~/work main > ls
        \\a.txt
        \\~/work main > make test
        \\cc -o app main.c
        \\main.c:3: error: unknown type
        \\~/work main > djehuty explain
        \\
    ;
    try testing.expectEqualStrings("cc -o app main.c\nmain.c:3: error: unknown type", screen.cut(text, "make test", ""));
}

test "cut: the last run wins" {
    const text = "$ make\nfirst\n$ make\nsecond\n$ djehuty explain\n";
    try testing.expectEqualStrings("second", screen.cut(text, "make", ""));
}

test "cut: an output line with the command in it is not the command line" {
    const text = "% foo\nzsh: command not found: foo\n% djehuty explain";
    try testing.expectEqualStrings("zsh: command not found: foo", screen.cut(text, "foo", ""));
}

test "cut: text right of the command, like a clock" {
    const text = "> make      12:01\nboom\n> djehuty explain      12:02\n";
    try testing.expectEqualStrings("boom", screen.cut(text, "make", ""));
}

test "cut: only the first line of a long command is looked for" {
    const text = "$ cat <<E\n> hi\n> E\nhi\n$ explain\n";
    try testing.expectEqualStrings("> hi\n> E\nhi", screen.cut(text, "cat <<E\nhi\nE", ""));
}

test "cut: nothing when the command isn't on the screen" {
    try testing.expectEqualStrings("", screen.cut("$ ls\na\n$ djehuty explain\n", "make", ""));
    try testing.expectEqualStrings("", screen.cut("$ djehuty explain\n", "make", ""));
    try testing.expectEqualStrings("", screen.cut("", "make", ""));
    try testing.expectEqualStrings("", screen.cut("$ make\nboom\n$ explain\n", "", ""));
    // The prompt changed, so we can't be sure which line is the command.
    try testing.expectEqualStrings("", screen.cut("[0] make\nboom\n[2] djehuty explain\n", "make", ""));
}

test "cut: the top line of a two-line prompt is not sent" {
    const text =
        \\~/Work/secret-proj on main
        \\> make
        \\boom
        \\
        \\~/Work/secret-proj on main
        \\> djehuty explain
        \\
    ;
    try testing.expectEqualStrings("boom", screen.cut(text, "make", "secret-proj"));
    // Without "~" the name of the folder tells us.
    const named = "[secret-proj main]\n> make\nboom\n[secret-proj main]\n> djehuty explain\n";
    try testing.expectEqualStrings("boom", screen.cut(named, "make", "secret-proj"));
    // A command that failed twice ends with the same line, and that line is output.
    const twice = "$ make\nError 2\n$ make\nError 2\n$ djehuty explain\n";
    try testing.expectEqualStrings("Error 2", screen.cut(twice, "make", "proj"));
}
