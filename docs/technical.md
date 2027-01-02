# Djehuty reference

New to Djehuty? Start with the [README](../README.md).

On this page, "inline suggestion" is the grey text after the cursor, and "menu" is the list under it.

## Contents

- [How it works](#how-it-works)
- [What it suggests](#what-it-suggests)
- [Ranking](#ranking)
- [Commit messages](#commit-messages)
- [Branch names](#branch-names)
- [Project notes](#project-notes)
- [Command reference](#command-reference)
- [Configuration](#configuration)
- [AI providers](#ai-providers)
- [Privacy and security](#privacy-and-security)
- [Performance](#performance)
- [Installation](#installation)
- [Linux](#linux)
- [Windows](#windows)
- [bash](#bash)
- [Troubleshooting](#troubleshooting)
- [Uninstall](#uninstall)
- [Limitations](#limitations)
- [Development](#development)

## How it works

```
zsh, bash or PowerShell plugin
  --unix socket-->  djehuty daemon
                      -->  history + tool specs (about 0.1 ms)
                      -->  AI model, after you pause typing

djehuty ask / cmd / explain / chat
  -->  AI provider (Apple helper, HTTPS, or a local program)
```

There is one daemon per user. It starts by itself and keeps the history, the tool specs and the model session in memory. On macOS it talks to the Apple on-device model through `djehuty-apple`, a small Swift program.

The zsh plugin asks the daemon over a Unix socket on every key press, so no process has to start. bash has no sockets, so its plugin loads a small library that has one (see [bash](#bash)). If the library can't load, the plugin runs `djehuty record` after each command instead. Alt-G always runs `djehuty fill`.

Those two commands and Ctrl-G get their text through a pipe, so other users can't see it in `ps`.

When the daemon starts, it imports your zsh history file. If you use bash, it also imports the bash history file. That way you get suggestions from the first minute.

### Files

| Path | Content |
| --- | --- |
| `~/.config/djehuty/config.yaml` | Your settings |
| `~/.local/state/djehuty/history.tsv` | The commands Djehuty learned, each with its folder |
| `~/.local/state/djehuty/zsh.histfile` and `bash.histfile` | Where your zsh and bash history files are |
| `~/.local/state/djehuty/stats.tsv` | Usage counts, one line per day, without any commands |
| `~/.local/state/djehuty/specs/` | Subcommands and flags read from the man page or the help of your tools, one file per tool |
| `~/.local/state/djehuty/daemon.sock` | The socket between the shell and the daemon |
| `~/.local/state/djehuty/plugin.zsh` | The zsh plugin |
| `~/.local/state/djehuty/plugin.bash` | The bash plugin |
| `~/.local/state/djehuty/live.so` | The library for live suggestions in bash |
| `~/.local/state/djehuty/live.tries` | Counts how often bash tried to load the library, so a broken file isn't loaded forever |
| macOS Keychain | API keys (macOS only) |

`XDG_CONFIG_HOME` and `XDG_STATE_HOME` are respected. Windows has [other folders](#powershell).

## What it suggests

This is the same in zsh and bash. The few differences are listed under [bash](#bash).

| You type | You get |
| --- | --- |
| `git ch` | Inline `eckout`, and a menu: `checkout`, `cherry-pick`, ... |
| `git checkout `, `cd `, `cat src/`, `npm run ` | Branches, folders, files, scripts |
| `git checkout `, `git switch ` | Your branches first, then the ones that only the remote has. `git merge ` and `git rebase ` show those as `origin/name`. |
| `git push ` | Inline `origin`, then the name of the current branch |
| `git add ` | The files git reports as changed |
| `gco `, `gp ` or any other alias | The menu of the real command (`git checkout`, `git push`) |
| `ssh `, `make ` | Hosts from `~/.ssh/config`, targets from the `Makefile` |
| `curl https://api.` | The URLs you used before, one part at a time: the host, then each folder. It works after any tool, and stops before `?`. |
| `cd dje` | Also folders in other places that you use a lot |
| A tool without a spec, then a space | The words you typed there before |
| The same, when the tool has a man page | Also its flags. See [Learning from the help of a tool](#learning-from-the-help-of-a-tool). |
| The same, after you ran `mytool --help` once | Also its subcommands and flags |
| Nothing, right after a command | The command you usually run next, when Djehuty is sure enough |
| A line you ran before, with one word changed | The rest of that line. See [Reusing a line](#reusing-a-line). |
| `git commit -m "` | A subject line for your staged changes. See [Commit messages](#commit-messages). |
| `git checkout -b `, `git switch -c ` | A name for the new branch. See [Branch names](#branch-names). |
| `find files bigger than 1 GB`, then Ctrl-G | The line becomes a real command. You review it, then press Enter. |

### Tool specs

Subcommands and flags come from built-in specs for 35 tools:

`git`, `docker`, `docker-compose`, `kubectl`, `npm`, `pnpm`, `yarn`, `brew`, `cargo`, `zig`, `gh`, `go`, `make`, `ssh`, `curl`, `tar`, `terraform`, `aws`, `python`, `python3`, `pip`, `pip3`, `node`, `launchctl`, `defaults`, `open`, `claude`, `bun`, `bunx`, `npx`, `grep`, `ng`, `vault`, `glab`, `djehuty`.

For any other tool, Djehuty suggests files, folders, and the words you typed after it before.

### Learning from the help of a tool

For a tool without a built-in spec, Djehuty reads the flags from two places: the man page and the help text.

**The man page.** It works by itself. The first time you type a space after a tool, the daemon runs `/usr/bin/man` for it in the background. A moment later the flags are in the menu.

- Only `man` runs, never the tool itself, and only for a program in your `PATH`, so a typo starts nothing.
- It reads sections 1 and 8, the ones for programs, and gets the flags but no subcommands.
- An alias counts as the real command: with `alias ll='ls -l'`, `ll ` gets the flags of `ls`.
- It asks once per tool. A tool without a man page is asked again after the daemon restarts.
- This works in zsh and bash.

**The help text.** Run the help of a tool once, and Djehuty knows its subcommands and flags:

```sh
mytool --help          # the subcommands and flags of mytool
mytool add --help      # the flags of "mytool add"
```

Only `--help` counts. `-h` and `help` start nothing, because `du -h` and `tee help` do something else.

- After your help command ends without an error, the daemon runs the same line once more in the background, in the same folder, and reads the output. It gets 3 seconds.
- It does this once, and again only after the tool itself changed, like after an upgrade.
- It never repeats a line with `sudo`, a pipe, a path or quotes.
- It skips an alias or a shell function, because they can run another program.
- Only zsh starts this for now. bash shows what zsh learned.
- The rows from the help replace the ones from the man page.

For both:

- Some flags can be missing, because these texts have no fixed form. Files and the words you typed before stay in the menu.
- A tool with a built-in spec keeps that one.
- To forget a tool, delete its file in `~/.local/state/djehuty/specs/`.
- It doesn't work on Windows yet.
- Turn it off with `djehuty config set suggest.learn false`.

### The menu

Each row has an icon:

| Icon | Meaning |
| --- | --- |
| `$` | Program |
| `›` | Subcommand |
| `-` | Flag |
| `·` | File |
| `▸` | Folder |
| `*` | Git branch |
| `●` | Current git branch |
| `@` | Git remote, SSH host or the host of a URL |
| `▶` | Script (`npm run`, `make`) |
| `↺` | Line or word from your history |
| `↗` | Folder in another place |

The menu filters as you type and highlights the part you typed. Whole lines from your history are on top, then what you use most.

Tab inserts the row you selected with Down and Up. If you selected none, Tab completes the current word:

- `cla` becomes `claude `. It takes one word of the inline suggestion, or else the first row that fits.
- `git` becomes `git `. The word is already a command, so it only gets the space.
- After `git `, there is no word yet. Tab goes to the first row, and the next Tab inserts it.

When Djehuty has nothing for the word, or after Esc, Tab completes the way your shell always does. In PowerShell this also happens when no menu is open.

You can change what Tab does without a selected row:

```sh
djehuty config set suggest.tab suggest   # all of the inline suggestion, or the first row
djehuty config set suggest.tab shell     # always the completion of your shell
```

When no menu is open, Up and Down walk the history as always.

## Ranking

Every command in your history gets a weight, and the highest weight wins. The weight comes from:

- How recently and how often you ran it. A command from a minute ago counts most, but old habits still count a little.
- Where you ran it. A command you use in this folder or this git project ranks higher here.
- What you ran just before. After `git add .` you usually run `git commit`. Each open shell is tracked separately.

The inline suggestion stops where your past commands start to differ. If you switch between many branches, `git checkout ` doesn't guess one for you.

Djehuty also drops guesses that can't work here, like a folder or a branch that doesn't exist, or an `npm run` script that isn't in this `package.json`.

- A branch name must be a branch, a remote branch or a tag of this repository. This is checked after `checkout`, `switch`, `merge`, `rebase`, `pull`, `fetch` and `branch -d`.
- In a whole line from the history, every word of the first command is checked, so `cd gone && make` isn't suggested when `gone` isn't here.

The AI model comes last. Djehuty asks it only when your history and the specs have no answer, and only after you pause typing. [Commit messages](#commit-messages) are the exception: they always come from the model.

### Reusing a line

A new line is often an old line with one word changed:

```
~/my-app ❯ curl api.test/users/1 -H "Accept: text/plain"
~/my-app ❯ curl api.test/users/2 │-H "Accept: text/plain"
```

Djehuty then suggests the rest of the old line. It does this in two cases:

- You ran the old line just before. The new word must look like the old one, like `users/1` and `users/2`. A changed flag doesn't count.
- You ran the line many times with different words. After `kubectl logs api -n prod` and `kubectl logs web -n prod`, the line `kubectl logs db ` gets `-n prod`.

## Commit messages

Type `git commit -m "` and pause. A model on your machine reads the staged changes and suggests a subject line. Right arrow accepts it.

```
~/my-app ❯ git commit -m "│feat: add logout function"
```

It works with `-m`, `-am` and `--message`, with or without an opening quote. It also works with an alias like `gcmsg`, and after `git add . && `.

With `-a` the model also reads changed files that aren't staged. If the change is large it reads only a part, starting with the biggest changes.

If most recent subjects in the project look like `fix: text`, the new one follows that style. If you already typed the start of the message, the model continues from there.

The model starts early, for example right after `git add .`, so the message is often ready when you get to it. It's cached as long as the changes stay the same.

No message is suggested when:

- Nothing is staged, or the folder isn't a git repository.
- The line has `--amend`, a second `-m`, or a message without quotes.
- You use a cloud provider and didn't turn on `privacy.cloud_changes`. See [Cloud providers](#cloud-providers).

The model can't break out of the quotes. Djehuty adds the closing quote itself and removes `"`, `` ` ``, `$`, `\` and `!` from the answer.

To turn this off, run `djehuty config set suggest.ai false`. This turns off all suggestions from the model.

## Branch names

Type `git checkout -b ` or `git switch -c ` and pause. A model on your machine reads your changes, staged or not, and suggests a name.

```
~/my-app ❯ git checkout -b │fix/check-login-token
```

It also works with an alias like `gcb`. If you already typed the start, like `feature/`, the name continues from there.

The name comes from a commit subject for the same changes. It gets a type like `fix/` when the project's commits have types and its branches have names with a `/`.

No name is suggested when:

- Nothing changed, or the only changes are new files that git doesn't track yet.
- You use a cloud provider and didn't turn on `privacy.cloud_changes`.

## Project notes

Many projects have an `AGENTS.md` or `CLAUDE.md` with notes for AI tools. The model can read it too:

```sh
djehuty config set privacy.project_notes true
```

Then `djehuty cmd run the unit tests` can answer with the test command of your project.

- Djehuty looks in the current folder first, then in each folder above it, up to the top of the git project. The first file wins. In one folder `AGENTS.md` goes before `CLAUDE.md`.
- The model gets the first 4,000 bytes of the file, so put the commands first.
- For commit messages and branch names it gets only the section with "commit" in its heading, up to 1,000 bytes. The whole file made the messages worse.
- A link to a file outside the project isn't read.
- It's off by default. With a cloud provider the text goes to the cloud, after secrets are removed.
- In a project from someone else, the notes can tell the model to suggest a bad command. Djehuty never runs a suggestion by itself, so read it before you press Enter.

## Command reference

| Command | Description |
| --- | --- |
| `djehuty init` | Interactive setup (3 questions) |
| `djehuty init zsh` / `djehuty init bash` | Print the shell plugin. Used in the shell start file. |
| `djehuty ask <question>` | Answer a question. Piped input becomes part of the question. |
| `djehuty cmd <request>` | Turn plain English into a command. In the shell: Ctrl-G. |
| `djehuty explain` | Explain why the last command failed. In tmux and Rex it reads what the command printed from the screen. In other terminals pipe it in: `make 2>&1 \| djehuty explain`. `--rerun` runs the command again to read its output. |
| `djehuty chat` | Chat in the terminal |
| `djehuty config show \| get <key> \| set <key> <value> \| path` | Read and change the settings |
| `djehuty key set <provider> \| delete <provider> \| status` | Manage API keys in the macOS Keychain. On Linux only `status` applies. |
| `djehuty daemon start \| stop \| restart \| status` | Control the daemon |
| `djehuty doctor` | Check the setup. Shows what leaves this machine. |
| `djehuty stats [days]` | Show how much Djehuty typed for you. Default 7 days, up to 90. |
| `djehuty version` | Print the version |

## Configuration

### Config file

`~/.config/djehuty/config.yaml`. Every key is optional.

```sh
djehuty config show                      # all settings, with comments
djehuty config set suggest.next false    # change one
```

| Key | Default | Description |
| --- | --- | --- |
| `provider` | `apple` (Linux: `none`) | The AI provider: `apple`, `anthropic`, `openai`, `claude`, or a name you add. `none` turns AI off. |
| `suggest.enabled` | `true` | Inline suggestions and the menu. `false` turns both off. |
| `suggest.ai` | `true` | Ask the model when your history has no match. |
| `suggest.debounce_ms` | `350` | How long to wait after the last key before the model is asked. |
| `suggest.min_chars` | `4` | Don't ask the model for shorter lines. |
| `suggest.hints` | `true` | Show the menu. |
| `suggest.next` | `true` | On an empty line, suggest the command you usually run next. |
| `suggest.learn` | `true` | Read the flags of a tool from its man page, and its subcommands and flags from its help after you ran it once. See [Learning from the help of a tool](#learning-from-the-help-of-a-tool). |
| `suggest.tab` | `word` | Tab with no selected row. `word`: complete the current word. `suggest`: take all of the inline suggestion, or the first row. `shell`: the completion of your shell. |
| `privacy.redact` | `true` | Remove passwords, tokens and keys before a cloud request. |
| `privacy.cloud_suggestions` | `false` | Allow inline suggestions to use a cloud provider. |
| `privacy.cloud_changes` | `false` | Let a cloud provider read your git changes, for commit messages and branch names. Needs `privacy.cloud_suggestions` too. |
| `privacy.project_notes` | `false` | Give the model the `AGENTS.md` or `CLAUDE.md` of the project. See [Project notes](#project-notes). |
| `providers.<name>.kind` | | The API the server speaks: `apple`, `anthropic` or `openai`. Or `cli`: a local program answers. |
| `providers.<name>.base_url` | | The address of the server. |
| `providers.<name>.model` | | The model for `ask`, `chat`, `explain` and `cmd`. |
| `providers.<name>.fast_model` | | The model for inline suggestions. Empty means: use `model`. |
| `providers.<name>.api_key_env` | | The environment variable that holds the key. |
| `providers.<name>.effort` | `low` | Anthropic only: `low`, `medium`, `high`, `xhigh`, `max`. `none` leaves it out. |
| `providers.<name>.command` | | `cli` only: the command line to run. See [A program as the model](#a-program-as-the-model). |

### Environment variables

Set them before the Djehuty line in your shell start file.

For zsh:

| Variable | Default | Description |
| --- | --- | --- |
| `DJEHUTY_TRANSLATE_KEY` | `^G` | The key for natural language to command. |
| `DJEHUTY_MENU` | `1` | `0` turns the menu off. |
| `DJEHUTY_MENU_ROWS` | `8` | The number of rows in the menu. |
| `DJEHUTY_GHOST_STYLE` | `fg=8` | The style of the inline suggestion. |
| `DJEHUTY_MENU_BG` | `236` | Menu background. |
| `DJEHUTY_MENU_FG` | `252` | Menu text. |
| `DJEHUTY_MENU_DIM` | `245` | Descriptions. |
| `DJEHUTY_MENU_MATCH` | `222` | The part you typed. |
| `DJEHUTY_MENU_SELECTED_BG` | `61` | Background of the selected row. |
| `DJEHUTY_MENU_SELECTED_FG` | `255` | Text of the selected row. |

Colors are numbers from the 256-color table. If your terminal has fewer colors, zsh uses simple ones for the numbers it can't show.

For bash:

| Variable | Default | Description |
| --- | --- | --- |
| `DJEHUTY_SUGGEST_KEY` | `\eg` (Alt-G) | The key that inserts the best suggestion. |
| `DJEHUTY_TRANSLATE_KEY` | `\C-g` (Ctrl-G) | The key for natural language to command. |
| `DJEHUTY_LIVE` | `1` | `0` turns off suggestions while you type. Alt-G still works. |

bash also uses the menu and color variables of zsh above.

For both shells:

| Variable | Description |
| --- | --- |
| `DJEHUTY_SOCKET` | Another path for the socket. |
| `DJEHUTY_APPLE_HELPER` | Another path for the `djehuty-apple` program. |

## AI providers

The Apple on-device model is the default on macOS. Linux starts with `none`. To change it, run `djehuty init`, or:

```sh
djehuty config set provider anthropic
djehuty key set anthropic          # macOS: paste the key, it goes to the Keychain
```

| Provider | Needs | Default model |
| --- | --- | --- |
| `apple` | Apple Intelligence turned on | The on-device model |
| `anthropic` | API key (`ANTHROPIC_API_KEY` or Keychain) | `claude-opus-5-6`, and `claude-haiku-5-5` for inline suggestions |
| `openai` | API key (`OPENAI_API_KEY` or Keychain) | `gpt-5-mini` |
| `claude` | The Claude Code CLI, logged in. No API key. | Haiku |
| `none` | Nothing | No model: AI is off |
| Your own | A server with the OpenAI API, or a program | You choose |

An environment variable wins over the Keychain. [Linux](#linux) and [Windows](#windows) have only the variable.

Suggestions from your history and the menu work without a model. Ctrl-G, `ask`, `explain`, `chat` and commit messages need one.

### A local server

Any server that speaks the OpenAI API works, for example LM Studio, Ollama or llama.cpp:

```sh
djehuty config set providers.lmstudio.base_url http://localhost:1234/v1
djehuty config set providers.lmstudio.model qwen2.5-coder-7b-instruct
djehuty config set provider lmstudio
```

### A program as the model

Djehuty can ask a local program instead of a server. The program does its own login, so Djehuty doesn't need an API key.

The `claude` provider is built in, for users of Claude Code:

```sh
djehuty config set provider claude
```

It runs this command for each question:

```sh
claude -p --tools "" --no-session-persistence --model haiku --safe-mode
```

With `--tools ""` the program can only answer. It can't read files or run commands. `--safe-mode` skips your `CLAUDE.md`, hooks, plugins and MCP servers, and makes it start faster. An answer takes about 2 seconds.

To use another model, or another program:

```sh
djehuty config set providers.claude.command 'claude -p --tools "" --no-session-persistence --model sonnet --safe-mode'

djehuty config set providers.mine.kind cli
djehuty config set providers.mine.command 'my-program --some-flag'
djehuty config set provider mine
```

Your program gets one text on standard input: the instructions, then your question. What it prints on standard output is the answer, and standard error is ignored. It must exit with code 0. The command runs with `/bin/sh -c`, so quotes and pipes work.

Djehuty can't know where a program sends the text, so it follows the rules for [cloud providers](#cloud-providers).

## Privacy and security

### Defaults

With the default settings nothing leaves your machine. There is no account and no telemetry. On macOS the model runs on the device, and on Linux there is no model until you pick one.

`djehuty doctor` lists what leaves your machine with your current settings. `djehuty stats` stores only numbers.

### Cloud providers

- A cloud provider gets only what you send with Ctrl-G, `djehuty cmd`, `ask`, `explain` or `chat`. Everything else you type stays on your machine.
- With `privacy.cloud_suggestions` on, it also gets what you type, the folder path and your last 5 commands.
- With `privacy.cloud_changes` on too, it gets your git changes when you write a commit message or name a new branch: up to 24,000 bytes, with the file names. Files like `.env`, `*.pem` and `id_rsa` are sent by name only, also with `privacy.redact` off. Nothing is sent early, like right after `git add .`.
- Without it, a cloud model never gets your file names or your changes.
- It never gets the name of the current branch. With `djehuty cmd` and Ctrl-G it doesn't get the folder either.
- When you pick a cloud provider, `djehuty init` and `djehuty config set provider` tell you what is off, and how to turn it on.
- With `privacy.project_notes` on, it also gets the text of your `AGENTS.md` or `CLAUDE.md`.
- In tmux and Rex, `explain` also sends what the failed command printed, up to 6,000 bytes from the end. With a two-line prompt, the top line can be sent too when it changed, for example after a `cd`.
- Before a request, passwords, tokens, keys and `user:password@` URLs are replaced with `[REDACTED]`. It can miss some, so don't paste secrets on purpose.
- API keys are kept in the macOS Keychain and are never written to a file or passed as a command argument. On Linux and Windows they come from an environment variable.
- When you change the config file, the new settings apply within a second or two.

### Local servers and programs

- A [program as the model](#a-program-as-the-model), like `claude`, counts as a cloud provider.
- A server on `localhost` is treated as local. If that server forwards to a cloud, your text goes there too.
- Secrets are redacted for a local server too. Only the Apple model receives the text unchanged.
- A stored API key isn't sent over plain `http://`, unless you set `api_key_env` for that provider yourself.
- A local model is also told the git branch, up to 30 file names of the folder, and your changes while you write a commit message or name a new branch.

### Untrusted repositories

This is about folders you didn't create, like a clone or an unpacked archive.

- Djehuty runs `git status`, `git diff` and `git log` while you type. Git settings in a repository can name programs to run. Djehuty disables those (`core.fsmonitor`, hooks, signature checks) and doesn't go into submodules.
- Djehuty can't disable a git filter. So it doesn't run git at all when the config of the repository has a `[filter ...]` or `[include ...]` section (git-lfs per repository, git-crypt). You then get no changed files in the menu and no commit message.
- A `.git` folder that belongs to another user is ignored.
- On Windows, the same happens when that config names a network share, like `//server/share`, because Windows would log in to that server by itself.
- A name is never suggested in a way that changes the command: a file named `-rf` is suggested as `./-rf`, and a branch named `--hard` isn't suggested.
- Text typed into `vared` or `read` is never sent to the daemon.

### Stored data

- Commands that contain a secret, and commands that start with a space, aren't stored.
- Each command is saved with its folder, so Djehuty knows what you run where. The file stays on your machine.
- The socket, the history and the config are readable only by you.
- Control bytes and invisible letters are removed from model output, so it can't send escape codes to your terminal or hide text from you.

## Performance

Measured on an Apple Silicon Mac.

| Step | Result |
| --- | --- |
| One suggestion, with 20,000 commands in history | About 0.08 ms average, 0.2 ms p99 |
| The shell draws an answer with a 40-row menu | About 0.6 ms |
| Loading the plugin in a new shell | About 4 ms |

`zig build bench -Doptimize=fast` checks these numbers. It fails when p99 exceeds 10 ms, or the plugin load exceeds 5 ms. CI doesn't run it, because the Intel Mac there is too slow for the load limit. Run it on your Mac before a release.

`PATH` and `git status` are read in the background. The model is asked only after you pause typing for 350 ms, and nothing else waits for it.

A commit message takes the on-device model about 0.5 to 1.5 seconds. It starts early, so you usually don't wait for it.

### Typing saved

`zig build replay -- ~/.zsh_history` replays your own history. It types your last commands letter by letter, accepts the inline suggestion when it is right, and counts the key presses. It prints only numbers, so your commands stay private.

In one test on a long history: 48% fewer key presses with Right arrow only, 53% with Alt-F too.

`djehuty stats` shows how it went in your own shell. The numbers here are an example:

```
Last 7 days

  commands you ran       412
  letters in them      11840
  typed for you         5010  (42%)

  from                   shown   taken  letters
  your history             301     214     3900
  old line, new word        12       9      310
  next command              80      51      290
  row of the list            -      90      300
  model                     25      11      210
```

| Column | Meaning |
| --- | --- |
| shown | Commands where a suggestion from that source was on screen |
| taken | How often you accepted some of it |
| letters | Letters you didn't have to type |

Data older than 90 days is removed.

## Installation

### Homebrew

On macOS 26 or newer, and on Linux:

```sh
brew install husseinAbdElaziz/tap/djehuty
djehuty init
```

Update with `brew upgrade djehuty`, then `djehuty daemon restart`.

### Install script

```sh
curl -fsSL https://raw.githubusercontent.com/husseinAbdElaziz/djehuty/main/scripts/install.sh | sh
```

It installs the latest release into `~/.local/bin`, on Linux and macOS 26 or newer. It needs no `sudo`. Then it starts `djehuty init`. Run it again to update.

`djehuty init` sets up your login shell, zsh or bash. When your shell can't find `djehuty`, it also adds the folder to your `PATH`. Without a terminal (CI, a Dockerfile) the script only installs, and you run `djehuty init` later.

To install somewhere else, set `PREFIX`. The programs go into its `bin` folder:

```sh
curl -fsSL https://raw.githubusercontent.com/husseinAbdElaziz/djehuty/main/scripts/install.sh | PREFIX=/some/dir sh
```

### Prebuilt binaries

Take the newest version number from the [releases page](https://github.com/husseinAbdElaziz/djehuty/releases).

On macOS there's one archive for Apple Silicon and Intel. Download it with `curl`, because macOS can block a program that came from a browser.

```sh
V=0.1.0
curl -LO https://github.com/husseinAbdElaziz/djehuty/releases/download/v$V/djehuty-$V-macos-universal.tar.gz
tar -xzf djehuty-$V-macos-universal.tar.gz
mkdir -p ~/.local/bin
cp djehuty-$V-macos-universal/djehuty djehuty-$V-macos-universal/djehuty-apple ~/.local/bin/
djehuty init
```

On Linux it's one static binary without dependencies. On ARM use `A=aarch64`.

```sh
V=0.1.0
A=x86_64
curl -LO https://github.com/husseinAbdElaziz/djehuty/releases/download/v$V/djehuty-$V-linux-$A.tar.gz
tar -xzf djehuty-$V-linux-$A.tar.gz
mkdir -p ~/.local/bin
cp djehuty-$V-linux-$A/djehuty ~/.local/bin/
djehuty init
```

On Windows, take `djehuty-<version>-windows-x86_64.zip` (or `-aarch64.zip` for ARM), put `djehuty.exe` in a folder of your choice and run `.\djehuty init` there.

### From source

Requirements:

- [Zig](https://ziglang.org/download/) 0.17.1. On macOS: `brew install zig`.
- On macOS, the Xcode command line tools: `xcode-select --install`.

```sh
git clone https://github.com/husseinAbdElaziz/djehuty.git
cd djehuty
scripts/install-local.sh
djehuty init
```

This takes about a minute and installs into `~/.local/bin`. If the script says that `~/.local/bin` isn't on your `PATH`, add the line it prints to your shell start file and open a new terminal.

On Windows you need Zig and Git. Run this in the `djehuty` folder:

```powershell
winget install zig.zig --version 0.17.1
powershell -ExecutionPolicy Bypass -File scripts\install-local.ps1
```

It installs into the same folder as the [install script](#windows), and sets up your `PATH` and PowerShell too. A build for Windows downloads PowerShell 7.4.0 into `.zig-cache` the first time (up to 110 MB), because it compiles the C# part of the plugin.

| Option | How |
| --- | --- |
| Build by hand | `zig build -Doptimize=safe --prefix ~/.local`, then `djehuty init` |
| Without the Apple model (older macOS, or no Swift) | Add `-Dapple-helper=false`. The install script does this automatically when needed. |
| Another install folder | `PREFIX=/some/dir scripts/install-local.sh` |

## Linux

Djehuty runs on x86_64 and aarch64.

The Apple model needs a Mac, so Linux starts with `provider: none`. Inline suggestions and the menu work right away. To add AI, run `djehuty init` and pick Anthropic, OpenAI, a local server (LM Studio, Ollama, llama.cpp) or the Claude Code CLI.

There is also no Keychain, so Djehuty stores no API key and reads it from an environment variable. Add it to `~/.zshenv` (bash: `~/.bashrc`) to keep it:

```sh
export ANTHROPIC_API_KEY=<your key>
```

`djehuty key status` shows where each key comes from. `djehuty key set` and `djehuty key delete` work only on macOS.

Tested on Debian 13 with zsh 5.9 and bash 5.2.

## Windows

Djehuty works in PowerShell 7.4 or newer, on Windows 10 and 11 (x86_64 and ARM64). It's new, so please [open an issue](https://github.com/husseinAbdElaziz/djehuty/issues) if something breaks.

Install it from any PowerShell window:

```powershell
irm https://raw.githubusercontent.com/husseinAbdElaziz/djehuty/main/scripts/install.ps1 | iex
```

Windows comes with PowerShell 5.1, which can't show suggestions from a plugin. The script checks this first. If you don't have 7.4 or newer, it asks to install it with `winget`. The old one stays. To open the new one, type `pwsh`.

This puts `djehuty.exe` in `%LOCALAPPDATA%\Programs\djehuty` and adds that folder to your `PATH`. `djehuty init` adds a line to your `$PROFILE`. To set it up by hand, add this at the end of that file:

```powershell
djehuty init powershell | Out-String | Invoke-Expression
```

As on Linux there's no Apple model and no Keychain. Djehuty starts with `provider: none` and reads API keys from environment variables. Add yours to `$PROFILE`, before the Djehuty line:

```powershell
$env:ANTHROPIC_API_KEY = '<your key>'
```

### PowerShell

The inline suggestion, the menu and the [keys](../README.md#key-bindings) are the same as in zsh. The `DJEHUTY_MENU` variables [work here too](#environment-variables). Set them before the Djehuty line:

```powershell
$env:DJEHUTY_MENU_ROWS = 5
```

Set `DJEHUTY_TRANSLATE_KEY` to use another key than Ctrl-G. It takes the names of PSReadLine, like `Ctrl+k`.

PSReadLine, the line editor of PowerShell, draws the inline suggestion. To change its color:

```powershell
Set-PSReadLineOption -Colors @{ InlinePrediction = '#8a8a8a' }
```

F2 switches to PSReadLine's own list and back. To always use that list, add `Set-PSReadLineOption -PredictionViewStyle ListView`.

PSReadLine has no place for a menu like ours, so Djehuty hooks into a private part of it. If a new PSReadLine changes that part, the menu is gone until we fix it, and the inline suggestion and F2 still work. `djehuty doctor` tells you.

PSReadLine can also suggest lines from its own history. Djehuty turns that off, because it imports the same history.

A few things work differently from zsh:

- Suggestions change only when you press a key. An answer from the model comes later, so you see it at the next key press.
- There's no suggestion on an empty line.
- cmd and Git Bash aren't supported.

The files are in other folders too:

| Path | Content |
| --- | --- |
| `%APPDATA%\djehuty\config.yaml` | Your settings |
| `%LOCALAPPDATA%\djehuty\` | History, stats, the socket and the plugin, with the same names as in [Files](#files) |
| `%LOCALAPPDATA%\djehuty\plugin.ps1` | The PowerShell plugin |
| `%LOCALAPPDATA%\djehuty\predictor-*.dll` | The part of the plugin that talks to the daemon. It comes from inside `djehuty.exe`. |

### WSL

The Linux version should also run in [WSL](https://learn.microsoft.com/windows/wsl/install), but it isn't tested there yet. Install it in your Linux terminal as described in [Install script](#install-script). Everything in [Linux](#linux) applies there too. It has its own history, and doesn't share it with PowerShell.

## bash

bash has the same features and keys as zsh, and both share one history. It also has Alt-G, which inserts the best suggestion.

Set it up with `djehuty init`. Or add this as the last line of `~/.bashrc` (on macOS: `~/.bash_profile`):

```sh
eval "$(djehuty init bash)"
```

To change a key, see [Environment variables](#environment-variables).

Good to know:

- You need bash 4.4 or newer. In the bash 3.2 that comes with macOS the plugin does nothing, and `djehuty init` stops and tells you. On a Mac, run `brew install bash`, then `SHELL="$(brew --prefix)/bin/bash" djehuty init`, because the setup checks your login shell.
- Alt-G uses your history and the tool specs. It doesn't ask the AI model, and it works only when the cursor is at the end of the line. For AI, use Ctrl-G.
- ble.sh has its own line editor, so only Alt-G and Ctrl-G work with it.
- Djehuty learns only what bash keeps in its history. With common settings, bash skips lines that start with a space and commands repeated twice in a row.
- Keep the Djehuty line last. If a later line sets `PROMPT_COMMAND` or `PS0`, Djehuty stops learning.
- Alt-G isn't bound in vi mode. Pick another key with `DJEHUTY_SUGGEST_KEY`.

### Live suggestions in bash

bash can't draw while you type, so Djehuty loads a small library into it with `enable -f`. The library comes inside the `djehuty` program and is copied to `~/.local/state/djehuty/live.so`.

It runs inside your shell, so it's careful:

- It hooks into one place, where bash waits for the next key. Your own key bindings stay as they are.
- It never waits for the daemon. If the daemon is slow or gone, bash works as if Djehuty wasn't there.
- It's active only at the prompt. `read -e`, passwords and running programs don't go through it.
- If it hits a bug, it prints one line and stops the suggestions in that shell. The shell keeps running.
- If bash can't load it, Alt-G still works. After two starts that never came back, it isn't loaded again until the file changes.
- It's loaded only when the file belongs to you.

To turn it off, put `export DJEHUTY_LIVE=0` before the Djehuty line.

## Troubleshooting

Run `djehuty doctor` first, it tells you what is wrong.

| Problem | Fix |
| --- | --- |
| No suggestions | `djehuty doctor`, then `djehuty daemon restart` |
| macOS: no folders or branches in the menu in one folder, like `~/Desktop` | It fixes itself in zsh, see [File permissions on macOS](#file-permissions-on-macos). In bash, run `djehuty daemon restart` in that terminal. |
| `djehuty: needs zsh 5.9 or newer` | Your zsh is too old, so the plugin isn't loaded. Update zsh, or use [bash](#bash). |
| Nothing happens in bash | `bash --version` must report 4.4 or newer. See [bash](#bash). |
| Nothing happens in PowerShell | Run `djehuty doctor` in that window. The `window` line tells you why. In the old PowerShell 5.1, type `pwsh` first. |
| bash: Alt-G works, but nothing shows while you type | Your home folder may not allow programs (`noexec`). Or an old try failed: `rm ~/.local/state/djehuty/live.tries`, then open a new terminal. |
| bash: a problem with live suggestions | `export DJEHUTY_LIVE=0` before the Djehuty line |
| "the model isn't available" | Turn on Apple Intelligence in System Settings, or pick another provider |
| `↺: command not found`, or zsh-autosuggestions stopped working | See [zsh-autosuggestions](#zsh-autosuggestions) |
| Ctrl-G is already in use | `export DJEHUTY_TRANSLATE_KEY='^X^G'` before the Djehuty line |
| Tab or the arrow keys misbehave with another plugin (fzf-tab, ...) | Put the Djehuty line last in `~/.zshrc` |
| You don't want the menu | `export DJEHUTY_MENU=0` before the Djehuty line, or `djehuty config set suggest.hints false` |
| You don't want a suggestion on an empty line | `djehuty config set suggest.next false` |
| The inline suggestion is hard to see | `export DJEHUTY_GHOST_STYLE='fg=244'` |
| Menu colors | See [Environment variables](#environment-variables) |

### zsh-autosuggestions

Both tools write after the cursor, so only one can run. Djehuty turns zsh-autosuggestions off in your shell and doesn't change your `.zshrc`. `djehuty init` and `djehuty doctor` warn you when they find it. Some Linux systems load it by default.

Djehuty 0.7.1 and older don't turn it off. The Right arrow then puts the whole menu on the line, and Enter gives errors like `↺: command not found`. To fix it, [update Djehuty](../README.md#updating-and-uninstalling), run `djehuty daemon restart` and open a new terminal.

You can also remove zsh-autosuggestions from `~/.zshrc`. Delete the lines that load it, or take its name out of your plugin list.

### File permissions on macOS

macOS decides per app which folders it may read, like Desktop, Documents and Downloads. The daemon gets the permissions of the app that started it, so a daemon started from the terminal of your editor can fail to read a folder that your normal terminal can. Then the menu has no folders and no branches there.

The zsh plugin fixes this by itself. The daemon tells the shell which folder macOS refused. If the shell can open that folder, it restarts the daemon, and the new one gets the permissions of this terminal.

There is at most one restart a minute, and for about 2 seconds after it you get no suggestions.

## Uninstall

1. On macOS, delete the stored keys: `djehuty key delete <provider>`.
2. Stop the daemon: `djehuty daemon stop`. Then remove the programs:
   - Homebrew: `brew uninstall djehuty`
   - Install script or prebuilt binary: `rm ~/.local/bin/djehuty*`
   - From source: `scripts/install-local.sh --uninstall`
3. Delete the Djehuty line from your shell start file: `~/.zshrc`, `~/.bashrc` or `~/.bash_profile`.
4. Delete `~/.config/djehuty` and `~/.local/state/djehuty`.

On Windows, stop the daemon, delete the Djehuty lines from `$PROFILE`, and close PowerShell. Then delete `djehuty` in `%LOCALAPPDATA%\Programs`, `%LOCALAPPDATA%` and `%APPDATA%`, and take the `Programs\djehuty` folder out of your `PATH`. If you have the source, `scripts\install-local.ps1 -Uninstall` removes the program and the `PATH` entry.

## Limitations

- Only zsh 5.9 or newer, [bash](#bash) 4.4 or newer and [PowerShell](#powershell) 7.4 or newer (on Windows) are supported.
- The Apple on-device model needs macOS 26 or newer.
- The shell draws the menu under the cursor line. It isn't a floating window.
- Only 35 tools have built-in subcommands and flags. The others need a man page or their help, see [Learning from the help of a tool](#learning-from-the-help-of-a-tool). This doesn't work on Windows yet.
- A commit message from the model is one subject line.
- `explain` reads the output of a failed command from the screen only in tmux and Rex. In other terminals pipe it in, or use `--rerun`.

## Development

Djehuty is written in [Zig](https://ziglang.org) 0.17.1 and has no third-party dependencies.

| Path | Content |
| --- | --- |
| `src/cli/` | One file per group of commands (`ask`, `config`, `doctor`, ...) |
| `src/daemon/` | The daemon: suggestions, history on disk, git status |
| `src/menu/` | The menu: one file per kind of row (files, git, ...) |
| `src/menu.zig` | `name_sources` is the list of places that know names of a project: branches, scripts, hosts, targets. A new one is two functions and one line there. |
| `src/llm/` | The AI providers and the HTTP code they share |
| `src/history/`, `src/redact/`, `src/config/` | The parts of the file with the same name |
| `src/specs/` | Completion data, one file per tool |
| `src/tests.zig` | The list of files with unit tests. The tests are at the end of each code file. A test fails when a file with tests is missing from the list. |
| `src/files.zig`, `src/shell_words.zig` | Shared helpers: safe file reads and writes, and the words of a command line |
| `shell/zsh/` | The zsh plugin, in four parts |
| `shell/djehuty.bash` | The bash plugin |
| `shell/djehuty.ps1` | The PowerShell plugin |
| `helper/powershell/` | The C# part of it. `scripts/predictor.sh` (on Windows `predictor.ps1`) compiles it into a DLL, and that goes inside `djehuty.exe`. |
| `src/live.zig`, `src/live/` | The library for live suggestions in bash |
| `site/` | The [docs site](#docs-site) |

```sh
zig build                            # build
zig build test                       # unit tests
zig build e2e                        # end-to-end: real daemon, real zsh and bash, fake cloud server
pwsh -NoProfile -File test/e2e.ps1 zig-out/bin/djehuty.exe   # end-to-end on Windows
zig build bench -Doptimize=fast      # performance limits
zig build replay -- ~/.zsh_history   # key presses saved on your own history (numbers only)
zig build test --fuzz                # fuzz the parsers
```

### Docs site

`site/build.py` makes the [docs site](https://husseinabdelaziz.github.io/djehuty/) from this file and the README, so change the text here. It needs only Python 3. To see the site on your machine:

```sh
python3 site/build.py
python3 -m http.server -d zig-out/site
```

A new `##` section needs a place in `GROUPS`, at the top of `site/build.py`. The build stops and tells you when it's missing. GitHub Actions publishes the site after a push to `main` (`.github/workflows/docs.yml`).

### Releasing

A release has one archive for macOS (Apple Silicon and Intel), one for each Linux architecture (aarch64 and x86_64), and the Homebrew formula. GitHub Actions builds it when you push a tag (`.github/workflows/release.yml`).

1. Push a tag with a `v` prefix. The version comes from the tag, so there is no file to change:

   ```sh
   git tag v0.2.0
   git push origin main v0.2.0
   ```

2. Wait for the `release` workflow, about 5 minutes. It creates the release and updates the formula in [homebrew-tap](https://github.com/husseinAbdElaziz/homebrew-tap).

Notes:

- Tag a commit where `ci` is green. Then the release doesn't run the unit tests again.
- A pull request builds the archives only when it changes how they are made, like `build.zig` or `scripts/release.sh`. To check them before a tag, run the `archives` workflow by hand.
- The workflow needs a secret named `HOMEBREW_TAP_TOKEN`, a token that can write to `homebrew-tap`. Without it the last step fails and Homebrew doesn't get the new version.
- The formula comes from `packaging/djehuty.rb`, so change it there. The next release overwrites the one in the tap.
- To build the same files on your Mac, run `scripts/release.sh 0.2.0`. They go into `dist/`.
- CI splits that in three: `scripts/release.sh 0.2.0 macos` on a Mac, `scripts/release.sh 0.2.0 linux` on Linux, and then `scripts/release.sh 0.2.0 formula`.
- Windows has its own jobs, which add two zip files after the release is made. A problem there doesn't stop the macOS and Linux release. By hand: `scripts/release.sh 0.2.0 windows`.
- The macOS archive has only an ad hoc signature, without an Apple Developer ID. Homebrew and `curl` accept it, but macOS can block it after a browser download.
