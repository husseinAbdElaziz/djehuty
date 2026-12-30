const specs = @import("../specs.zig");
const Cmd = specs.Cmd;
const Opt = specs.Opt;

pub const cmd: Cmd = .{ .name = "claude", .desc = "Claude Code, an AI coding agent", .subs = claude_subs, .opts = &.{
    .{ .names = &.{ "-p", "--print" }, .desc = "Print the answer and exit" },
    .{ .names = &.{ "-c", "--continue" }, .desc = "Continue the last conversation in this folder" },
    .{ .names = &.{ "-r", "--resume" }, .desc = "Resume a conversation by id or name", .takes_arg = true },
    .{ .names = &.{"--model"}, .desc = "Model to use", .takes_arg = true },
    .{ .names = &.{"--permission-mode"}, .desc = "Permission mode for the session", .takes_arg = true },
    .{ .names = &.{"--dangerously-skip-permissions"}, .desc = "Skip all permission checks" },
    .{ .names = &.{"--add-dir"}, .desc = "More folders Claude can access", .takes_arg = true },
    .{ .names = &.{ "-w", "--worktree" }, .desc = "Make a git worktree for this session", .takes_arg = true },
    .{ .names = &.{"--effort"}, .desc = "Effort: low, medium, high, xhigh, max", .takes_arg = true },
    .{ .names = &.{ "-n", "--name" }, .desc = "Name for this session", .takes_arg = true },
    .{ .names = &.{"--output-format"}, .desc = "With --print: text, json or stream-json", .takes_arg = true },
    .{ .names = &.{"--input-format"}, .desc = "With --print: text or stream-json", .takes_arg = true },
    .{ .names = &.{"--system-prompt"}, .desc = "System prompt to use", .takes_arg = true },
    .{ .names = &.{"--append-system-prompt"}, .desc = "Add text to the end of the system prompt", .takes_arg = true },
    .{ .names = &.{ "--allowedTools", "--allowed-tools" }, .desc = "Tools to allow", .takes_arg = true },
    .{ .names = &.{ "--disallowedTools", "--disallowed-tools" }, .desc = "Tools to deny", .takes_arg = true },
    .{ .names = &.{"--tools"}, .desc = "Built-in tools to make available", .takes_arg = true },
    .{ .names = &.{"--mcp-config"}, .desc = "Load MCP servers from JSON files or strings", .takes_arg = true },
    .{ .names = &.{"--strict-mcp-config"}, .desc = "Only use MCP servers from --mcp-config" },
    .{ .names = &.{"--settings"}, .desc = "Settings file or JSON to load", .takes_arg = true },
    .{ .names = &.{"--setting-sources"}, .desc = "Sources to load: user, project, local", .takes_arg = true },
    .{ .names = &.{"--agent"}, .desc = "Agent for this session", .takes_arg = true },
    .{ .names = &.{"--agents"}, .desc = "JSON that defines custom agents", .takes_arg = true },
    .{ .names = &.{ "--bg", "--background" }, .desc = "Start the session in the background" },
    .{ .names = &.{"--fork-session"}, .desc = "Use a new session id when resuming" },
    .{ .names = &.{"--session-id"}, .desc = "Session id to use, a UUID", .takes_arg = true },
    .{ .names = &.{"--from-pr"}, .desc = "Resume a session linked to a PR", .takes_arg = true },
    .{ .names = &.{"--max-budget-usd"}, .desc = "With --print: max dollars to spend", .takes_arg = true },
    .{ .names = &.{"--json-schema"}, .desc = "With --print: JSON Schema for the output", .takes_arg = true },
    .{ .names = &.{"--fallback-model"}, .desc = "Models to use when the main one is busy", .takes_arg = true },
    .{ .names = &.{"--verbose"}, .desc = "Override the verbose setting" },
    .{ .names = &.{ "-d", "--debug" }, .desc = "Turn on debug mode", .takes_arg = true },
    .{ .names = &.{"--debug-file"}, .desc = "Write debug logs to this file", .takes_arg = true },
    .{ .names = &.{"--ide"}, .desc = "Connect to the IDE on startup" },
    .{ .names = &.{"--chrome"}, .desc = "Turn on Claude in Chrome" },
    .{ .names = &.{"--no-chrome"}, .desc = "Turn off Claude in Chrome" },
    .{ .names = &.{"--plugin-dir"}, .desc = "Load a plugin from a folder or .zip", .takes_arg = true },
    .{ .names = &.{"--plugin-url"}, .desc = "Load a plugin .zip from a URL", .takes_arg = true },
    .{ .names = &.{"--bare"}, .desc = "Minimal mode: no hooks, plugins or CLAUDE.md" },
    .{ .names = &.{"--safe-mode"}, .desc = "Start with all customizations off" },
    .{ .names = &.{"--restricted"}, .desc = "No tools that run commands or code" },
    .{ .names = &.{"--tmux"}, .desc = "Make a tmux session for the worktree" },
    .{ .names = &.{"--cloud"}, .desc = "Create or attach to a cloud session", .takes_arg = true },
    .{ .names = &.{"--environment"}, .desc = "Self-hosted environment for a new cloud session", .takes_arg = true },
    .{ .names = &.{"--teleport"}, .desc = "Resume a teleport session", .takes_arg = true },
    .{ .names = &.{"--remote-control"}, .desc = "Start a session with Remote Control on", .takes_arg = true },
    .{ .names = &.{"--remote-control-session-name-prefix"}, .desc = "Prefix for Remote Control session names", .takes_arg = true },
    .{ .names = &.{"--desktop"}, .desc = "Open in the Claude Desktop app" },
    .{ .names = &.{"--brief"}, .desc = "Turn on the SendUserMessage tool" },
    .{ .names = &.{"--betas"}, .desc = "Beta headers for API requests", .takes_arg = true },
    .{ .names = &.{"--file"}, .desc = "Files to download at startup", .takes_arg = true },
    .{ .names = &.{"--include-partial-messages"}, .desc = "Include partial message chunks" },
    .{ .names = &.{"--include-hook-events"}, .desc = "Include hook events in the output" },
    .{ .names = &.{"--replay-user-messages"}, .desc = "Send user messages from stdin back on stdout" },
    .{ .names = &.{"--forward-subagent-text"}, .desc = "Forward subagent text as messages" },
    .{ .names = &.{"--no-session-persistence"}, .desc = "Do not save the session to disk" },
    .{ .names = &.{"--disable-slash-commands"}, .desc = "Turn off all skills and commands" },
    .{ .names = &.{"--allow-dangerously-skip-permissions"}, .desc = "Let the session turn off permission checks" },
    .{ .names = &.{"--allow-account-switch"}, .desc = "Let another sign-in continue the session" },
    .{ .names = &.{"--autocompact"}, .desc = "Auto-compact window size", .takes_arg = true },
    .{ .names = &.{"--ax-screen-reader"}, .desc = "Output that works with screen readers" },
    .{ .names = &.{"--exclude-dynamic-system-prompt-sections"}, .desc = "Move per-machine parts out of the system prompt" },
    .{ .names = &.{"--permission-prompts"}, .desc = "Who answers permission prompts: host or none", .takes_arg = true },
    .{ .names = &.{"--prompt-suggestions"}, .desc = "Turn on prompt suggestions", .takes_arg = true },
    .{ .names = &.{"--system-prompt-snapshot"}, .desc = "Record the system prompt once: on or off", .takes_arg = true },
    .{ .names = &.{ "-v", "--version" }, .desc = "Show the version" },
    .{ .names = &.{ "-h", "--help" }, .desc = "Show help" },
} };

const claude_scope_opt: []const Opt = &.{
    .{ .names = &.{ "-s", "--scope" }, .desc = "Scope: local, user or project", .takes_arg = true },
};

const claude_mcp_subs: []const Cmd = &.{
    .{ .name = "add", .desc = "Add an MCP server", .opts = &.{
        .{ .names = &.{ "-t", "--transport" }, .desc = "Transport: stdio, sse or http", .takes_arg = true },
        .{ .names = &.{ "-s", "--scope" }, .desc = "Scope: local, user or project", .takes_arg = true },
        .{ .names = &.{ "-e", "--env" }, .desc = "Set env vars, KEY=value", .takes_arg = true },
        .{ .names = &.{ "-H", "--header" }, .desc = "Add a header for HTTP or SSE servers", .takes_arg = true },
        .{ .names = &.{"--client-id"}, .desc = "OAuth client id", .takes_arg = true },
        .{ .names = &.{"--client-secret"}, .desc = "Ask for the OAuth client secret" },
        .{ .names = &.{"--callback-port"}, .desc = "Fixed port for the OAuth callback", .takes_arg = true },
        .{ .names = &.{"--web"}, .desc = "Add it to claude.ai as a connector" },
    } },
    .{ .name = "list", .desc = "List the MCP servers" },
    .{ .name = "get", .desc = "Show details of an MCP server" },
    .{ .name = "remove", .desc = "Remove an MCP server", .opts = claude_scope_opt },
    .{ .name = "add-json", .desc = "Add an MCP server from a JSON string", .opts = &.{
        .{ .names = &.{ "-s", "--scope" }, .desc = "Scope: local, user or project", .takes_arg = true },
        .{ .names = &.{"--client-secret"}, .desc = "Ask for the OAuth client secret" },
    } },
    .{ .name = "add-from-claude-desktop", .desc = "Import MCP servers from Claude Desktop", .opts = claude_scope_opt },
    .{ .name = "login", .desc = "Log in to an MCP server", .opts = &.{
        .{ .names = &.{"--no-browser"}, .desc = "Print the URL, do not open a browser" },
    } },
    .{ .name = "logout", .desc = "Clear the saved login of an MCP server" },
    .{ .name = "serve", .desc = "Start the Claude Code MCP server", .opts = &.{
        .{ .names = &.{ "-d", "--debug" }, .desc = "Turn on debug mode" },
        .{ .names = &.{"--verbose"}, .desc = "Override the verbose setting" },
    } },
    .{ .name = "reset-project-choices", .desc = "Forget approved and rejected project servers" },
    .{ .name = "help", .desc = "Show help for a command" },
};

const claude_plugin_scope_opts: []const Opt = &.{
    .{ .names = &.{ "-s", "--scope" }, .desc = "Scope: user, project or local", .takes_arg = true },
    .{ .names = &.{"--json"}, .desc = "Print one result line as JSON" },
};

const claude_plugin_install_opts: []const Opt = &.{
    .{ .names = &.{ "-s", "--scope" }, .desc = "Scope: user, project or local", .takes_arg = true },
    .{ .names = &.{"--marketplace"}, .desc = "Marketplace to install from", .takes_arg = true },
    .{ .names = &.{"--config"}, .desc = "Set a plugin option, key=value", .takes_arg = true },
    .{ .names = &.{ "-y", "--yes" }, .desc = "Accept the shown command without asking" },
    .{ .names = &.{"--accept-command"}, .desc = "Accept the command with this sha256", .takes_arg = true },
    .{ .names = &.{"--json"}, .desc = "Print one result line as JSON" },
};

const claude_plugin_uninstall_opts: []const Opt = &.{
    .{ .names = &.{ "-s", "--scope" }, .desc = "Scope: user, project or local", .takes_arg = true },
    .{ .names = &.{"--keep-data"}, .desc = "Keep the saved data of the plugin" },
    .{ .names = &.{"--prune"}, .desc = "Also remove dependencies no longer needed" },
    .{ .names = &.{ "-y", "--yes" }, .desc = "Do not ask to confirm the prune" },
    .{ .names = &.{"--json"}, .desc = "Print one result line as JSON" },
};

const claude_plugin_init_opts: []const Opt = &.{
    .{ .names = &.{"--description"}, .desc = "Description for the manifest", .takes_arg = true },
    .{ .names = &.{"--with"}, .desc = "Also add skills, agents, hooks, mcp and more", .takes_arg = true },
    .{ .names = &.{"--author"}, .desc = "Author name", .takes_arg = true },
    .{ .names = &.{"--author-email"}, .desc = "Author email", .takes_arg = true },
    .{ .names = &.{ "-f", "--force" }, .desc = "Overwrite an existing plugin there" },
};

const claude_plugin_prune_opts: []const Opt = &.{
    .{ .names = &.{"--dry-run"}, .desc = "List what would be removed" },
    .{ .names = &.{ "-s", "--scope" }, .desc = "Scope: user, project or local", .takes_arg = true },
    .{ .names = &.{ "-y", "--yes" }, .desc = "Do not ask to confirm" },
};

const claude_marketplace_remove_opts: []const Opt = &.{
    .{ .names = &.{"--scope"}, .desc = "Only remove from: user, project or local", .takes_arg = true },
    .{ .names = &.{"--json"}, .desc = "Print one result line as JSON" },
};

const claude_plugin_subs: []const Cmd = &.{
    .{ .name = "install", .desc = "Install a plugin", .opts = claude_plugin_install_opts },
    .{ .name = "list", .desc = "List installed plugins", .opts = &.{
        .{ .names = &.{"--json"}, .desc = "Print JSON" },
        .{ .names = &.{"--available"}, .desc = "With --json: add plugins you can install" },
        .{ .names = &.{"--data-size"}, .desc = "With --json: measure saved plugin data", .takes_arg = true },
    } },
    .{ .name = "uninstall", .desc = "Remove an installed plugin", .opts = claude_plugin_uninstall_opts },
    .{ .name = "update", .desc = "Update a plugin to the latest version", .opts = &.{
        .{ .names = &.{ "-s", "--scope" }, .desc = "Scope: user, project, local or managed", .takes_arg = true },
        .{ .names = &.{ "-y", "--yes" }, .desc = "Accept the shown command without asking" },
        .{ .names = &.{"--accept-command"}, .desc = "Accept the command with this sha256", .takes_arg = true },
        .{ .names = &.{"--json"}, .desc = "Print one result line as JSON" },
    } },
    .{ .name = "enable", .desc = "Turn on a disabled plugin", .opts = claude_plugin_scope_opts },
    .{ .name = "disable", .desc = "Turn off a plugin", .opts = &.{
        .{ .names = &.{ "-a", "--all" }, .desc = "Turn off all enabled plugins" },
        .{ .names = &.{ "-s", "--scope" }, .desc = "Scope: user, project or local", .takes_arg = true },
        .{ .names = &.{"--json"}, .desc = "Print one result line as JSON" },
    } },
    .{ .name = "marketplace", .desc = "Manage plugin marketplaces", .subs = &.{
        .{ .name = "add", .desc = "Add a marketplace from a URL, path or repo", .opts = &.{
            .{ .names = &.{"--scope"}, .desc = "Where to save it: user, project or local", .takes_arg = true },
            .{ .names = &.{"--sparse"}, .desc = "Only check out these folders", .takes_arg = true },
            .{ .names = &.{"--claudeai"}, .desc = "Add a marketplace that claude.ai hosts for you" },
            .{ .names = &.{"--json"}, .desc = "Print one result line as JSON" },
        } },
        .{ .name = "list", .desc = "List the marketplaces", .opts = &.{
            .{ .names = &.{"--json"}, .desc = "Print JSON" },
        } },
        .{ .name = "update", .desc = "Update one marketplace or all", .opts = &.{
            .{ .names = &.{"--json"}, .desc = "Print one result line as JSON" },
        } },
        .{ .name = "remove", .desc = "Remove a marketplace", .opts = claude_marketplace_remove_opts },
        .{ .name = "rm", .desc = "Remove a marketplace", .opts = claude_marketplace_remove_opts },
        .{ .name = "help", .desc = "Show help for a command" },
    } },
    .{ .name = "validate", .desc = "Check a plugin or marketplace manifest", .opts = &.{
        .{ .names = &.{"--strict"}, .desc = "Treat warnings as errors" },
        .{ .names = &.{"--json"}, .desc = "Print the report as JSON" },
        .{ .names = &.{"--profile"}, .desc = "Also run the checks of this profile", .takes_arg = true },
    } },
    .{ .name = "details", .desc = "Show what a plugin has and its token cost" },
    .{ .name = "configure", .desc = "Show or set the options of a plugin", .opts = &.{
        .{ .names = &.{"--json"}, .desc = "Print JSON" },
        .{ .names = &.{"--values-stdin"}, .desc = "Read option values from stdin as JSON" },
    } },
    .{ .name = "init", .desc = "Create a new plugin", .opts = claude_plugin_init_opts },
    .{ .name = "eval", .desc = "Run the eval cases of a plugin", .subs = &.{
        .{ .name = "init", .desc = "Create an eval suite" },
    }, .opts = &.{
        .{ .names = &.{"--case"}, .desc = "Only cases whose name matches", .takes_arg = true },
        .{ .names = &.{"--tag"}, .desc = "Only cases with this tag", .takes_arg = true },
        .{ .names = &.{"--model"}, .desc = "Model for all cases", .takes_arg = true },
        .{ .names = &.{"--runs"}, .desc = "Runs per case", .takes_arg = true },
        .{ .names = &.{ "-j", "--concurrency" }, .desc = "Agent runs at once, 1 to 8", .takes_arg = true },
        .{ .names = &.{"--threshold"}, .desc = "Exit 1 if a score is below this", .takes_arg = true },
        .{ .names = &.{"--json"}, .desc = "Print the full result as JSON", .takes_arg = true },
        .{ .names = &.{"--report"}, .desc = "Write the HTML report to this path", .takes_arg = true },
        .{ .names = &.{"--output-dir"}, .desc = "Folder for the result file", .takes_arg = true },
        .{ .names = &.{"--eval-dir"}, .desc = "Folder that holds the eval cases", .takes_arg = true },
        .{ .names = &.{"--ablation"}, .desc = "Baseline run: none or with-without", .takes_arg = true },
        .{ .names = &.{"--judge-model"}, .desc = "Model for the LLM graders", .takes_arg = true },
        .{ .names = &.{"--max-cost-usd"}, .desc = "Stop when the cost goes over this", .takes_arg = true },
        .{ .names = &.{"--mocks"}, .desc = "MCP server mocks: record or off", .takes_arg = true },
        .{ .names = &.{"--allow-real-servers"}, .desc = "Start real MCP servers that have no mock" },
        .{ .names = &.{"--allow-tools"}, .desc = "Gated tools to allow", .takes_arg = true },
        .{ .names = &.{"--disallow-tools"}, .desc = "Built-in tools to keep from Claude", .takes_arg = true },
        .{ .names = &.{"--scaffold"}, .desc = "Run the scaffold script of each case" },
        .{ .names = &.{"--no-scaffold"}, .desc = "Skip the scaffold script" },
        .{ .names = &.{"--keep-temp"}, .desc = "Keep the scaffold folders" },
        .{ .names = &.{"--publish-report"}, .desc = "Publish the report to claude.ai" },
        .{ .names = &.{"--no-publish"}, .desc = "Keep the HTML report local" },
        .{ .names = &.{"--trust-plugin"}, .desc = "Skip the first-run trust question" },
        .{ .names = &.{"--verbose"}, .desc = "Log trace events to the debug log" },
    } },
    .{ .name = "prune", .desc = "Remove dependencies no longer needed", .opts = claude_plugin_prune_opts },
    .{ .name = "tag", .desc = "Create a git tag for a plugin release", .opts = &.{
        .{ .names = &.{"--push"}, .desc = "Push the tag after creating it" },
        .{ .names = &.{"--remote"}, .desc = "Remote to push to", .takes_arg = true },
        .{ .names = &.{ "-m", "--message" }, .desc = "Tag message", .takes_arg = true },
        .{ .names = &.{"--dry-run"}, .desc = "Print what would be tagged" },
        .{ .names = &.{ "-f", "--force" }, .desc = "Skip the dirty tree and existing tag checks" },
    } },
    .{ .name = "test", .desc = "Run the tests of a mod" },
    .{ .name = "restore-set-aside", .desc = "Give back options that were set aside", .opts = &.{
        .{ .names = &.{"--discard"}, .desc = "Delete them instead of restoring" },
    } },
    .{ .name = "help", .desc = "Show help for a command" },
    .{ .name = "i", .desc = "Install a plugin", .opts = claude_plugin_install_opts },
    .{ .name = "remove", .desc = "Remove an installed plugin", .opts = claude_plugin_uninstall_opts },
    .{ .name = "new", .desc = "Create a new plugin", .opts = claude_plugin_init_opts },
    .{ .name = "autoremove", .desc = "Remove dependencies no longer needed", .opts = claude_plugin_prune_opts },
};

const claude_subs: []const Cmd = &.{
    .{ .name = "mcp", .desc = "Set up and manage MCP servers", .subs = claude_mcp_subs },
    .{ .name = "plugin", .desc = "Manage plugins", .subs = claude_plugin_subs },
    .{ .name = "update", .desc = "Check for updates and install them" },
    .{ .name = "doctor", .desc = "Check that Claude Code is set up well" },
    .{ .name = "agents", .desc = "Manage background agents", .opts = &.{
        .{ .names = &.{"--json"}, .desc = "Print active sessions as JSON and exit" },
        .{ .names = &.{"--all"}, .desc = "With --json: add finished sessions too" },
        .{ .names = &.{"--cwd"}, .desc = "Only sessions started under this path", .takes_arg = true },
        .{ .names = &.{"--model"}, .desc = "Default model for new sessions", .takes_arg = true },
        .{ .names = &.{"--agent"}, .desc = "Default agent for new sessions", .takes_arg = true },
        .{ .names = &.{"--effort"}, .desc = "Default effort for new sessions", .takes_arg = true },
        .{ .names = &.{"--permission-mode"}, .desc = "Default permission mode for new sessions", .takes_arg = true },
        .{ .names = &.{"--add-dir"}, .desc = "One more folder Claude can access", .takes_arg = true },
        .{ .names = &.{"--mcp-config"}, .desc = "MCP server config for new sessions", .takes_arg = true },
        .{ .names = &.{"--strict-mcp-config"}, .desc = "Only use MCP servers from --mcp-config" },
        .{ .names = &.{"--plugin-dir"}, .desc = "Load plugins from this folder", .takes_arg = true },
        .{ .names = &.{"--settings"}, .desc = "Settings file or JSON to use", .takes_arg = true },
        .{ .names = &.{"--setting-sources"}, .desc = "Sources to load: user, project, local", .takes_arg = true },
        .{ .names = &.{"--restricted"}, .desc = "Start new sessions in restricted mode" },
        .{ .names = &.{"--dangerously-skip-permissions"}, .desc = "Same as --permission-mode bypassPermissions" },
        .{ .names = &.{"--allow-dangerously-skip-permissions"}, .desc = "Let new sessions turn off permission checks" },
    } },
    .{ .name = "auth", .desc = "Manage your login", .subs = &.{
        .{ .name = "login", .desc = "Sign in to your Anthropic account", .opts = &.{
            .{ .names = &.{"--claudeai"}, .desc = "Use a Claude subscription" },
            .{ .names = &.{"--console"}, .desc = "Use Anthropic Console, with API billing" },
            .{ .names = &.{"--sso"}, .desc = "Log in with SSO" },
            .{ .names = &.{"--email"}, .desc = "Fill in this email on the login page", .takes_arg = true },
        } },
        .{ .name = "status", .desc = "Show the login status", .opts = &.{
            .{ .names = &.{"--text"}, .desc = "Print plain text" },
            .{ .names = &.{"--json"}, .desc = "Print JSON" },
        } },
        .{ .name = "logout", .desc = "Log out of your Anthropic account" },
        .{ .name = "help", .desc = "Show help for a command" },
    } },
    .{ .name = "install", .desc = "Install the Claude Code native build", .opts = &.{
        .{ .names = &.{"--force"}, .desc = "Install even if already installed" },
    } },
    .{ .name = "attach", .desc = "Open a background session in this terminal" },
    .{ .name = "logs", .desc = "Print the last output of a background session" },
    .{ .name = "stop", .desc = "Stop a background session" },
    .{ .name = "rm", .desc = "Remove a background session and its worktree", .opts = &.{
        .{ .names = &.{"--discard-unpushed"}, .desc = "Also drop the unpushed commits", .takes_arg = true },
        .{ .names = &.{"--force-remove-worktree"}, .desc = "Delete the worktree folder anyway", .takes_arg = true },
    } },
    .{ .name = "respawn", .desc = "Restart a background session", .opts = &.{
        .{ .names = &.{"--all"}, .desc = "Restart all background sessions" },
    } },
    .{ .name = "auto-mode", .desc = "Show or reset the auto mode config", .subs = &.{
        .{ .name = "config", .desc = "Print the auto mode config in use" },
        .{ .name = "defaults", .desc = "Print the default auto mode rules", .opts = &.{
            .{ .names = &.{"--label"}, .desc = "Only rules whose label starts with this", .takes_arg = true },
        } },
        .{ .name = "critique", .desc = "Get AI feedback on your auto mode rules", .opts = &.{
            .{ .names = &.{"--model"}, .desc = "Model to use", .takes_arg = true },
        } },
        .{ .name = "reset", .desc = "Reset auto mode to its defaults", .opts = &.{
            .{ .names = &.{ "-y", "--yes" }, .desc = "Do not ask to confirm" },
        } },
        .{ .name = "help", .desc = "Show help for a command" },
    } },
    .{ .name = "ultrareview", .desc = "Run a multi-agent code review in the cloud", .opts = &.{
        .{ .names = &.{"--json"}, .desc = "Print the raw findings as JSON" },
        .{ .names = &.{"--post"}, .desc = "Post the findings to the PR" },
        .{ .names = &.{"--no-post"}, .desc = "Do not post the findings to the PR" },
        .{ .names = &.{"--timeout"}, .desc = "Max minutes to wait", .takes_arg = true },
        .{ .names = &.{"--trust-workspace"}, .desc = "Trust this folder for this run" },
    } },
    .{ .name = "import", .desc = "Import config from another AI coding agent", .opts = &.{
        .{ .names = &.{"--dry-run"}, .desc = "Show what would be imported" },
        .{ .names = &.{"--yes"}, .desc = "Skip the picker" },
    } },
    .{ .name = "purge", .desc = "Delete the Claude Code data of a project", .opts = &.{
        .{ .names = &.{"--dry-run"}, .desc = "List what would be deleted" },
        .{ .names = &.{"--all"}, .desc = "Delete the data of every project" },
        .{ .names = &.{ "-i", "--interactive" }, .desc = "Ask before each item" },
        .{ .names = &.{ "-y", "--yes" }, .desc = "Do not ask to confirm" },
    } },
    .{ .name = "setup-token", .desc = "Set up a long-lived login token" },
    .{ .name = "gateway", .desc = "Run the enterprise auth and telemetry gateway", .opts = &.{
        .{ .names = &.{"--config"}, .desc = "Path to the gateway YAML config", .takes_arg = true },
        .{ .names = &.{"--check"}, .desc = "Run these checks and exit", .takes_arg = true },
    } },
    .{ .name = "accept-program", .desc = "Let Claude Code run a moved or new program" },
    .{ .name = "plugins", .desc = "Manage plugins", .subs = claude_plugin_subs },
    .{ .name = "upgrade", .desc = "Check for updates and install them" },
    .{ .name = "kill", .desc = "Stop a background session" },
};
