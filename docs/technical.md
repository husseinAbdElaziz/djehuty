# Djehuty: technical details

The short version is in the [README](../README.md). This page has the rest.

- [How it works](#how-it-works)
- [What it suggests](#what-it-suggests)
- [How it picks](#how-it-picks)
- [Commit messages](#commit-messages)
- [Commands](#commands)
- [Settings](#settings)
- [Providers](#providers)
- [Privacy](#privacy)
- [Speed](#speed)
- [Other ways to install](#other-ways-to-install)
- [Linux](#linux)
- [bash](#bash)
- [Troubleshooting](#troubleshooting)
- [Limits of this version](#limits-of-this-version)
- [Development](#development)

## How it works

```
zsh plugin  --unix socket-->  djehuty daemon  -->  history + specs   (about 0.1 ms)
                                              -->  model, after you pause typing
djehuty ask / cmd / explain / chat  -->  provider (Apple helper, or HTTPS)
```

- One small daemon per user. It starts by itself and holds history and the model session.
- The plugin talks to it over a socket. No process is started per key press.
- A message is one line of text, with tabs between its parts. The code is in `src/wire.zig`.
- The Apple model is reached through `djehuty-apple`, a small Swift program (the model has no C API).
- When the daemon starts, it also reads your zsh history file. So it knows your habits from the first minute.

Where it keeps things:

| Place | What is there |
| --- | --- |
| `~/.config/djehuty/config.yaml` | your settings |
| `~/.local/state/djehuty/history.tsv` | the commands it learned from, each with the folder it was typed in |
| `~/.local/state/djehuty/stats.tsv` | counts of what you took from it, one line per day. Numbers only. |
| `~/.local/state/djehuty/daemon.sock` | the socket between the shell and the daemon |
| `~/.local/state/djehuty/plugin.zsh` | the zsh plugin that `~/.zshrc` loads |
| `~/.local/state/djehuty/plugin.bash` | the bash plugin, see [bash](#bash) |
| macOS Keychain | API keys |

`XDG_CONFIG_HOME` and `XDG_STATE_HOME` move the two folders, when they are set.

## What it suggests

The keys are in the [README](../README.md#use-it).

| You type | You get |
| --- | --- |
| `git ch` | grey `eckout`, and a list under the cursor: `checkout`, `cherry-pick`, ... |
| `git checkout `, `cd `, `cat src/`, `npm run ` | branches, folders, files, scripts |
| `git push ` | grey `origin`. After it, grey name of the branch you are on. |
| `git add ` | the files git sees as changed |
| `gco `, `gp ` or any other alias | the list of the real command (`git checkout`, `git push`) |
| `ssh `, `make ` | hosts from `~/.ssh/config`, targets from the `Makefile` |
| `cd dje` | also folders in other places that you work in a lot |
| A tool djehuty has no spec for, then a space | the words you typed there before |
| Nothing, right after a command | grey text: the command you usually run after it. Shown only when it is a sure guess. |
| A line you ran before, with one word changed | grey text: the rest of that line. See [A line with one new word](#a-line-with-one-new-word). |
| `git commit -m "` | grey text: a subject line for the changes you staged. See [Commit messages](#commit-messages). |
| `find files bigger than 1 GB`, then Ctrl-G | the line becomes a real command. You review it, then press Enter. |
| `djehuty ask how do I undo the last commit` | a short answer |
| `git diff \| djehuty ask review this` | piped text becomes part of the question |
| `djehuty explain` | why the last command failed, and the fix |
| `make 2>&1 \| djehuty explain` | the same, with the real error output |
| `djehuty chat` | a chat in the terminal |

Sub-commands and flags come from built-in specs of 27 tools: git, docker, docker-compose, kubectl, npm, pnpm, yarn, brew, cargo, zig, gh, go, make, ssh, curl, tar, terraform, aws, python, python3, pip, pip3, node, launchctl, defaults, open and djehuty itself.

Each row of the list has an icon for what it is:

| Icon | The row is |
| --- | --- |
| `$` | a program |
| `›` | a sub-command |
| `-` | a flag |
| `·` | a file |
| `▸` | a folder |
| `*` | a git branch |
| `●` | the branch you are on |
| `@` | a git remote, or an ssh host |
| `▶` | a script (`npm run`, `make`) |
| `↺` | a line or a word from your history |
| `↗` | a folder somewhere else |

- The part you already typed is colored.
- The picked row is marked.
- A bar on the right shows where you are in a long list.
- The list filters at once as you type.
- What you use most comes first: whole lines from your history on top, then the other rows by how much you use them here.
- A key does what it did before when no list is open. Up and Down walk the shell history, Tab is the normal completion.

## How it picks

Every command in your history gets a weight. The heaviest one wins.

1. **Lately and often.** What you ran a minute ago counts most. Old habits still count a little.
2. **This folder, this project.** A command you run in this folder, or in this git project, goes up here.
3. **What you just ran.** After `git add .` you mostly run `git commit`. Each open shell is tracked on its own.
4. **Only as far as it is likely right.** The grey text stops where your past commands start to differ. `git checkout ` stays short when you switch between many branches.
5. **Only what can work here.** No `cd` to a folder that is not here, no `cat` of a file from another project, no branch that this repo does not have, no `npm run` script that this `package.json` does not have, no `git push origin` of a branch you are not on.

The model is asked last: only when your history and the specs have no answer, and only after you stop typing for a moment.

One exception: a [commit message](#commit-messages) is always written by the model, from your changes.

Where the code is: `src/history.zig` (the weights), `src/daemon/check.zig` (what can work here), `src/menu.zig` (the list).

### A line with one new word

A line you never typed has no grey text of its own. But often it is an old line with one word changed:

```
~/my-app ❯ curl api.test/users/1 -H "Accept: text/plain"
~/my-app ❯ curl api.test/users/2 │-H "Accept: text/plain"
```

Then the rest of the old line is the grey text. It is used in two cases:

- **The line you ran just before.** The new word must look like the old one: it starts or ends with the same two letters, like `users/1` and `users/2`. A changed flag does not count. `-m` and `-a` want different things after them.
- **A line you used with many words.** Old lines that start with the same two words, and 60% or more of them end the same way, with different words in the changed place. After `kubectl logs api -n prod` and `kubectl logs web -n prod`, the line `kubectl logs db ` gets `-n prod`.

Each word of it must still work here, like any other grey text.

Played back on 17,500 commands of one real history:

- It was shown 310 times. 236 times (76%) the whole rest was right.
- The normal grey text is fully right 55% of the time.
- It saved 0.4 to 3.4 more key presses out of 100, depending on the month.

The code: `reuse` in `src/history.zig`, and `src/history/shape.zig`.

## Commit messages

Type `git commit -m "` and stop. The model reads the changes that git is about to commit, and its subject line shows up as grey text. Right arrow takes it.

```
~/my-app ❯ git commit -m "│feat: add logout function"
```

- **Where it works:** `-m`, `-am`, `--message`, with `"` or `'`, or with no quote typed yet. Also for an alias like `gcmsg`, and after `git add . && `.
- **What the model reads:** the staged changes. With `-a` also the changed files that are not staged. Lock files and deleted files are only named.
- **A big change:** the model reads about 4,000 letters. The file with the biggest change comes first, and a line of code counts more than a line of docs or tests. The first file gets a third of the room, the next one a third of what is left, and so on. Files with no room left are only named.
- **Your style:** when most of the last 12 subjects of the project look like `fix: text`, the new one is written that way too.
- **No old messages:** grey text from your history stops at the opening quote. So `git comm` shows `it -m "`, and the model writes the rest. Your old messages stay in the list.
- **You started the message yourself:** the model goes on from what you typed.
- **Ready before you get there:** when the grey text leads to a commit message, the model starts to write at once. That is the case on the empty line after `git add .`, and at `git comm`. When you get to the quote, the message is there.
- **The same changes, the same message:** the message is kept while the changes stay the same. A new prompt shows it again, with the same words and without the model. It is kept in memory only, for the last 4 folders, until the daemon stops.

When nothing is shown:

- Nothing is staged, or the folder is no git repo.
- The line has `--amend`, a second `-m` (the body), or a message without quotes.
- The provider is a cloud. Your changes are never sent there, so the history is used as before.

The model can not break out of the quotes. Djehuty adds the closing quote itself, and takes `"`, `` ` ``, `$`, `\` and `!` out of the answer. So text inside a change can never make the model put a second command on your line.

To turn it off: `djehuty config set suggest.ai false`. This turns off all suggestions from the model.

## Commands

| Command | What it does |
| --- | --- |
| `djehuty init` | sets djehuty up (3 questions) |
| `djehuty ask <question>` | answers a question |
| `djehuty cmd <request>` | turns plain English into a command (in the shell: Ctrl-G) |
| `djehuty explain` | explains why the last command failed. `--rerun` runs it again to read its output. |
| `djehuty chat` | a chat in the terminal |
| `djehuty config show \| get <key> \| set <key> <value> \| path` | reads and changes the settings |
| `djehuty key set <provider> \| delete <provider> \| status` | API keys in the Keychain |
| `djehuty daemon start \| stop \| restart \| status` | the background process |
| `djehuty doctor` | checks the setup. Shows what leaves this Mac. |
| `djehuty stats [days]` | how much it typed for you in the last 7 days, or in the days you give (up to 90) |
| `djehuty version` | prints the version |

## Settings

The file is `~/.config/djehuty/config.yaml`. Every line in it is optional.

```sh
djehuty config show                      # all settings, with comments
djehuty config set suggest.next false    # change one
```

| Key | Default | What it does |
| --- | --- | --- |
| `provider` | `apple` (on Linux: `none`) | Who answers: `apple`, `anthropic`, `openai`, `claude`, or a name you add. `none` turns AI off. |
| `suggest.enabled` | `true` | Grey text and the list. `false` turns both off. |
| `suggest.ai` | `true` | Ask the model when your history has no match. |
| `suggest.debounce_ms` | `350` | Wait this long after the last key before the model is asked. |
| `suggest.min_chars` | `4` | Do not ask the model for shorter lines. |
| `suggest.hints` | `true` | Show the list under the cursor. |
| `suggest.next` | `true` | On an empty line, show the command you usually run after the last one. |
| `privacy.redact` | `true` | Hide passwords, tokens and keys before a cloud request. |
| `privacy.cloud_suggestions` | `false` | Let inline suggestions use a cloud provider. |
| `providers.<name>.kind` | | The API the server speaks: `apple`, `anthropic` or `openai`. Or `cli`: a program on this machine answers. |
| `providers.<name>.base_url` | | Where the server is. |
| `providers.<name>.model` | | The model for `ask`, `chat`, `explain` and `cmd`. |
| `providers.<name>.fast_model` | | The model for inline suggestions. Empty means: use `model`. |
| `providers.<name>.api_key_env` | | The name of the environment variable that holds the key. |
| `providers.<name>.effort` | `low` | Anthropic only: `low`, `medium`, `high`, `xhigh`, `max`. `none` leaves it out. |
| `providers.<name>.command` | | `cli` only: the command line to run. See [a program as the model](#a-program-as-the-model). |

The look and the keys are set with environment variables. Put them before the djehuty line in `~/.zshrc`.

| Variable | Default | What it does |
| --- | --- | --- |
| `DJEHUTY_TRANSLATE_KEY` | `^G` | The key that turns English into a command. |
| `DJEHUTY_MENU` | `1` | `0` turns the list off. |
| `DJEHUTY_MENU_ROWS` | `8` | How many rows the list shows. |
| `DJEHUTY_GHOST_STYLE` | `fg=8` | The style of the grey text. |
| `DJEHUTY_MENU_BG` | `236` | The color of the list. |
| `DJEHUTY_MENU_FG` | `252` | The color of the names. |
| `DJEHUTY_MENU_DIM` | `245` | The color of the descriptions. |
| `DJEHUTY_MENU_MATCH` | `222` | The color of the part you typed. |
| `DJEHUTY_MENU_SELECTED_BG` | `61` | The color of the picked row. |
| `DJEHUTY_MENU_SELECTED_FG` | `255` | The color of the text in the picked row. |
| `DJEHUTY_SOCKET` | | Another place for the socket. |
| `DJEHUTY_APPLE_HELPER` | | Another place for the `djehuty-apple` program. |

Colors are numbers from the 256 color table.

## Providers

Apple on-device is the default on a Mac. Linux starts with `none`: no model. To change:

```sh
djehuty config set provider anthropic
djehuty key set anthropic          # paste the key; it goes to the macOS Keychain
```

| Provider | Needs | Default model |
| --- | --- | --- |
| `apple` | Apple Intelligence turned on | on-device model |
| `anthropic` | API key (`ANTHROPIC_API_KEY` or Keychain) | `claude-opus-5-6`, and `claude-haiku-5-5` for inline suggestions |
| `openai` | API key (`OPENAI_API_KEY` or Keychain) | `gpt-5-mini` |
| `claude` | the `claude` program of Claude Code, logged in. No API key | Haiku |
| `none` | nothing | no model: AI is off |
| your own | a server with the OpenAI API, or a program | you choose |

A key in the environment variable wins over the one in the Keychain. On Linux there is no Keychain, so only the variable works. See [Linux](#linux).

A local server:

```sh
djehuty config set providers.lmstudio.base_url http://localhost:1234/v1
djehuty config set providers.lmstudio.model qwen2.5-coder-7b-instruct
djehuty config set provider lmstudio
```

No model at all? Grey text from your history and the list still work. Only Ctrl-G, `ask`, `explain` and `chat` need a model. With `provider: none` they say how to add one, and nothing else changes.

### A program as the model

Djehuty can ask a program on your machine in place of a server. The program does its own login, so djehuty needs no API key.

`claude` is ready to use, when you have Claude Code:

```sh
djehuty config set provider claude
```

It runs this command for each question:

```sh
claude -p --tools "" --no-session-persistence --model haiku --safe-mode
```

- `--tools ""`: the program only answers. It can not read files or run commands.
- `--safe-mode`: it skips your `CLAUDE.md`, hooks, plugins and MCP servers. That also makes it start faster.
- An answer takes about 2 seconds on an Apple Silicon Mac. Without `--safe-mode` it took close to 5.

Another model, or another program:

```sh
djehuty config set providers.claude.command 'claude -p --tools "" --no-session-persistence --model sonnet --safe-mode'

djehuty config set providers.mine.kind cli
djehuty config set providers.mine.command 'my-program --some-flag'
djehuty config set provider mine
```

The rules for a program:

- It gets one text on its standard input: the instructions, then your question.
- What it prints on standard output is the answer. What it prints on standard error is dropped.
- The command runs with `/bin/sh -c`, so quotes and pipes work.
- Exit code 0 means it worked.

A program counts as a cloud. Djehuty can not know where it sends the text. So secrets are hidden first, inline suggestions do not use it unless `privacy.cloud_suggestions` is on, and it does not write commit messages.

## Privacy

With the default settings:

- The default model runs on your Mac. No account. No telemetry. No network.
- `djehuty doctor` prints exactly what leaves your Mac with the current settings.
- For `djehuty stats`, the shell counts the letters you took and the daemon adds them up per day. Only numbers are stored, never a command. They stay on your Mac.

With a cloud provider:

- API keys live in the macOS Keychain. Never in a file, never in a command argument. On Linux djehuty stores no key: it reads it from an environment variable.
- Before a cloud request, passwords, tokens, keys and `user:password@` URLs are replaced with `[REDACTED]`. This is a best effort filter, not a guarantee: do not paste secrets on purpose.
- **What you type at the prompt is never sent to a cloud provider**, unless you set `privacy.cloud_suggestions` to `true`. Then each suggestion also sends the folder path and your last 5 commands. With the default, inline suggestions with a cloud provider use history and built-in specs only.
- A cloud model is never told the git branch, the file names of your folder, or your changes.
- `djehuty cmd` and Ctrl-G do not tell a cloud model which folder you are in.
- The daemon reads the config once. When the config file changes, the daemon stops, and your next key press starts a new one. So a privacy setting you change by hand counts within a second or two.

With a local server:

- A program as the model (`kind: cli`, like `claude`) counts as a cloud: secrets are hidden first. Where the program sends your text is up to the program.
- A server on `localhost` counts as "on this Mac". If your local server forwards to a cloud, that promise does not hold.
- A local server is a port. It is private only while your own server holds that port. When the server is not running, another user of the machine can listen there. So secrets are hidden for a local server too, and only the Apple model gets the text as it is.
- A stored API key is not sent over plain `http://`, unless you set `api_key_env` for that provider yourself.
- A model on this Mac is also told the git branch and up to 30 file names of the folder you are in. Only plain names are told: a name with spaces, quotes or shell characters is left out.
- While you write a commit message, a model on this Mac is also told the changes that git is about to commit.

Folders you did not make (a clone, an unpacked archive):

- Djehuty runs `git status`, `git diff` and `git log` while you type, before you press Enter. Git settings of a repo can name programs. Djehuty switches those off (`core.fsmonitor`, hooks, signature checks) and does not go into submodules.
- A git filter can not be switched off from outside. In a repo whose own config has a `[filter ...]` or `[include ...]` part (git-lfs set up per repo, git-crypt), djehuty does not run git at all. There you get no changed-file rows and no commit message.
- A `.git` folder that belongs to another user is ignored.
- A file, branch or remote name is never offered in a way that changes the command: a file named `-rf` is offered as `./-rf`, a branch named `--hard` is not offered.
- Text typed into `vared` or `read` is never sent to the daemon. On the second line of a command, no text comes from a model.

What is stored:

- Commands that contain a secret, and commands that start with a space, are not remembered.
- A remembered command is stored with the folder it was typed in. That is how "this folder" works. The file stays on your Mac.
- The socket, history and config are readable only by you (modes 600 / 700).
- Model output can not send escape codes to your terminal: control bytes are removed.

## Speed

Measured on an Apple Silicon Mac.

| What | Result | Measured with |
| --- | --- | --- |
| Suggestion round trip, 20,000 commands in history | about 0.08 ms average, 0.2 ms p99 | `zig build bench -Doptimize=fast` |
| The shell shows an answer with a 40 row list | about 0.6 ms | a timer inside a real zsh line editor |
| Loading the plugin in a new shell | about 4 ms | `zig build bench -Doptimize=fast` |

- The test types lines of all kinds: commands, flags, files, git names.
- It fails when p99 goes over 10 ms, or the plugin load goes over 5 ms. CI runs it too.

Why it is fast:

- One daemon holds everything in memory. No process is started per key press.
- Files and folders the list needs are kept in memory and checked with one cheap look at the disk.
- `PATH` and `git status` are read in the background.
- The model is asked only after you stop typing for 350 ms. Nothing else waits for it.

The on-device model needs about 0.5 to 1.5 seconds to write a commit message. The bigger the change, the longer it takes. It starts while you are still on your way to the message, so you mostly do not wait:

| When | Wait for the message |
| --- | --- |
| After `git add .`, Right arrow 1.5 seconds later | about 0.03 seconds (1.6 seconds before this was added) |
| After `git add .`, Right arrow at once | about 0.4 seconds |
| A new prompt, the same changes | about 0.05 seconds |

Measured in a real shell with the on-device model, on a small change.

### How much typing it saves

`zig build replay -- ~/.zsh_history` plays your own history back. It types each of the last commands letter by letter, takes the grey text whenever it is right, and counts the key presses. It prints numbers only, never a command.

On one real history of about 22,000 commands, with the last 2,500 played back:

- 48% fewer key presses with Right arrow only.
- 53% fewer with Alt-F too.

That is a test on old commands. `djehuty stats` shows what really happened in your shell:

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

- **shown** is the number of commands where grey text from that part was on screen. **taken** is how many times you took some of it. **letters** is how much you did not have to type.
- A row of the list has no "shown": the list is on screen for nearly every line.
- Letters you took and then deleted are not counted more than the line is long.
- The numbers above are an example. Days older than 90 days are dropped.

## Other ways to install

The [README](../README.md#install) uses Homebrew. It puts the ready programs on your Mac. Update later with `brew upgrade djehuty`, then `djehuty daemon restart`.

**The ready programs, without Homebrew.** Take the newest version number from the [releases page](https://github.com/husseinAbdElaziz/djehuty/releases). Use `curl`, not the browser: macOS can block programs that a browser downloaded.

```sh
V=0.1.0
curl -LO https://github.com/husseinAbdElaziz/djehuty/releases/download/v$V/djehuty-$V-macos-universal.tar.gz
tar -xzf djehuty-$V-macos-universal.tar.gz
mkdir -p ~/.local/bin
cp djehuty-$V-macos-universal/djehuty djehuty-$V-macos-universal/djehuty-apple ~/.local/bin/
djehuty init
```

**Build it yourself.** You need Zig 0.17.1 (`brew install zig`) and the Xcode command line tools (`xcode-select --install`). It takes about 1 minute the first time, and puts djehuty in `~/.local/bin`.

```sh
git clone https://github.com/husseinAbdElaziz/djehuty.git
cd djehuty
scripts/install-local.sh
djehuty init
```

Does it say that `~/.local/bin` is not on your `PATH`? Add the line it prints to `~/.zshrc`, then open a new terminal.

- **By hand:** `zig build -Doptimize=safe --prefix ~/.local`, then `djehuty init`.
- **Without the Apple model** (an older macOS, or no Swift): add `-Dapple-helper=false`. The install script does this by itself when the helper does not build. Pick another provider then.
- **Into another folder:** `PREFIX=/some/dir scripts/install-local.sh`.

## Linux

Djehuty runs on Linux too. Two things are different from a Mac:

- **No model at the start.** The Apple model needs a Mac, so Linux starts with `provider: none`. Grey text from your history and the list work right away. AI is off until you pick a model: `djehuty init` offers Anthropic, OpenAI, a local server (LM Studio, Ollama, llama.cpp) or the `claude` program of Claude Code.
- **No Keychain.** Djehuty stores no API key on Linux. It reads the key from an environment variable. Put the line in `~/.zshenv` to keep it (in `~/.bashrc` for bash):

  ```sh
  export ANTHROPIC_API_KEY=<your key>
  ```

  `djehuty key status` shows where each key comes from. `djehuty key set` and `djehuty key delete` only work on a Mac.

You need zsh, or bash 4.4 or newer for the [small version](#bash). With the `claude` program you need no API key at all: see [a program as the model](#a-program-as-the-model).

**With Homebrew.** The same line as on a Mac: `brew install husseinAbdElaziz/tap/djehuty`.

**The ready program.** It is one file and needs nothing else from the system. The Linux archives come with every release after 0.1.0. Take the newest version number from the [releases page](https://github.com/husseinAbdElaziz/djehuty/releases). On an ARM chip use `A=aarch64`.

```sh
V=0.2.0
A=x86_64
curl -LO https://github.com/husseinAbdElaziz/djehuty/releases/download/v$V/djehuty-$V-linux-$A.tar.gz
tar -xzf djehuty-$V-linux-$A.tar.gz
mkdir -p ~/.local/bin
cp djehuty-$V-linux-$A/djehuty ~/.local/bin/
djehuty init
```

**Build it yourself.** You need Zig 0.17.1 from [ziglang.org](https://ziglang.org/download/). The steps are the same as on a Mac: clone the repository, then run `scripts/install-local.sh`.

Tested on Debian 13 with zsh 5.9.

## bash

bash can not draw grey text or a list, and a plugin can not listen to a socket there. So bash gets a small version.

What works:

| What | How |
| --- | --- |
| It learns what you run | after each command, with the folder and the exit code. zsh and bash share one history. |
| Alt-G | puts the best suggestion on the line, when the cursor is at the end. From your history and the tool specs. |
| Ctrl-G | turns the line you typed into a command, like in zsh |
| `djehuty explain` | knows the last command and its exit code |
| `djehuty ask`, `cmd`, `chat` | the model is told that the shell is bash |

Set it up with `djehuty init`. When your login shell is bash, it adds the line to `~/.bashrc` (on a Mac: `~/.bash_profile`). Or add the line yourself, as the last one:

```sh
eval "$(djehuty init bash)"
```

The keys are set with environment variables, before the djehuty line. A key is named the way `bind` reads it. `^G`, as zsh writes it, works too.

| Variable | Default | What it does |
| --- | --- | --- |
| `DJEHUTY_SUGGEST_KEY` | `\eg` (Alt-G) | The key that puts the suggestion on the line. |
| `DJEHUTY_TRANSLATE_KEY` | `\C-g` (Ctrl-G) | The key that turns English into a command. |

In vi mode a key that starts with Esc, like the default Alt-G, is not set: it would make Esc itself slow. Pick another one with `DJEHUTY_SUGGEST_KEY`.

Good to know:

- **bash 4.4 or newer.** An older bash, like the 3.2 that comes with a Mac, reads the plugin and does nothing.
- **No grey text, no list, and Alt-G does not ask the model.** The model answers later, and bash has no way to show a late answer. Ctrl-G is the way to the model.
- **Only what bash keeps in its history is learned.** bash does not tell a plugin what you typed, so the plugin reads the newest line of the bash history. A line that bash keeps out is not learned: one that starts with a blank (`HISTCONTROL=ignorespace`), a repeat of the line before (`ignoredups`), a match of `HISTIGNORE`. So a command you run 3 times in a row counts once.
- **After such a line, the last command is a guess.** `djehuty explain --rerun` then shows the command and asks before it runs it again.
- **Your old bash history is read when bash starts the daemon.** A daemon that zsh started does not read it. What you run from then on is learned in both cases.
- **Put the djehuty line last.** It adds itself to `PROMPT_COMMAND` and `PS0`. A line after it that sets one of them new takes djehuty out again.
- bash starts one small program after each command, in the background. The prompt does not wait for it.

Measured with bash 5.2 on Linux (in Docker on an Apple Silicon Mac), with `test/bench.zsh` on a fast build: loading the plugin takes about 0.5 ms, the work before each prompt about 0.8 ms. The limits are 5 ms and 2 ms.

Tested on Debian 13 with bash 5.2 and bash 4.4.

## Troubleshooting

| Problem | Fix |
| --- | --- |
| No grey text | `djehuty doctor`, then `djehuty daemon restart` |
| "the model is not available" | Turn on Apple Intelligence in System Settings, or pick another provider |
| Clash with zsh-autosuggestions | Use one of the two. Both draw grey text after the cursor. |
| Ctrl-G is taken | `export DJEHUTY_TRANSLATE_KEY='^X^G'` before the djehuty line in `~/.zshrc` |
| Tab or the arrow keys act strange with another plugin (fzf-tab ...) | Put the djehuty line last in `~/.zshrc`. Each key falls back to what it did before when no list is open. |
| No list wanted | `export DJEHUTY_MENU=0` before the djehuty line, or `djehuty config set suggest.hints false` |
| No grey text on an empty line wanted | `djehuty config set suggest.next false` |
| List colors | See the variables in [Settings](#settings). Set them before the djehuty line. |
| Grey text is hard to see | `export DJEHUTY_GHOST_STYLE='fg=244'` |

### Remove everything

1. Delete the saved keys: `djehuty key delete <provider>`.
2. Stop the daemon and remove the two programs: `djehuty daemon stop`, then `brew uninstall djehuty`. Built it yourself? `scripts/install-local.sh --uninstall` does both.
3. Delete the djehuty line from `~/.zshrc`.
4. Delete `~/.config/djehuty` and `~/.local/state/djehuty`.

## Limits of this version

- zsh on macOS and Linux, and a small version for [bash](#bash). The Apple model needs a Mac.
- The list is drawn by the shell under the cursor line. It is not a floating window. Icons are plain characters, not pictures.
- Sub-commands and flags come from 27 built-in tool specs. Other tools get files, folders, program names, and the words you typed there before.
- A commit message from the model is one subject line. Of a very big change the model sees only a part of each file.
- `explain` sees the output of a failed command only when you pipe it in, or with `explain --rerun` (which runs the command again).

## Development

Where things are:

| Folder | What is in it |
|---|---|
| `src/cli/` | one file per group of commands (`ask`, `config`, `doctor`, ...) |
| `src/daemon/` | the background process: suggestions, history on disk, git status |
| `src/menu/` | the drop-down list: one file per kind of row (files, git, ...) |
| `src/llm/` | the model providers and the HTTP code they share |
| `src/**/name.test.zig` | unit tests, next to the code they test |
| `shell/djehuty.zsh` | the zsh plugin |
| `shell/djehuty.bash` | the bash plugin |

```sh
zig build test                    # unit tests
zig build e2e                     # real daemon + real interactive zsh and bash + fake cloud server
zig build bench -Doptimize=fast   # speed limits
zig build replay -- ~/.zsh_history   # how many key presses the grey text saves on your own history (prints numbers only)
zig build test --fuzz             # fuzz the parsers
scripts/release.sh 0.1.0          # universal binary in dist/
```

### Making a release

A release is one archive with the two programs for Apple Silicon and Intel, one archive for each Linux chip (aarch64 and x86_64), and the Homebrew formula for all three. GitHub builds it when you push a tag (`.github/workflows/release.yml`).

1. Put the new version in `build.zig` and `build.zig.zon`, and commit.
2. Push a tag with a `v` in front:

   ```sh
   git tag v0.2.0
   git push origin main v0.2.0
   ```

3. Wait for the `release` run on GitHub, about 5 minutes. The release now has the archives, their checksums and `djehuty.rb`. The run also puts `djehuty.rb` into the tap, [homebrew-tap](https://github.com/husseinAbdElaziz/homebrew-tap). This is what `brew` reads, so there is nothing more to do.

- Once: the run needs a secret named `HOMEBREW_TAP_TOKEN` in this repository. Make a fine-grained token that may only write the contents of `homebrew-tap`. With no secret the release is still made, but the run ends red and `brew` does not see the new version.
- The formula is made from `packaging/djehuty.rb`. Change it there, not in the tap.
- `scripts/release.sh 0.2.0` makes the same files on your Mac, in `dist/`.
- The archive is signed ad hoc, not with an Apple Developer ID. Homebrew and `curl` do not mind. macOS can block a browser download.
