const std = @import("std");
const testing = std.testing;
const prompt = @import("prompt.zig");
const userSuggest = prompt.userSuggest;
const userExplain = prompt.userExplain;
const suffixFor = prompt.suffixFor;
const cleanCommand = prompt.cleanCommand;

test "cleanCommand" {
    try std.testing.expectEqualStrings("ls -la", cleanCommand("ls -la\n"));
    try std.testing.expectEqualStrings("ls -la", cleanCommand("```bash\nls -la\n```"));
    try std.testing.expectEqualStrings("ls -la", cleanCommand("`ls -la`"));
    try std.testing.expectEqualStrings("ls -la", cleanCommand("$ ls -la\nThis lists files."));
    try std.testing.expectEqualStrings("", cleanCommand("  \n"));
    try std.testing.expectEqualStrings("", cleanCommand("```"));
    try std.testing.expectEqualStrings("echo `date`", cleanCommand("echo `date`"));
}

test "suffixFor" {
    try std.testing.expectEqualStrings(" -m \"fix\"", suffixFor("git commit", "git commit -m \"fix\"").?);
    try std.testing.expectEqualStrings("-la", suffixFor("ls ", "ls -la").?);
    try std.testing.expectEqualStrings("-la", suffixFor("ls  ", "ls -la").?);
    try std.testing.expect(suffixFor("git commit", "git commit") == null);
    try std.testing.expect(suffixFor("git commit", "npm install") == null);
    try std.testing.expect(suffixFor("git commit", "git commit   ") == null);
}

test "userSuggest keeps recent commands on one line each" {
    const gpa = std.testing.allocator;
    const text = try userSuggest(gpa, "git ", "/tmp", &.{ "ls", "echo a\nb" }, "Git branch: main\n");
    defer gpa.free(text);
    try std.testing.expectEqualStrings("Recent commands:\nls\necho a\nFolder: /tmp\nGit branch: main\nTyped: git ", text);
}

test "userExplain keeps the end of long output" {
    const gpa = std.testing.allocator;
    const big = try gpa.alloc(u8, 10_000);
    defer gpa.free(big);
    @memset(big, 'a');
    big[big.len - 1] = 'Z';
    const text = try userExplain(gpa, "make", "2", big);
    defer gpa.free(text);
    try std.testing.expect(text.len < 6200);
    try std.testing.expect(text[text.len - 1] == 'Z');
}

test "userCommit has the changes and the start that is typed" {
    const gpa = std.testing.allocator;
    const plain = try prompt.userCommit(gpa, "File: a.txt\n+x\n", "");
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("The changes to commit:\nFile: a.txt\n+x\n", plain);

    const started = try prompt.userCommit(gpa, "File: a.txt\n+x\n", "fix: ");
    defer gpa.free(started);
    try std.testing.expect(std.mem.endsWith(u8, started, "+x\n\nThe subject line must start with: fix: "));
}
