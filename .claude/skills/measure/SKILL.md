---
name: measure
description: How to measure Djehuty speed and suggestion quality the right way. Use before claiming that a change made the plugin or daemon faster or slower, or made suggestions better or worse, and when real screen text is needed for the docs.
---

Never use the installed `~/.local/bin/djehuty` or `~/.local/state/djehuty/`. They are in daily use.
History lines can hold secrets. Print totals only, never the lines.
Put every temp folder and build in the scratchpad.

Pick the part that fits the question.

## Plugin speed

Time it inside a real zsh line editor: `zsh/zpty`, plus a widget that loops and writes the time to a file.

Outside the line editor `POSTDISPLAY` and `region_highlight` are plain variables, so the numbers are wrong. A change that was 2x faster in the real editor looked slower outside it.

## Daemon speed on a real history

1. Build: `zig build -Doptimize=fast -p <scratchpad>/rel`
2. Start the daemon from that build with a clean env:
   `env -i HOME=<tmp> XDG_STATE_HOME=<tmp> XDG_CONFIG_HOME=<tmp> HISTFILE=~/.zsh_history`
   It only reads the history file.
3. Run `djehuty daemon bench` under the same env.
4. Stop it with `daemon stop` under the same env.

The shipped build is `-Doptimize=safe` (see `scripts/release.sh`). Run the check once with a safe build too.

## Before and after

- Old tree: `git archive HEAD | tar -x -C <scratchpad>/old`
- Copy the new `src/cli/daemon_cmd.zig` into it (it holds the benchmark), then build there.

## A change of a few microseconds

`zig build bench -Doptimize=fast` drifts by 5 to 10 us between runs.

- `git clone` the last commit to the scratchpad.
- Run the bench in turns, old then new, 3 or 4 rounds each.
- Compare the per-line rows, not one total.

The bench asks 16 fixed lines one after the other. A cache keyed on the line never hits there. So a search that is cheap in real typing can look costly in the bench, and the other way round.

## Suggestion quality

`zig build replay -- ~/.zsh_history 2500` prints numbers only: key presses saved.

For real use, not replay: ask the user to run `djehuty stats`. Do not read their state files.

## What the screen really shows

For docs, or to check a suggestion by eye:

1. Start a `zsh/zpty` shell with temp HOME and XDG dirs, a made-up `HISTFILE` and a made-up git project.
2. Set `suggest.ai: false` in the temp config.
3. Add a widget that writes `$BUFFER` + `$POSTDISPLAY` to a file.
4. Bind it to `^X^B`. Not to a key sequence that ends in `^D`: on an empty line zsh takes `^D` as end of input and the shell exits.

This finds bugs the unit tests miss.

## Testing the release script

`scripts/release.sh <version>` writes into `dist/` of the repo. Run it on an `rsync` copy of the tree in the scratchpad, so the user's `dist/` stays as it is.
