//! The menu under the cursor: commands, sub-commands, flags, files, git branches
//! and package.json scripts. All of it comes from this machine, without a model.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const base = @import("menu/base.zig");
const commands = @import("menu/commands.zig");
const files = @import("menu/files.zig");
const git = @import("menu/git.zig");
const history_rows = @import("menu/history_rows.zig");
const project = @import("menu/project.zig");
const tools = @import("menu/tools.zig");
const urls = @import("history/urls.zig");
const specs = @import("specs.zig");
const shell_words = @import("shell_words.zig");
const platform = @import("platform.zig");
const Fixture = @import("menu/fixture.zig").Fixture;
const expectTexts = @import("menu/fixture.zig").expectTexts;

const List = base.List;
pub const max_items = base.max_items;
pub const Kind = base.Kind;
pub const Item = base.Item;
pub const Sources = base.Sources;
pub const RepoMemo = git.Memo;
pub const inList = base.inList;
pub const CommandIndex = commands.CommandIndex;
pub const projectRoot = git.projectRoot;
pub const isSafeRef = git.isSafeRef;
pub const mayShowChanged = git.mayShowChanged;
pub const isNodeTool = tools.isNodeTool;
pub const addJumps = history_rows.addJumps;
pub const addUrls = history_rows.addUrls;
pub const applyHistory = history_rows.applyHistory;

pub const Menu = struct {
    items: []Item = &.{},
    /// Length of the word under the cursor. The picked item replaces it.
    token_len: usize = 0,
    /// The first item is a sure guess, like the current branch after "git push origin".
    /// It stays first and is also the grey text.
    strong: bool = false,
    /// We can add words you typed here before.
    /// False when the menu already has everything, like the branches of this repo.
    open: bool = false,
    /// For "cd" to a folder in another place: the letters to look for in its name.
    /// Empty when that makes no sense here.
    jump: []const u8 = "",
    /// The word under the cursor, when it can be the start of a URL. See addUrls.
    url: []const u8 = "",
    /// The rows are everything that's valid here, like the branches of this repo.
    /// Any other word is wrong.
    exact: bool = false,
    /// The typed word is already a full name, like "git" next to "git-shell".
    whole: bool = false,
};

/// True for lines like "git add ", where the menu shows changed files.
pub fn needsGitStatus(spec_list: []const specs.Cmd, buffer: []const u8) bool {
    const ctx = specs.contextIn(spec_list, buffer);
    if (ctx.where != .argument or !std.mem.eql(u8, ctx.root, "git")) return false;
    const cmd = ctx.cmd orelse return false;
    if (ctx.partial.len > 0 and ctx.partial[0] == '-') return false;
    return git.showsChanged(cmd.name);
}

pub fn build(arena: Allocator, src: Sources, buffer: []const u8) Allocator.Error!Menu {
    const ctx = specs.contextIn(src.spec_list, buffer);
    const partial = ctx.partial;
    const can_be_url = ctx.where != .command and urls.startsUrl(partial);
    // After "https://" only a URL fits. The rows come later, from the history.
    if (can_be_url and std.mem.indexOf(u8, partial, "://") != null) return .{ .token_len = partial.len, .url = partial };

    var list: List = .{ .arena = arena };
    var m: Menu = .{ .token_len = partial.len };
    switch (ctx.where) {
        .nothing => return .{},
        .command => {
            if (partial.len == 0) return .{};
            if (looksLikePath(partial)) {
                try files.addPaths(&list, src, partial, false);
            } else {
                try commands.addCommands(&list, src, partial);
                // Aliases and shell functions aren't in PATH, but the history has them.
                m.open = true;
            }
        },
        .flag_value => {
            if (partial.len > 0) try files.addPaths(&list, src, partial, false);
            m.open = !looksLikePath(partial);
        },
        .argument => if (partial.len > 0 and partial[0] == '-') {
            if (ctx.cmd) |cmd| try commands.addFlags(&list, cmd, partial);
            // There's no spec for this tool, so we only know the flags you used before.
            m.open = ctx.cmd == null or src.learned;
        } else try addArguments(&list, &m, src, ctx),
    }
    m.items = list.items.items;
    m.strong = m.strong and m.items.len > 0;
    m.whole = list.whole;
    // Only with the ":". "http" alone can be a branch, a folder or "httpd".
    if (can_be_url and std.mem.indexOfScalar(u8, partial, ':') != null) m.url = partial;
    return m;
}

/// Rows for a word that isn't a flag: sub-commands, names from the project, and files.
fn addArguments(list: *List, m: *Menu, src: Sources, ctx: specs.Context) Allocator.Error!void {
    const partial = ctx.partial;
    const is_path = looksLikePath(partial);
    const subs = if (ctx.cmd) |cmd| cmd.subs else &.{};
    if (ctx.args == 0) {
        for (subs) |*s| {
            if (list.fits(s.name, partial)) try list.add(.{ .kind = .sub, .text = s.name, .desc = s.desc });
        }
    }
    const names = try addProjectNames(list, m, src, ctx);
    // File names come from the folder, so skip the ones from the history.
    m.open = !names.closed and !tools.isFileTool(ctx.root) and !is_path;
    if (tools.wantsJump(ctx.root) and ctx.args == 0 and partial.len >= 2 and !is_path) m.jump = partial;

    // Files after every space are noise. Only show them when the tool works on files,
    // or when you started a name.
    const show_files = if (is_path)
        true
    else if (names.no_files or (subs.len > 0 and !runsFile(ctx) and !src.learned))
        false
    else
        partial.len > 0 or tools.isFileTool(ctx.root);
    if (show_files) try files.addPaths(list, src, partial, tools.wantsFolder(ctx.root));
}

const ProjectNames = struct {
    /// The rows come from this project, so words from other places don't fit.
    closed: bool = false,
    /// A file name makes no sense here.
    no_files: bool = false,
};

/// A place that knows names of the project, like the branches of the repo.
/// For a new one, write the two functions and add a line to `name_sources`.
const NameSource = struct {
    /// True when the names fit this command.
    owns: *const fn (ctx: specs.Context) bool,
    add: *const fn (list: *List, m: *Menu, src: Sources, ctx: specs.Context) Allocator.Error!ProjectNames,
    /// It can set `Menu.exact`, then guesses from the history are checked against the rows.
    checked: bool = false,
};

const name_sources = [_]NameSource{
    .{ .owns = isGit, .add = addGitNames, .checked = true },
    .{ .owns = isNode, .add = addScriptNames, .checked = true },
    .{ .owns = isSsh, .add = addSshNames },
    .{ .owns = isMake, .add = addMakeNames },
};

/// Branches, scripts, hosts and targets.
fn addProjectNames(list: *List, m: *Menu, src: Sources, ctx: specs.Context) Allocator.Error!ProjectNames {
    for (name_sources) |source| {
        if (source.owns(ctx)) return source.add(list, m, src, ctx);
    }
    return .{};
}

/// True when a word of this command can be checked against the names of the project.
pub fn checksNames(ctx: specs.Context) bool {
    for (name_sources) |source| {
        if (source.checked and source.owns(ctx)) return true;
    }
    return false;
}

fn isGit(ctx: specs.Context) bool {
    return eql(ctx.root, "git") and ctx.cmd != null;
}

fn addGitNames(list: *List, m: *Menu, src: Sources, ctx: specs.Context) Allocator.Error!ProjectNames {
    const before = list.items.items.len;
    const names = try git.addGit(list, src, leafName(ctx), ctx.args, ctx.partial, &m.strong);
    const found = list.items.items.len > before;
    m.exact = found and names.complete;
    return .{ .closed = names.no_files or found, .no_files = names.no_files };
}

fn isNode(ctx: specs.Context) bool {
    return isNodeTool(ctx.root);
}

fn addScriptNames(list: *List, m: *Menu, src: Sources, ctx: specs.Context) Allocator.Error!ProjectNames {
    const root = ctx.root;
    const leaf = leafName(ctx);
    const is_run = eql(leaf, "run");
    if (ctx.args != 0 or !(is_run or (eql(leaf, root) and !eql(root, "npm")))) return .{};
    const before = list.items.items.len;
    try project.addScripts(list, src, ctx.partial);
    // After "run" only the scripts of this project fit.
    // Without it the tool's own commands fit too, and we don't know them all.
    const closed = is_run and !runsFile(ctx);
    m.exact = closed and list.items.items.len > before;
    return .{ .closed = closed };
}

fn isSsh(ctx: specs.Context) bool {
    return eql(ctx.root, "ssh") and ctx.args == 0;
}

fn addSshNames(list: *List, _: *Menu, src: Sources, ctx: specs.Context) Allocator.Error!ProjectNames {
    try project.addSshHosts(list, src, ctx.partial);
    return .{ .no_files = true };
}

fn isMake(ctx: specs.Context) bool {
    return eql(ctx.root, "make");
}

fn addMakeNames(list: *List, _: *Menu, src: Sources, ctx: specs.Context) Allocator.Error!ProjectNames {
    try project.addMakeTargets(list, src, ctx.partial);
    return .{ .closed = true };
}

/// The last sub-command on the line, or the tool itself.
fn leafName(ctx: specs.Context) []const u8 {
    return if (ctx.cmd) |cmd| cmd.name else ctx.root;
}

/// bun also runs a file: "bun main.ts", "bun run main.ts".
fn runsFile(ctx: specs.Context) bool {
    return eql(ctx.root, "bun") and ctx.args == 0 and (eql(leafName(ctx), "bun") or eql(leafName(ctx), "run"));
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn hasRef(arena: Allocator, src: Sources, name: []const u8) Allocator.Error!bool {
    const repo = try git.findRepo(arena, src, src.cwd) orelse return false;
    return git.hasRef(arena, src, repo, name);
}

/// The local branches. Empty outside a repo.
pub fn branchNames(arena: Allocator, src: Sources) Allocator.Error![]const []const u8 {
    const repo = try git.findRepo(arena, src, src.cwd) orelse return &.{};
    return git.branchNames(arena, src, repo);
}

/// Empty outside a repo.
pub fn currentBranch(arena: Allocator, src: Sources) Allocator.Error![]const u8 {
    const repo = try git.findRepo(arena, src, src.cwd) orelse return "";
    return git.currentBranch(arena, src, repo);
}

/// What all rows have in common after the typed text, or null.
/// "cat src/me" with the rows "src/menu/" and "src/menu.zig" gives "nu".
/// Rows from the history or from other places don't count, they are only guesses.
pub fn commonRest(m: *const Menu, typed: []const u8) ?[]const u8 {
    // The list was cut, so we don't see all the rows.
    if (m.items.len >= max_items) return null;
    // "." and ".." are whole words. Without this, "git add ." gets a grey "git"
    // from ".git/" and ".gitignore".
    if (std.mem.eql(u8, typed, ".") or std.mem.eql(u8, typed, "..")) return null;
    var first: []const u8 = "";
    var common: ?[]const u8 = null;
    for (m.items) |item| {
        switch (item.kind) {
            .history, .learned, .jump => continue,
            else => {},
        }
        if (!std.mem.startsWith(u8, item.text, typed)) return null;
        const so_far = common orelse {
            first = item.text;
            common = item.text;
            continue;
        };
        common = so_far[0 .. std.mem.indexOfDiff(u8, so_far, item.text) orelse so_far.len];
    }
    var end = (common orelse return null).len;
    // The rows can differ in the middle of a letter, or right after the escape sign.
    // Step back, so the grey text doesn't end with half of one.
    while (end > typed.len and end < first.len and first[end] & 0xC0 == 0x80) end -= 1;
    if (end > typed.len and end < first.len and shell_words.escaped(first, end)) end -= 1;
    return if (end > typed.len) first[typed.len..end] else null;
}

fn looksLikePath(word: []const u8) bool {
    if (word.len == 0) return false;
    return word[0] == '.' or word[0] == '~' or std.mem.indexOfScalar(u8, word, '/') != null or
        (platform.is_windows and std.mem.indexOfScalar(u8, word, '\\') != null);
}

test "the part all rows share" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("README.md", "x");
    try f.write("notes.md", "x");
    try f.write("notes.txt", "x");

    var m = try f.menu("cat REA");
    try testing.expectEqualStrings("DME.md", commonRest(&m, "REA").?);
    m = try f.menu("cat no");
    try testing.expectEqualStrings("tes.", commonRest(&m, "no").?);
    // The rows have nothing more in common.
    m = try f.menu("cat notes.");
    try testing.expect(commonRest(&m, "notes.") == null);
    // The menu ignores case, but grey text can't fix the letters you typed.
    m = try f.menu("cat rea");
    try testing.expectEqual(@as(usize, 1), m.items.len);
    try testing.expect(commonRest(&m, "rea") == null);
    m = try f.menu("cat zz");
    try testing.expect(commonRest(&m, "zz") == null);

    // "." is the current folder, so "git add ." must stay as it is.
    try f.write(".gitignore", "x");
    try f.write(".gitattributes", "x");
    m = try f.menu("cat .");
    try testing.expectEqual(@as(usize, 2), m.items.len);
    try testing.expect(commonRest(&m, ".") == null);
    m = try f.menu("cat .g");
    try testing.expectEqualStrings("it", commonRest(&m, ".g").?);

    // The names differ in the second byte of a letter, and right after the escape sign.
    const esc = [_]u8{platform.escape};
    var rows = [_]Item{ .{ .kind = .file, .text = "gr\xc3\xb6" }, .{ .kind = .file, .text = "gr\xc3\xbc" } };
    try testing.expectEqualStrings("r", commonRest(&.{ .items = &rows }, "g").?);
    rows = .{ .{ .kind = .file, .text = "a" ++ esc ++ " b" }, .{ .kind = .file, .text = "a" ++ esc ++ "&b" } };
    try testing.expect(commonRest(&.{ .items = &rows }, "a") == null);
}

test "nothing for an empty line or an open quote" {
    var f = try Fixture.init();
    defer f.deinit();
    try expectTexts(try f.menu(""), &.{});
    try expectTexts(try f.menu("echo 'abc"), &.{});
}

fn expectRow(m: Menu, text: []const u8) !void {
    for (m.items) |item| if (std.mem.eql(u8, item.text, text)) return;
    std.debug.print("no row '{s}' in:", .{text});
    for (m.items) |item| std.debug.print(" '{s}'", .{item.text});
    std.debug.print("\n", .{});
    return error.TestExpectedRow;
}

test "the menu reads Windows folders" {
    if (!platform.is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/deep");
    try tmp.dir.createDirPath(io, ".git/refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/refs/heads/login", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "my notes.md", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Code.CMD", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "readme.txt", .data = "" });
    const cwd = platform.plainSlashes(try tmp.dir.realPathFileAlloc(io, ".", arena));
    const src: Sources = .{ .io = io, .cwd = cwd, .home = cwd };

    try expectRow(try build(arena, src, "cat my"), "my` notes.md");
    try expectRow(try build(arena, src, "cd s"), "src\\");
    try expectRow(try build(arena, src, "cat src\\m"), "src\\main.zig");
    try expectRow(try build(arena, src, "cat src/m"), "src/main.zig");
    try expectRow(try build(arena, src, "cd ~\\src\\d"), "~\\src\\deep\\");
    try expectRow(try build(arena, src, try std.fmt.allocPrint(arena, "cat {s}/src/m", .{cwd})), try std.fmt.allocPrint(arena, "{s}/src/main.zig", .{cwd}));
    try expectRow(try build(arena, src, "git checkout l"), "login");
    try testing.expectEqualStrings("main", try currentBranch(arena, src));
    try testing.expectEqualStrings(cwd, projectRoot(io, try std.fmt.allocPrint(arena, "{s}/src/deep", .{cwd})));

    var changed = src;
    changed.cwd = try std.fmt.allocPrint(arena, "{s}/src", .{cwd});
    changed.git_status = "?? src/new file.zig\x00 M my notes.md\x00";
    try expectRow(try build(arena, changed, "git add "), "new` file.zig");
    try expectRow(try build(arena, changed, "git add ..\\"), "..\\my` notes.md");
    try expectRow(try build(arena, changed, "git add ../"), "../my` notes.md");

    var index: CommandIndex = .{};
    defer index.deinit();
    try index.load(testing.allocator, io, try std.fmt.allocPrint(arena, "relative;{s}", .{cwd}));
    var found = false;
    for (index.names) |name| {
        if (std.mem.eql(u8, name, "code")) found = true;
        try testing.expect(!std.mem.eql(u8, name, "readme"));
    }
    try testing.expect(found);
}
