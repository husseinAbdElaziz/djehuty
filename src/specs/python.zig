const specs = @import("../specs.zig");
const Cmd = specs.Cmd;
const Opt = specs.Opt;

pub const python3: Cmd = .{ .name = "python3", .desc = "Run Python", .opts = python_opts };

pub const python: Cmd = .{ .name = "python", .desc = "Run Python", .opts = python_opts };

pub const pip: Cmd = .{ .name = "pip", .desc = "Python package installer", .subs = pip_subs, .opts = pip_opts };

pub const pip3: Cmd = .{ .name = "pip3", .desc = "Python package installer", .subs = pip_subs, .opts = pip_opts };

const python_opts: []const Opt = &.{
    .{ .names = &.{"-m"}, .desc = "Run a module as a script", .takes_arg = true },
    .{ .names = &.{"-c"}, .desc = "Run code from a string", .takes_arg = true },
    .{ .names = &.{"-i"}, .desc = "Open a prompt after the script ends" },
    .{ .names = &.{"-u"}, .desc = "Do not buffer stdout and stderr" },
    .{ .names = &.{"-B"}, .desc = "Do not write .pyc files" },
    .{ .names = &.{"-O"}, .desc = "Remove asserts" },
    .{ .names = &.{"-v"}, .desc = "Print each module as it loads" },
    .{ .names = &.{"-q"}, .desc = "Hide the version banner" },
    .{ .names = &.{"-E"}, .desc = "Ignore PYTHON* env vars" },
    .{ .names = &.{"-I"}, .desc = "Isolated mode" },
    .{ .names = &.{"-s"}, .desc = "Do not use the user site folder" },
    .{ .names = &.{"-S"}, .desc = "Do not import site at start" },
    .{ .names = &.{"-W"}, .desc = "Warning control, like error", .takes_arg = true },
    .{ .names = &.{"-X"}, .desc = "Set an implementation option", .takes_arg = true },
    .{ .names = &.{ "-V", "--version" }, .desc = "Show the Python version" },
    .{ .names = &.{ "-h", "--help" }, .desc = "Show help" },
};

const pip_opts: []const Opt = &.{
    .{ .names = &.{ "-V", "--version" }, .desc = "Show the pip version" },
    .{ .names = &.{ "-v", "--verbose" }, .desc = "Show more output" },
    .{ .names = &.{ "-q", "--quiet" }, .desc = "Show less output" },
    .{ .names = &.{"--no-cache-dir"}, .desc = "Do not use the cache" },
    .{ .names = &.{"--disable-pip-version-check"}, .desc = "Do not check for a newer pip" },
    .{ .names = &.{ "-h", "--help" }, .desc = "Show help" },
};

const pip_subs: []const Cmd = &.{
    .{ .name = "install", .desc = "Install packages", .opts = &.{
        .{ .names = &.{ "-r", "--requirement" }, .desc = "Install from a requirements file", .takes_arg = true },
        .{ .names = &.{ "-U", "--upgrade" }, .desc = "Upgrade to the newest version" },
        .{ .names = &.{ "-e", "--editable" }, .desc = "Install a project in editable mode", .takes_arg = true },
        .{ .names = &.{"--user"}, .desc = "Install into your user folder" },
        .{ .names = &.{ "-t", "--target" }, .desc = "Install into this folder", .takes_arg = true },
        .{ .names = &.{ "-c", "--constraint" }, .desc = "Limit versions with a file", .takes_arg = true },
        .{ .names = &.{"--no-deps"}, .desc = "Do not install dependencies" },
        .{ .names = &.{"--pre"}, .desc = "Allow pre-release versions" },
        .{ .names = &.{"--force-reinstall"}, .desc = "Reinstall even if up to date" },
        .{ .names = &.{"--no-cache-dir"}, .desc = "Do not use the cache" },
        .{ .names = &.{ "-i", "--index-url" }, .desc = "Package index to use", .takes_arg = true },
        .{ .names = &.{"--extra-index-url"}, .desc = "Extra package index to use", .takes_arg = true },
        .{ .names = &.{"--break-system-packages"}, .desc = "Allow changing a system Python" },
        .{ .names = &.{"--dry-run"}, .desc = "Show what would be installed" },
        .{ .names = &.{ "-q", "--quiet" }, .desc = "Show less output" },
    } },
    .{ .name = "uninstall", .desc = "Remove packages", .opts = &.{
        .{ .names = &.{ "-y", "--yes" }, .desc = "Do not ask to confirm" },
        .{ .names = &.{ "-r", "--requirement" }, .desc = "Remove all in a requirements file", .takes_arg = true },
    } },
    .{ .name = "list", .desc = "List installed packages", .opts = &.{
        .{ .names = &.{ "-o", "--outdated" }, .desc = "Only packages with newer versions" },
        .{ .names = &.{ "-u", "--uptodate" }, .desc = "Only packages that are current" },
        .{ .names = &.{ "-e", "--editable" }, .desc = "Only editable projects" },
        .{ .names = &.{"--format"}, .desc = "columns, freeze or json", .takes_arg = true },
        .{ .names = &.{"--user"}, .desc = "Only packages in your user folder" },
        .{ .names = &.{"--not-required"}, .desc = "Only packages nothing depends on" },
    } },
    .{ .name = "freeze", .desc = "Print packages in requirements format", .opts = &.{
        .{ .names = &.{ "-l", "--local" }, .desc = "Skip global packages in a virtualenv" },
        .{ .names = &.{"--user"}, .desc = "Only packages in your user folder" },
        .{ .names = &.{"--exclude-editable"}, .desc = "Skip editable projects" },
    } },
    .{ .name = "show", .desc = "Show info about a package", .opts = &.{
        .{ .names = &.{ "-f", "--files" }, .desc = "List the installed files" },
    } },
    .{ .name = "download", .desc = "Download packages without installing" },
    .{ .name = "check", .desc = "Check that dependencies fit together" },
    .{ .name = "config", .desc = "Manage pip settings", .subs = &.{
        .{ .name = "list", .desc = "Show all settings" },
        .{ .name = "get", .desc = "Print a setting" },
        .{ .name = "set", .desc = "Change a setting" },
        .{ .name = "unset", .desc = "Remove a setting" },
        .{ .name = "edit", .desc = "Open the config in your editor" },
        .{ .name = "debug", .desc = "Show where settings come from" },
    } },
    .{ .name = "cache", .desc = "Manage the pip cache", .subs = &.{
        .{ .name = "dir", .desc = "Print the cache folder" },
        .{ .name = "info", .desc = "Show cache size and counts" },
        .{ .name = "list", .desc = "List cached wheels" },
        .{ .name = "remove", .desc = "Remove wheels that match" },
        .{ .name = "purge", .desc = "Delete the whole cache" },
    } },
    .{ .name = "index", .desc = "Look up package versions", .subs = &.{
        .{ .name = "versions", .desc = "List all versions of a package" },
    } },
    .{ .name = "wheel", .desc = "Build wheels" },
    .{ .name = "hash", .desc = "Print the hash of a package file" },
    .{ .name = "inspect", .desc = "Print the environment as JSON" },
    .{ .name = "search", .desc = "Search PyPI" },
    .{ .name = "debug", .desc = "Show debug info" },
    .{ .name = "completion", .desc = "Print the shell completion script" },
    .{ .name = "help", .desc = "Show help" },
};
