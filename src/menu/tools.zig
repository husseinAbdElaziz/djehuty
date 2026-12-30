//! What we know about a tool by its name.

const inList = @import("base.zig").inList;
const platform = @import("../platform.zig");

pub fn isNodeTool(root: []const u8) bool {
    return inList(&.{ "npm", "pnpm", "yarn", "bun" }, root);
}

pub fn wantsFolder(root: []const u8) bool {
    if (platform.is_windows and inList(&.{ "Set-Location", "sl", "md" }, root)) return true;
    return inList(&.{ "cd", "pushd", "rmdir", "mkdir" }, root);
}

pub fn wantsJump(root: []const u8) bool {
    return inList(&.{ "cd", "pushd" }, root);
}

/// Tools that are nearly always followed by a file or folder name.
pub fn isFileTool(root: []const u8) bool {
    if (platform.is_windows and inList(&.{
        "Get-Content", "Get-ChildItem", "Remove-Item", "Copy-Item", "Move-Item", "gc", "dir", "type", "copy", "move", "del", "ii", "start", "notepad",
    }, root)) return true;
    return wantsFolder(root) or inList(&.{
        "cat",  "ls",    "ll",  "la",    "vim",  "nvim",  "vi",    "nano",   "code",    "open", "less", "more",
        "head", "tail",  "rm",  "cp",    "mv",   "touch", "chmod", "chown",  "source",  "bat",  "wc",   "diff",
        "tar",  "unzip", "zip", "file",  "stat", "du",    "tree",  "python", "python3", "node", "sh",   "bash",
        "zsh",  "ln",    "scp", "rsync", "eza",  "lsd",   "subl",  "zed",
    }, root);
}
