const specs = @import("../specs.zig");
const Cmd = specs.Cmd;
const Opt = specs.Opt;

pub const launchctl: Cmd = .{ .name = "launchctl", .desc = "Manage macOS services", .subs = launchctl_subs };

pub const defaults: Cmd = .{ .name = "defaults", .desc = "Read and write macOS preferences", .subs = defaults_subs, .opts = &.{
    .{ .names = &.{"-currentHost"}, .desc = "Limit to this machine" },
    .{ .names = &.{"-host"}, .desc = "Limit to the given host", .takes_arg = true },
} };

pub const open: Cmd = .{ .name = "open", .desc = "Open files, folders, apps and URLs", .opts = &.{
    .{ .names = &.{"-a"}, .desc = "App to open with", .takes_arg = true },
    .{ .names = &.{"-b"}, .desc = "Bundle id of the app to open with", .takes_arg = true },
    .{ .names = &.{"-e"}, .desc = "Open with TextEdit" },
    .{ .names = &.{"-t"}, .desc = "Open with the default text editor" },
    .{ .names = &.{"-f"}, .desc = "Read stdin and open it in an editor" },
    .{ .names = &.{ "-R", "--reveal" }, .desc = "Show the file in Finder" },
    .{ .names = &.{ "-n", "--new" }, .desc = "Open a new copy of the app" },
    .{ .names = &.{ "-g", "--background" }, .desc = "Do not bring the app to the front" },
    .{ .names = &.{ "-W", "--wait-apps" }, .desc = "Wait until the app quits" },
    .{ .names = &.{ "-F", "--fresh" }, .desc = "Open the app without restoring windows" },
    .{ .names = &.{ "-j", "--hide" }, .desc = "Open the app hidden" },
    .{ .names = &.{ "-h", "--header" }, .desc = "Find and open a header file" },
    .{ .names = &.{"-s"}, .desc = "SDK to search for headers", .takes_arg = true },
    .{ .names = &.{ "-u", "--url" }, .desc = "Open this URL", .takes_arg = true },
    .{ .names = &.{"--args"}, .desc = "Pass the rest to the app" },
    .{ .names = &.{"--env"}, .desc = "Add an env var for the app", .takes_arg = true },
    .{ .names = &.{ "-i", "--stdin" }, .desc = "File to use as the app stdin", .takes_arg = true },
    .{ .names = &.{ "-o", "--stdout" }, .desc = "File to use as the app stdout", .takes_arg = true },
    .{ .names = &.{"--stderr"}, .desc = "File to use as the app stderr", .takes_arg = true },
} };

const launchctl_subs: []const Cmd = &.{
    .{ .name = "list", .desc = "List loaded services" },
    .{ .name = "load", .desc = "Load a service from a plist file", .opts = &.{
        .{ .names = &.{"-w"}, .desc = "Also turn the service on" },
        .{ .names = &.{"-F"}, .desc = "Load even if it is disabled" },
    } },
    .{ .name = "unload", .desc = "Unload a service", .opts = &.{
        .{ .names = &.{"-w"}, .desc = "Also turn the service off" },
    } },
    .{ .name = "start", .desc = "Start a loaded service" },
    .{ .name = "stop", .desc = "Stop a running service" },
    .{ .name = "bootstrap", .desc = "Load a service into a domain" },
    .{ .name = "bootout", .desc = "Remove a service from a domain" },
    .{ .name = "kickstart", .desc = "Start a service right now", .opts = &.{
        .{ .names = &.{"-k"}, .desc = "Kill it first if it is running" },
        .{ .names = &.{"-p"}, .desc = "Print the process id" },
    } },
    .{ .name = "enable", .desc = "Allow a service to run" },
    .{ .name = "disable", .desc = "Stop a service from running" },
    .{ .name = "print", .desc = "Show details of a domain or service" },
    .{ .name = "print-disabled", .desc = "List disabled services" },
    .{ .name = "print-cache", .desc = "Show the service cache" },
    .{ .name = "kill", .desc = "Send a signal to a service" },
    .{ .name = "blame", .desc = "Show why a service started" },
    .{ .name = "remove", .desc = "Unload a service by label" },
    .{ .name = "procinfo", .desc = "Show port info of a process" },
    .{ .name = "hostinfo", .desc = "Show the host special ports" },
    .{ .name = "getenv", .desc = "Print an env var of launchd" },
    .{ .name = "setenv", .desc = "Set an env var for launchd" },
    .{ .name = "unsetenv", .desc = "Remove an env var from launchd" },
    .{ .name = "limit", .desc = "Read or change resource limits" },
    .{ .name = "config", .desc = "Change launchd settings" },
    .{ .name = "reboot", .desc = "Restart the system" },
    .{ .name = "asuser", .desc = "Run a program as another user" },
    .{ .name = "bsexec", .desc = "Run a program in another bootstrap" },
    .{ .name = "submit", .desc = "Run a program as a job" },
    .{ .name = "plist", .desc = "Print the plist inside a binary" },
    .{ .name = "examine", .desc = "Run a debugger on launchd" },
    .{ .name = "debug", .desc = "Set up a service for debugging" },
    .{ .name = "attach", .desc = "Attach a debugger to a service" },
    .{ .name = "resolveport", .desc = "Find which endpoint a port is" },
    .{ .name = "managerpid", .desc = "Print the PID of the launchd in charge" },
    .{ .name = "manageruid", .desc = "Print the user id of the domain" },
    .{ .name = "managername", .desc = "Print the name of the domain" },
    .{ .name = "error", .desc = "Explain an error code" },
    .{ .name = "variant", .desc = "Print the launchd variant" },
    .{ .name = "version", .desc = "Show the launchd version" },
    .{ .name = "help", .desc = "Show help" },
};

const defaults_subs: []const Cmd = &.{
    .{ .name = "read", .desc = "Print preferences", .opts = defaults_app_opt },
    .{ .name = "write", .desc = "Set a preference", .opts = &.{
        .{ .names = &.{"-app"}, .desc = "Pick the domain by app name", .takes_arg = true },
        .{ .names = &.{"-string"}, .desc = "Value is text", .takes_arg = true },
        .{ .names = &.{"-bool"}, .desc = "Value is true or false", .takes_arg = true },
        .{ .names = &.{"-int"}, .desc = "Value is a whole number", .takes_arg = true },
        .{ .names = &.{"-float"}, .desc = "Value is a decimal number", .takes_arg = true },
        .{ .names = &.{"-array"}, .desc = "Value is a list", .takes_arg = true },
        .{ .names = &.{"-array-add"}, .desc = "Add items to a list", .takes_arg = true },
        .{ .names = &.{"-dict"}, .desc = "Value is key and value pairs", .takes_arg = true },
        .{ .names = &.{"-dict-add"}, .desc = "Add key and value pairs", .takes_arg = true },
        .{ .names = &.{"-data"}, .desc = "Value is hex bytes", .takes_arg = true },
        .{ .names = &.{"-date"}, .desc = "Value is a date", .takes_arg = true },
    } },
    .{ .name = "delete", .desc = "Remove a preference or a domain", .opts = defaults_app_opt },
    .{ .name = "domains", .desc = "List all domains" },
    .{ .name = "find", .desc = "Search all domains for a word" },
    .{ .name = "read-type", .desc = "Print the type of a preference", .opts = defaults_app_opt },
    .{ .name = "rename", .desc = "Rename a key", .opts = defaults_app_opt },
    .{ .name = "import", .desc = "Load a domain from a plist file" },
    .{ .name = "export", .desc = "Save a domain to a plist file" },
    .{ .name = "help", .desc = "Show help" },
};

const defaults_app_opt: []const Opt = &.{
    .{ .names = &.{"-app"}, .desc = "Pick the domain by app name", .takes_arg = true },
};
