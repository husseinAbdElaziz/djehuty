# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Djehuty is a shell assistant for zsh and bash, on macOS and Linux. zsh gets everything, bash gets a small plugin. The zsh plugin talks to a per-user daemon over a unix socket. bash has no sockets: it loads `src/live.zig`, a small library, for that. Without it, the plugin runs `djehuty record` and `djehuty fill`. Zig 0.17.1, no third-party packages.

## Commands

- Build: `zig build`. Add `-Dapple-helper=false` when Swift or the macOS 26 SDK is missing.
- Unit tests: `zig build test --summary all`. There is no filter to run one test.
- Format: `zig fmt build.zig src`.
- End to end: `zig build e2e`. Needs zsh and python3. It uses a temp HOME and its own daemon.
- Speed limits: `zig build bench -Doptimize=fast`.
- Releases: see "Releasing" in `docs/technical.md`.

## Done means

A code change is done when all three pass:

```sh
zig fmt --check build.zig src
zig build test --summary all
zig build -Dtarget=x86_64-windows --prefix zig-out/windows
```

The last one is needed because the unit tests don't compile all the Windows code.

Run e2e, bench or the Linux tests only when asked, or use `/linux-test`.

## Do not

- Never run `scripts/install-local.sh`. It stops the daemon the user works with every day and replaces `~/.local/bin/djehuty`. The user runs it.
- Do not read or change `~/.local/state/djehuty/`. To try a daemon, start one with a temp HOME and temp XDG dirs.
- Do not print lines from a real history file. They can hold secrets. Print totals only.
- Do not add a third-party package.

## Traps

- A new `name.test.zig` must be added to `src/tests.zig`. If not, it never runs and nothing fails.
- Tests live in a `name.test.zig` file next to the code, not inside the code file.
- The socket path is built in three places that must match: `Paths.init` in `src/paths.zig`, `_DJ_SOCK` in `shell/djehuty.zsh` and `_dj_live_start` in `shell/djehuty.bash`.
- `src/live/` runs inside the user's bash. No allocation, and never wait for the daemon there. On Linux no libc. What differs between the systems is in `sys_linux.zig` and `sys_mac.zig`.
- In `src/live/bash.zig` each function of bash must be `pub extern fn`. Else a missing one kills bash on a Mac.
- The plugins are embedded in the binary. Edit `shell/djehuty.zsh` or `shell/djehuty.bash`, then rebuild.
- `shell/djehuty.bash` must still parse in bash 3.2 (the one on a Mac), and must not use `return` at the top: with `eval` that would end the user's start file.
- A shell is zsh when `DJEHUTY_SHELL` is not set. The zsh plugin does not set it. Keep it so.
- Code that differs between macOS and Linux goes in `src/platform.zig`.
- Git calls from the daemon go through `src/daemon/safe_git.zig`.
- Text that goes to a cloud model or into stored history goes through `src/redact.zig`. When in doubt, redact.
- Text from the socket or from a model goes through `src/wire.zig` / `src/sanitize.zig`.
- API keys come from env vars or the macOS Keychain. Never from a file.
- Djehuty must work with no model at all. Linux starts with `provider: none`. Do not make a cloud provider the default.
- The release version comes from the git tag. The `0.1.0` in `build.zig` is only what a local build shows. Do not change it for a release.

## Docs

- `README.md` is for a normal user. Keep it short: one line for a new feature.
- Full details (settings, limits, how it works, numbers) go in `docs/technical.md`.
- A new doc file that the README links to must also be copied by `scripts/release.sh`.
- Docs and code comments use short sentences and simple words.

## Commits

`feat:` / `fix:` / `chore:`, then a lowercase subject. No scope.
