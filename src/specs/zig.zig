const specs = @import("../specs.zig");
const Cmd = specs.Cmd;
const Opt = specs.Opt;

pub const cmd: Cmd = .{ .name = "zig", .desc = "Zig compiler and build tool", .subs = zig_subs };

const zig_subs: []const Cmd = &.{
    .{ .name = "build", .desc = "Build the project from build.zig", .opts = &.{
        .{ .names = &.{"--release"}, .desc = "Build in release mode" },
        .{ .names = &.{ "-p", "--prefix" }, .desc = "Where to install files", .takes_arg = true },
        .{ .names = &.{"--watch"}, .desc = "Rebuild when files change" },
        .{ .names = &.{"--summary"}, .desc = "Build summary: all, new, failures, none", .takes_arg = true },
        .{ .names = &.{"--fetch"}, .desc = "Fetch dependencies, then exit" },
        .{ .names = &.{ "-l", "--list-steps" }, .desc = "List the build steps" },
        .{ .names = &.{"--verbose"}, .desc = "Print the commands that run" },
        .{ .names = &.{"--search-prefix"}, .desc = "Extra folder to find libraries in", .takes_arg = true },
        .{ .names = &.{"--build-file"}, .desc = "Path to build.zig", .takes_arg = true },
        .{ .names = &.{"--cache-dir"}, .desc = "Local cache folder", .takes_arg = true },
        .{ .names = &.{"--global-cache-dir"}, .desc = "Global cache folder", .takes_arg = true },
        .{ .names = &.{ "-h", "--help" }, .desc = "Show help and project options" },
    } },
    .{ .name = "run", .desc = "Build a file and run it", .opts = zig_compile_opts },
    .{ .name = "test", .desc = "Run the tests in a file", .opts = &.{
        .{ .names = &.{"--test-filter"}, .desc = "Only tests whose name matches", .takes_arg = true },
        .{ .names = &.{"-O"}, .desc = "Mode: Debug, ReleaseSafe, ReleaseFast", .takes_arg = true },
        .{ .names = &.{"-target"}, .desc = "Target, like aarch64-macos", .takes_arg = true },
        .{ .names = &.{"-lc"}, .desc = "Link libc" },
        .{ .names = &.{"--test-no-exec"}, .desc = "Build the tests, do not run" },
        .{ .names = &.{"--dep"}, .desc = "Add a module dependency", .takes_arg = true },
        .{ .names = &.{"--name"}, .desc = "Name of the output", .takes_arg = true },
    } },
    .{ .name = "fmt", .desc = "Format Zig source files", .opts = &.{
        .{ .names = &.{"--check"}, .desc = "Only list files that need formatting" },
        .{ .names = &.{"--stdin"}, .desc = "Format code from stdin" },
        .{ .names = &.{"--ast-check"}, .desc = "Also check for simple errors" },
        .{ .names = &.{"--exclude"}, .desc = "Skip this file or folder", .takes_arg = true },
        .{ .names = &.{"--color"}, .desc = "Colors: auto, off, on", .takes_arg = true },
    } },
    .{ .name = "build-exe", .desc = "Build an executable from source", .opts = zig_compile_opts },
    .{ .name = "build-lib", .desc = "Build a library from source", .opts = zig_compile_opts },
    .{ .name = "build-obj", .desc = "Build an object file from source", .opts = zig_compile_opts },
    .{ .name = "init", .desc = "Start a new project in this folder" },
    .{ .name = "fetch", .desc = "Download a package to the cache", .opts = &.{
        .{ .names = &.{"--save"}, .desc = "Add the package to build.zig.zon" },
        .{ .names = &.{"--global-cache-dir"}, .desc = "Global cache folder", .takes_arg = true },
    } },
    .{ .name = "cc", .desc = "Use Zig as a C compiler" },
    .{ .name = "c++", .desc = "Use Zig as a C++ compiler" },
    .{ .name = "translate-c", .desc = "Turn C code into Zig code" },
    .{ .name = "test-obj", .desc = "Build tests into an object file" },
    .{ .name = "ast-check", .desc = "Look for simple errors in a file" },
    .{ .name = "reduce", .desc = "Shrink a bug report" },
    .{ .name = "ar", .desc = "Use Zig as an archiver" },
    .{ .name = "dlltool", .desc = "Use Zig as dlltool.exe" },
    .{ .name = "lib", .desc = "Use Zig as lib.exe" },
    .{ .name = "ranlib", .desc = "Use Zig as ranlib" },
    .{ .name = "objcopy", .desc = "Use Zig as objcopy" },
    .{ .name = "rc", .desc = "Use Zig as a Windows resource compiler" },
    .{ .name = "env", .desc = "Print lib path, std path and more" },
    .{ .name = "std", .desc = "Open the standard library docs" },
    .{ .name = "libc", .desc = "Show the native libc paths" },
    .{ .name = "targets", .desc = "List the available targets" },
    .{ .name = "version", .desc = "Show the Zig version" },
    .{ .name = "zen", .desc = "Print the Zen of Zig" },
    .{ .name = "help", .desc = "Show help" },
};

const zig_compile_opts: []const Opt = &.{
    .{ .names = &.{"-O"}, .desc = "Mode: Debug, ReleaseSafe, ReleaseFast", .takes_arg = true },
    .{ .names = &.{"-target"}, .desc = "Target, like aarch64-macos", .takes_arg = true },
    .{ .names = &.{"-lc"}, .desc = "Link libc" },
    .{ .names = &.{"--name"}, .desc = "Name of the output", .takes_arg = true },
    .{ .names = &.{"--dep"}, .desc = "Add a module dependency", .takes_arg = true },
    .{ .names = &.{"-fstrip"}, .desc = "Leave out debug symbols" },
    .{ .names = &.{"-fsingle-threaded"}, .desc = "Build for one thread only" },
    .{ .names = &.{"-static"}, .desc = "Link statically" },
    .{ .names = &.{"-dynamic"}, .desc = "Link dynamically" },
};
