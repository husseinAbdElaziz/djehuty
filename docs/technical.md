# Djehuty reference

The full reference. For a quick start, see the [README](../README.md).

Two terms are used on this page:

- **Inline suggestion**: the grey text after the cursor.
- **Menu**: the list under the cursor.

## Contents

- [How it works](#how-it-works)
- [What it suggests](#what-it-suggests)
- [Ranking](#ranking)
- [Commit messages](#commit-messages)
- [Command reference](#command-reference)
- [Configuration](#configuration)
- [AI providers](#ai-providers)
- [Privacy and security](#privacy-and-security)
- [Performance](#performance)
- [Installation](#installation)
- [Linux](#linux)
- [bash](#bash)
- [Troubleshooting](#troubleshooting)
- [Uninstall](#uninstall)
- [Limitations](#limitations)
- [Development](#development)

## How it works

```
zsh plugin           --unix socket-->            djehuty daemon  -->  history + tool specs   (about 0.1 ms)
bash plugin (Linux)  --unix socket-->                            -->  AI model, after you pause typing
bash plugin (Mac)    --djehuty record / fill-->

djehuty ask / cmd / explain / chat  -->  AI provider (Apple helper, HTTPS, or a local program)
```

| Component | Role |
| --- | --- |
| Daemon | One per user. It starts on demand and keeps the history, the tool specs and the model session in memory. |
| zsh plugin | Talks to the daemon over a Unix socket on every key press. No process is started. |
| bash plugin | bash has no sockets. On Linux the plugin loads a small library that has one, see [bash](#bash). Without the library it runs `djehuty record` after each command. Alt-G runs `djehuty fill`. The text goes through a pipe, so other users do not see it in `ps`. Ctrl-G does the same in both shells. |
| `djehuty-apple` | macOS only. A small Swift helper that talks to the Apple on-device model. |

When the daemon starts, it imports your zsh history file. When bash starts it, it also imports the bash history file. So suggestions work from the first minute.

### Files

| Path | Content |
| --- | --- |
| `~/.config/djehuty/config.yaml` | Your settings |
| `~/.local/state/djehuty/history.tsv` | The commands Djehuty learned, each with its folder |
| `~/.local/state/djehuty/stats.tsv` | Usage counts, one line per day. Numbers only. |
| `~/.local/state/djehuty/daemon.sock` | The socket between the shell and the daemon |
| `~/.local/state/djehuty/plugin.zsh` | The zsh plugin |
| `~/.local/state/djehuty/plugin.bash` | The bash plugin |
| `~/.local/state/djehuty/live.so` | The library for live suggestions in bash (Linux only) |
| `~/.local/state/djehuty/live.tries` | Notes when bash starts to load the library, so a broken file is not loaded again and again |
| macOS Keychain | API keys (macOS only) |

`XDG_CONFIG_HOME` and `XDG_STATE_HOME` are respected.

## What it suggests

This section describes zsh. bash on Linux does the same. The differences are in [bash](#bash).

| You type | You get |
| --- | --- |
| `git ch` | Inline `eckout`, and a menu: `checkout`, `cherry-pick`, ... |
| `git checkout `, `cd `, `cat src/`, `npm run ` | Branches, folders, files, scripts |
| `git push ` | Inline `origin`, then the name of the current branch |
| `git add ` | The files git reports as changed |
| `gco `, `gp ` or any other alias | The menu of the real command (`git checkout`, `git push`) |
| `ssh `, `make ` | Hosts from `~/.ssh/config`, targets from the `Makefile` |
| `cd dje` | Also folders in other places that you use a lot |
| A tool without a spec, then a space | The words you typed there before |
| Nothing, right after a command | The command you usually run next. Shown only when it is a confident guess. |
| A line you ran before, with one word changed | The rest of that line. See [Reusing a line](#reusing-a-line). |
| `git commit -m "` | A subject line for your staged changes. See [Commit messages](#commit-messages). |
| `find files bigger than 1 GB`, then Ctrl-G | The line becomes a real command. You review it, then press Enter. |

### Tool specs

Subcommands and flags come from built-in specs for 27 tools:

`git`, `docker`, `docker-compose`, `kubectl`, `npm`, `pnpm`, `yarn`, `brew`, `cargo`, `zig`, `gh`, `go`, `make`, `ssh`, `curl`, `tar`, `terraform`, `aws`, `python`, `python3`, `pip`, `pip3`, `node`, `launchctl`, `defaults`, `open`, `djehuty`.

For any other tool, Djehuty suggests files, folders, and the words you typed after it before.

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
| `@` | Git remote or SSH host |
| `▶` | Script (`npm run`, `make`) |
| `↺` | Line or word from your history |
| `↗` | Folder in another place |

- The part you typed is highlighted, and the selected row is marked.
- The menu filters as you type.
- What you use most comes first. Whole lines from your history are on top.
- When no menu is open, every key keeps its normal function: Up and Down walk the history, Tab completes.

## Ranking

Every command in your history gets a weight. The highest weight wins.

1. **Recency and frequency.** What you ran a minute ago counts most. Old habits still count a little.
2. **Folder and project.** A command you run in this folder, or in this git project, ranks higher here.
3. **Previous command.** After `git add .` you usually run `git commit`. Each open shell is tracked separately.
4. **Confidence.** The inline suggestion stops where your past commands start to differ. So `git checkout ` stays short when you switch between many branches.
5. **Validity.** No `cd` to a folder that does not exist here, no branch that this repository does not have, no `npm run` script that is not in this `package.json`.

The AI model is asked last: only when your history and the specs have no answer, and only after you pause typing. The one exception is a [commit message](#commit-messages), which always comes from the model.

### Reusing a line

A new line is often an old line with one word changed:

```
~/my-app ❯ curl api.test/users/1 -H "Accept: text/plain"
~/my-app ❯ curl api.test/users/2 │-H "Accept: text/plain"
```

Djehuty then suggests the rest of the old line. This applies in two cases:

- **The line you ran just before.** The new word must look like the old one, like `users/1` and `users/2`. A changed flag does not count.
- **A line you ran many times with different words.** After `kubectl logs api -n prod` and `kubectl logs web -n prod`, the line `kubectl logs db ` gets `-n prod`.

Each word of the suggestion must still be valid here, as for any other suggestion.

## Commit messages

Type `git commit -m "` and pause. A model on your machine reads the staged changes and suggests a subject line. Right arrow accepts it.

```
~/my-app ❯ git commit -m "│feat: add logout function"
```

| Topic | Behavior |
| --- | --- |
| Where it works | `-m`, `-am`, `--message`, with or without an opening quote. Also with an alias like `gcmsg`, and after `git add . && `. |
| What the model reads | The staged changes. With `-a`, also the changed files that are not staged. Of a large change it reads a part, the biggest changes first. |
| Style | When most recent subjects in the project look like `fix: text`, the new one follows that style. |
| Your own start | If you already typed the start of the message, the model continues from it. |
| Latency | The model starts early, for example right after `git add .`. The message is cached while the changes stay the same. |

No message is suggested when:

- Nothing is staged, or the folder is not a git repository.
- The line has `--amend`, a second `-m`, or a message without quotes.
- The provider is a cloud. Your changes are never sent there.

The model cannot break out of the quotes. Djehuty adds the closing quote itself and removes `"`, `` ` ``, `$`, `\` and `!` from the answer.

To turn this off: `djehuty config set suggest.ai false`. This disables all suggestions from the model.

## Command reference

| Command | Description |
| --- | --- |
| `djehuty init` | Interactive setup (3 questions) |
| `djehuty init zsh` / `djehuty init bash` | Print the shell plugin. Used in the shell start file. |
| `djehuty ask <question>` | Answer a question. Piped input becomes part of the question. |
| `djehuty cmd <request>` | Turn plain English into a command. In the shell: Ctrl-G. |
| `djehuty explain` | Explain why the last command failed. Pipe the output in for more detail: `make 2>&1 \| djehuty explain`. `--rerun` runs the command again to read its output. |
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
| `suggest.min_chars` | `4` | Do not ask the model for shorter lines. |
| `suggest.hints` | `true` | Show the menu. |
| `suggest.next` | `true` | On an empty line, suggest the command you usually run next. |
| `privacy.redact` | `true` | Remove passwords, tokens and keys before a cloud request. |
| `privacy.cloud_suggestions` | `false` | Allow inline suggestions to use a cloud provider. |
| `providers.<name>.kind` | | The API the server speaks: `apple`, `anthropic` or `openai`. Or `cli`: a local program answers. |
| `providers.<name>.base_url` | | The address of the server. |
| `providers.<name>.model` | | The model for `ask`, `chat`, `explain` and `cmd`. |
| `providers.<name>.fast_model` | | The model for inline suggestions. Empty means: use `model`. |
| `providers.<name>.api_key_env` | | The environment variable that holds the key. |
| `providers.<name>.effort` | `low` | Anthropic only: `low`, `medium`, `high`, `xhigh`, `max`. `none` leaves it out. |
| `providers.<name>.command` | | `cli` only: the command line to run. See [A program as the model](#a-program-as-the-model). |

### Environment variables

Set them before the Djehuty line in your shell start file.

**zsh**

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

Colors are numbers from the 256-color table.

**bash**

| Variable | Default | Description |
| --- | --- | --- |
| `DJEHUTY_SUGGEST_KEY` | `\eg` (Alt-G) | The key that inserts the best suggestion. |
| `DJEHUTY_TRANSLATE_KEY` | `\C-g` (Ctrl-G) | The key for natural language to command. |
| `DJEHUTY_LIVE` | `1` | `0` turns off suggestions while you type. Alt-G still works. |

On Linux, bash also uses the menu and color variables of zsh above.

**Both shells**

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

An environment variable takes priority over the Keychain. On Linux there is no Keychain, so only the variable is used. See [Linux](#linux).

Without a model, inline suggestions from your history and the menu still work. Only Ctrl-G, `ask`, `explain` and `chat` need a model.

### A local server

Any server that speaks the OpenAI API works, for example LM Studio, Ollama or llama.cpp:

```sh
djehuty config set providers.lmstudio.base_url http://localhost:1234/v1
djehuty config set providers.lmstudio.model qwen2.5-coder-7b-instruct
djehuty config set provider lmstudio
```

### A program as the model

Djehuty can ask a local program instead of a server. The program handles its own login, so Djehuty needs no API key.

The `claude` provider is built in, for users of Claude Code:

```sh
djehuty config set provider claude
```

It runs this command for each question:

```sh
claude -p --tools "" --no-session-persistence --model haiku --safe-mode
```

- `--tools ""`: the program only answers. It cannot read files or run commands.
- `--safe-mode`: it skips your `CLAUDE.md`, hooks, plugins and MCP servers. It also starts faster.
- An answer takes about 2 seconds.

To use another model, or another program:

```sh
djehuty config set providers.claude.command 'claude -p --tools "" --no-session-persistence --model sonnet --safe-mode'

djehuty config set providers.mine.kind cli
djehuty config set providers.mine.command 'my-program --some-flag'
djehuty config set provider mine
```

The contract for a program:

- It receives one text on standard input: the instructions, then your question.
- Standard output is the answer. Standard error is discarded.
- The command runs with `/bin/sh -c`, so quotes and pipes work.
- Exit code 0 means success.

A program is treated as a cloud provider, because Djehuty cannot know where it sends the text. So secrets are redacted first, inline suggestions do not use it unless `privacy.cloud_suggestions` is on, and it writes no commit messages.

## Privacy and security

### Defaults

- Nothing leaves your machine. No account, no telemetry, no network.
- On macOS the model runs on the device. On Linux there is no model until you pick one.
- `djehuty doctor` shows exactly what leaves your machine with your settings.
- `djehuty stats` stores numbers only, never a command.

### Cloud providers

- API keys live in the macOS Keychain. Never in a file, never in a command argument. On Linux Djehuty stores no key: it reads it from an environment variable.
- Before a cloud request, passwords, tokens, keys and `user:password@` URLs are replaced with `[REDACTED]`. This is a best effort, not a guarantee. Do not paste secrets on purpose.
- **What you type at the prompt is never sent to a cloud provider**, unless you set `privacy.cloud_suggestions` to `true`. Then each suggestion also sends the folder path and your last 5 commands.
- A cloud model is never told the git branch, your file names, or your changes. `djehuty cmd` and Ctrl-G do not tell it the folder either.
- A change to the config file takes effect within a second or two.

### Local servers and programs

- A program as the model (`kind: cli`, like `claude`) is treated as a cloud provider. Where it sends your text is up to the program.
- A server on `localhost` is treated as local. If it forwards to a cloud, that promise does not hold.
- Secrets are redacted for a local server too. Only the Apple model receives the text unchanged.
- A stored API key is not sent over plain `http://`, unless you set `api_key_env` for that provider yourself.
- A local model is also told the git branch, up to 30 file names of the folder, and your changes while you write a commit message.

### Untrusted repositories

This applies to folders you did not create, such as a clone or an unpacked archive.

- Djehuty runs `git status`, `git diff` and `git log` while you type. Git settings in a repository can name programs to run. Djehuty disables those (`core.fsmonitor`, hooks, signature checks) and does not enter submodules.
- A git filter cannot be disabled from outside. In a repository whose own config has a `[filter ...]` or `[include ...]` section (git-lfs per repository, git-crypt), Djehuty runs no git at all. There you get no changed-file rows and no commit message.
- A `.git` folder that belongs to another user is ignored.
- A name is never suggested in a way that changes the command: a file named `-rf` is suggested as `./-rf`, a branch named `--hard` is not suggested.
- Text typed into `vared` or `read` is never sent to the daemon.

### Stored data

- Commands that contain a secret, and commands that start with a space, are not stored.
- A stored command is saved with its folder. This is what makes suggestions folder-aware. The file stays on your machine.
- The socket, the history and the config are readable only by you.
- Control bytes are removed from model output, so it cannot send escape codes to your terminal.

## Performance

Measured on an Apple Silicon Mac.

| Step | Result |
| --- | --- |
| One suggestion, with 20,000 commands in history | About 0.08 ms average, 0.2 ms p99 |
| The shell draws an answer with a 40-row menu | About 0.6 ms |
| Loading the plugin in a new shell | About 4 ms |

`zig build bench -Doptimize=fast` checks these numbers. It fails when p99 exceeds 10 ms, or the plugin load exceeds 5 ms. CI runs the same check on the release build on every change.

Why it is fast:

- One daemon keeps everything in memory. No process is started per key press.
- `PATH` and `git status` are read in the background.
- The model is asked only after you pause typing for 350 ms. Nothing else waits for it.

A commit message takes the on-device model about 0.5 to 1.5 seconds. It starts early, so you usually do not wait.

### Typing saved

`zig build replay -- ~/.zsh_history` replays your own history. It types your last commands letter by letter, accepts the inline suggestion when it is right, and counts the key presses. It prints numbers only, never a command.

On one real history of about 22,000 commands: 48% fewer key presses with Right arrow only, 53% with Alt-F too.

`djehuty stats` shows what really happened in your shell:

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
| letters | What you did not have to type |

The numbers above are an example. Data older than 90 days is removed.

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

It installs the latest release into `~/.local/bin`, on Linux and macOS 26 or newer. This folder is only for your user, so it needs no `sudo`. Then it starts `djehuty init`. Run it again to update: it asks nothing when your shell is already set up.

`djehuty init` sets up your login shell, zsh or bash. When your shell can't find `djehuty`, it also adds the folder to your `PATH`. Without a terminal (CI, a Dockerfile) the script only installs, and you run `djehuty init` later.

To install somewhere else, set `PREFIX`. The programs go into its `bin` folder:

```sh
curl -fsSL https://raw.githubusercontent.com/husseinAbdElaziz/djehuty/main/scripts/install.sh | PREFIX=/some/dir sh
```

### Prebuilt binaries

Take the newest version number from the [releases page](https://github.com/husseinAbdElaziz/djehuty/releases).

**macOS** (one archive for Apple Silicon and Intel). Use `curl`, not the browser: macOS can block a program that a browser downloaded.

```sh
V=0.1.0
curl -LO https://github.com/husseinAbdElaziz/djehuty/releases/download/v$V/djehuty-$V-macos-universal.tar.gz
tar -xzf djehuty-$V-macos-universal.tar.gz
mkdir -p ~/.local/bin
cp djehuty-$V-macos-universal/djehuty djehuty-$V-macos-universal/djehuty-apple ~/.local/bin/
djehuty init
```

**Linux** (one static binary, no dependencies). On ARM use `A=aarch64`.

```sh
V=0.1.0
A=x86_64
curl -LO https://github.com/husseinAbdElaziz/djehuty/releases/download/v$V/djehuty-$V-linux-$A.tar.gz
tar -xzf djehuty-$V-linux-$A.tar.gz
mkdir -p ~/.local/bin
cp djehuty-$V-linux-$A/djehuty ~/.local/bin/
djehuty init
```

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

This takes about a minute and installs into `~/.local/bin`. If the script says that `~/.local/bin` is not on your `PATH`, add the line it prints to your shell start file and open a new terminal.

| Option | How |
| --- | --- |
| Build by hand | `zig build -Doptimize=safe --prefix ~/.local`, then `djehuty init` |
| Without the Apple model (older macOS, or no Swift) | Add `-Dapple-helper=false`. The install script does this automatically when needed. |
| Another install folder | `PREFIX=/some/dir scripts/install-local.sh` |

## Linux

Djehuty supports Linux on x86_64 and aarch64. Two things differ from macOS:

- **No model by default.** The Apple model needs a Mac, so Linux starts with `provider: none`. Inline suggestions and the menu work right away. To add AI, run `djehuty init`. It offers Anthropic, OpenAI, a local server (LM Studio, Ollama, llama.cpp) and the Claude Code CLI.
- **No Keychain.** Djehuty stores no API key on Linux. It reads the key from an environment variable. To keep it, add the line to `~/.zshenv` (bash: `~/.bashrc`):

  ```sh
  export ANTHROPIC_API_KEY=<your key>
  ```

  `djehuty key status` shows where each key comes from. `djehuty key set` and `djehuty key delete` work on macOS only.

With the Claude Code CLI you need no API key: see [A program as the model](#a-program-as-the-model).

Tested on Debian 13 with zsh 5.9 and bash 5.2.

## bash

| Feature | Linux | macOS |
| --- | --- | --- |
| Inline suggestions and the menu while you type | Yes, with the same keys as zsh | No |
| Alt-G inserts the best suggestion | Yes | Yes |
| Ctrl-G turns the text you typed into a command | Yes | Yes |
| Learning after each command. zsh and bash share one history. | Yes | Yes |
| `djehuty explain`, `ask`, `cmd`, `chat` | Yes | Yes |

Set it up with `djehuty init`. Or add this as the last line of `~/.bashrc` (on macOS: `~/.bash_profile`):

```sh
eval "$(djehuty init bash)"
```

To change a key, see [Environment variables](#environment-variables).

Notes:

- **bash 4.4 or newer is required.** The bash 3.2 that ships with macOS is too old. The plugin does nothing there, and `djehuty init` stops and says so. It checks your login shell. To set up another bash: `SHELL=/path/to/bash djehuty init`.
- **Alt-G does not use AI.** It uses your history and the tool specs, and it works when the cursor is at the end of the line. For AI, use Ctrl-G.
- **ble.sh has its own line editor.** With ble.sh, only Alt-G and Ctrl-G work.
- **Djehuty learns only what bash keeps in its history.** With common settings, bash skips a line that starts with a space, and a command repeated twice in a row.
- **Keep the Djehuty line last.** A later line that sets `PROMPT_COMMAND` or `PS0` turns learning off.
- **In vi mode, Alt-G is not bound.** Choose another key with `DJEHUTY_SUGGEST_KEY`.

### Live suggestions in bash (Linux)

bash can not draw while you type. So Djehuty loads a small library into bash with `enable -f`. It is inside the `djehuty` program and is copied to `~/.local/state/djehuty/live.so`.

The library runs inside your shell, so it is made to never harm it:

- It has one hook: the place where bash waits for the next key. No key is bound again, so your own key bindings stay.
- It never waits for the daemon. When the daemon is slow or gone, bash works as without Djehuty.
- It works only at the prompt. `read -e`, passwords and running programs do not see it.
- A bug in the library stops the suggestions in that shell and prints one line. The shell goes on.
- If bash can not load the library, Alt-G still works. After two starts that never came back, it is not loaded again until the file changes.
- It loads the file only when it is yours.

To turn it off: `export DJEHUTY_LIVE=0` before the Djehuty line.

## Troubleshooting

Start with `djehuty doctor`. It checks the setup and names the problem.

| Problem | Fix |
| --- | --- |
| No suggestions | `djehuty doctor`, then `djehuty daemon restart` |
| Nothing happens in bash | `bash --version` must report 4.4 or newer. See [bash](#bash). |
| bash on Linux: Alt-G works, but nothing shows while you type | Your home folder may not allow programs (`noexec`). Or an old try failed: `rm ~/.local/state/djehuty/live.tries`, then open a new terminal. |
| bash: a problem with live suggestions | `export DJEHUTY_LIVE=0` before the Djehuty line |
| "the model is not available" | Turn on Apple Intelligence in System Settings, or pick another provider |
| Conflict with zsh-autosuggestions | Use one of the two. Both draw text after the cursor. |
| Ctrl-G is already in use | `export DJEHUTY_TRANSLATE_KEY='^X^G'` before the Djehuty line |
| Tab or the arrow keys misbehave with another plugin (fzf-tab, ...) | Put the Djehuty line last in `~/.zshrc` |
| You do not want the menu | `export DJEHUTY_MENU=0` before the Djehuty line, or `djehuty config set suggest.hints false` |
| You do not want a suggestion on an empty line | `djehuty config set suggest.next false` |
| The inline suggestion is hard to see | `export DJEHUTY_GHOST_STYLE='fg=244'` |
| Menu colors | See [Environment variables](#environment-variables) |

## Uninstall

1. On macOS, delete the stored keys: `djehuty key delete <provider>`.
2. Stop the daemon: `djehuty daemon stop`. Then remove the programs:
   - Homebrew: `brew uninstall djehuty`
   - Install script or prebuilt binary: `rm ~/.local/bin/djehuty*`
   - From source: `scripts/install-local.sh --uninstall`
3. Delete the Djehuty line from your shell start file: `~/.zshrc`, `~/.bashrc` or `~/.bash_profile`.
4. Delete `~/.config/djehuty` and `~/.local/state/djehuty`.

## Limitations

- Inline suggestions and the menu need zsh, or [bash](#bash) on Linux. Other shells are not supported.
- The Apple on-device model needs macOS 26 or newer.
- The menu is drawn by the shell under the cursor line. It is not a floating window.
- Subcommands and flags come from 27 built-in tool specs. Other tools get files, folders, program names, and the words you typed there before.
- A commit message from the model is one subject line.
- `explain` sees the output of a failed command only when you pipe it in, or with `explain --rerun`, which runs the command again.

## Development

Djehuty is written in [Zig](https://ziglang.org) 0.17.1 and has no third-party dependencies.

| Path | Content |
| --- | --- |
| `src/cli/` | One file per group of commands (`ask`, `config`, `doctor`, ...) |
| `src/daemon/` | The daemon: suggestions, history on disk, git status |
| `src/menu/` | The menu: one file per kind of row (files, git, ...) |
| `src/llm/` | The AI providers and the HTTP code they share |
| `src/**/name.test.zig` | Unit tests, next to the code they test |
| `shell/djehuty.zsh` | The zsh plugin |
| `shell/djehuty.bash` | The bash plugin |
| `src/live.zig`, `src/live/` | The library for live suggestions in bash |

```sh
zig build                            # build
zig build test                       # unit tests
zig build e2e                        # end-to-end: real daemon, real zsh and bash, fake cloud server
zig build bench -Doptimize=fast      # performance limits
zig build replay -- ~/.zsh_history   # key presses saved on your own history (numbers only)
zig build test --fuzz                # fuzz the parsers
```

### Releasing

A release has one archive for macOS (Apple Silicon and Intel), one for each Linux architecture (aarch64 and x86_64), and the Homebrew formula. GitHub Actions builds it when you push a tag (`.github/workflows/release.yml`).

1. Set the new version in `build.zig` and `build.zig.zon`, and commit.
2. Push a tag with a `v` prefix:

   ```sh
   git tag v0.2.0
   git push origin main v0.2.0
   ```

3. Wait for the `release` workflow, about 5 minutes. It creates the release and updates the formula in [homebrew-tap](https://github.com/husseinAbdElaziz/homebrew-tap).

Notes:

- The workflow needs a secret named `HOMEBREW_TAP_TOKEN`: a token that can write to `homebrew-tap`. Without it the last step fails and Homebrew does not get the new version.
- The formula is generated from `packaging/djehuty.rb`. Change it there, not in the tap.
- `scripts/release.sh 0.2.0` builds the same files locally, in `dist/`. It needs a Mac.
- On GitHub a Mac builds the macOS archive and a Linux machine builds the Linux archives, at the same time. They run `scripts/release.sh 0.2.0 macos` and `scripts/release.sh 0.2.0 linux`. The last job runs `scripts/release.sh 0.2.0 formula`.
- The macOS archive is signed ad hoc, not with an Apple Developer ID. Homebrew and `curl` accept it. macOS can block a browser download.
