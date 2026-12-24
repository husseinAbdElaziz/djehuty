# Djehuty

AI help in your terminal. Fast. Private by default. Written in Zig.

Named after Djehuty (Thoth), the ancient Egyptian god of writing and knowledge.

- **A drop-down list under the cursor**, like Fig / Amazon Q: sub-commands, flags, files, folders, git branches, `package.json` scripts and programs, each with a short description. It is drawn inside the terminal, so it works in every terminal app and needs no macOS permission.
- **Grey suggestions while you type**, from your history, from built-in knowledge of 27 tools (git, docker, kubectl, npm, brew ...), and from a model.
- **Ctrl-G** turns plain English into a command. It never runs it for you.
- **`djehuty ask`**, **`explain`** and **`chat`** for questions and failed commands.
- **Runs on the Apple on-device model by default.** Nothing leaves your Mac.
- Also works with Anthropic, OpenAI, and any local server that speaks the OpenAI API (LM Studio, Ollama, llama.cpp).

## Install

Needs macOS 26 or newer, zsh, Zig 0.17.1 and the Xcode command line tools.

```sh
zig build -Doptimize=safe --prefix ~/.local
djehuty init
```

`djehuty init` asks 3 questions, then adds one line to `~/.zshrc`. Open a new terminal after it.

Check the setup any time:

```sh
djehuty doctor
```

## Use

| You do | You get |
| --- | --- |
| Type `git ch` | grey `eckout`, and a list under the cursor: `checkout`, `cherry-pick`, ... |
| Press Down / Up | move in the list |
| Press Tab | the picked row (or the first one) goes on the line |
| Press Enter | runs the line as typed. After Down / Up, it takes the picked row instead. |
| Press Esc | closes the list for this command line |
| Type `git checkout `, `cd `, `cat src/`, `npm run ` | branches, folders, files, scripts |
| Type `git push ` | grey `origin`. After it, grey name of the branch you are on. |
| Type `git add ` | the files git sees as changed |
| Type `gco `, `gp ` or any other alias | the list of the real command (`git checkout`, `git push`) |
| Type `ssh `, `make ` | hosts from `~/.ssh/config`, targets from the `Makefile` |

Each row has an icon for what it is (`›` sub-command, `-` flag, `▸` folder, `·` file, `●` current branch, `↺` history). The part you already typed is colored, the picked row is marked, and a bar on the right shows where you are in a long list. The list filters at once as you type.

What you used last comes first: whole lines from your history on top, then the other rows by last use.
| Press Right arrow or End | the grey text is accepted |
| Press Alt-F | one word of the grey text is accepted |
| Type `find files bigger than 1 GB`, press Ctrl-G | the line becomes a real command. You review it, then press Enter. |
| `djehuty ask how do I undo the last commit` | a short answer |
| `git diff \| djehuty ask review this` | piped text becomes part of the question |
| `djehuty explain` | why the last command failed, and the fix |
| `make 2>&1 \| djehuty explain` | the same, with the real error output |
| `djehuty chat` | a chat in the terminal |

## Providers

Apple on-device is the default. To change:

```sh
djehuty config set provider anthropic
djehuty key set anthropic          # paste the key; it goes to the macOS Keychain
```

| Provider | Needs | Default model |
| --- | --- | --- |
| `apple` | Apple Intelligence turned on | on-device model |
| `anthropic` | API key (`ANTHROPIC_API_KEY` or Keychain) | `claude-opus-5-6`, and `claude-haiku-5-5` for inline suggestions |
| `openai` | API key (`OPENAI_API_KEY` or Keychain) | `gpt-5-mini` |
| your own | a server with the OpenAI API | you choose |

A local server:

```sh
djehuty config set providers.lmstudio.base_url http://localhost:1234/v1
djehuty config set providers.lmstudio.model qwen2.5-coder-7b-instruct
djehuty config set provider lmstudio
```

All settings, with comments: `djehuty config show`. The file is `~/.config/djehuty/config.yaml`.

## Privacy

- The default model runs on your Mac. No account. No telemetry. No network.
- API keys live in the macOS Keychain. Never in a file, never in a command argument.
- Before a cloud request, passwords, tokens, keys and `user:password@` URLs are replaced with `[REDACTED]`. This is a best effort filter, not a guarantee: do not paste secrets on purpose.
- **What you type at the prompt is never sent to a cloud provider**, unless you set `privacy.cloud_suggestions` to `true`. Then each suggestion also sends the folder path and your last 5 commands. With the default, inline suggestions with a cloud provider use history and built-in specs only.
- A server on `localhost` counts as "on this Mac": nothing is hidden for it. If your local server forwards to a cloud, that promise does not hold.
- Commands that contain a secret, and commands that start with a space, are not remembered.
- The socket, history and config are readable only by you (modes 600 / 700).
- Model output can not send escape codes to your terminal: control bytes are removed.
- `djehuty doctor` prints exactly what leaves your Mac with the current settings.

## How it works

```
zsh plugin  --unix socket-->  djehuty daemon  -->  history + specs   (about 0.05 ms)
                                              -->  model, after you pause typing
djehuty ask / cmd / explain / chat  -->  provider (Apple helper, or HTTPS)
```

- One small daemon per user. It starts by itself and holds history and the model session.
- The plugin talks to it over a socket. No process is started per key press.
- The Apple model is reached through `djehuty-apple`, a small Swift program (the model has no C API).

## Speed

Measured on an Apple Silicon Mac with `zig build bench -Doptimize=fast`:

- Suggestion round trip with 20,000 commands in history: about 0.04 ms average, 0.05 ms p99.
- Loading the plugin in a new shell: about 1 ms.

## Troubleshooting

| Problem | Fix |
| --- | --- |
| No grey text | `djehuty doctor`, then `djehuty daemon restart` |
| "the model is not available" | Turn on Apple Intelligence in System Settings, or pick another provider |
| Clash with zsh-autosuggestions | Use one of the two. Both draw grey text after the cursor. |
| Ctrl-G is taken | `export DJEHUTY_TRANSLATE_KEY='^X^G'` before the djehuty line in `~/.zshrc` |
| Tab or the arrow keys act strange with another plugin (fzf-tab ...) | Put the djehuty line last in `~/.zshrc`. Each key falls back to what it did before when no list is open. |
| No list wanted | `export DJEHUTY_MENU=0` before the djehuty line, or `djehuty config set suggest.hints false` |
| List colors | Numbers from the 256 color table: `DJEHUTY_MENU_BG=236`, `DJEHUTY_MENU_FG=252`, `DJEHUTY_MENU_DIM=245` (descriptions), `DJEHUTY_MENU_MATCH=222` (the part you typed), `DJEHUTY_MENU_SELECTED_BG=61`, `DJEHUTY_MENU_SELECTED_FG=255`. Rows: `DJEHUTY_MENU_ROWS=8`. Set them before the djehuty line. |
| Grey text is hard to see | `export DJEHUTY_GHOST_STYLE='fg=244'` |

Remove everything: delete the djehuty line from `~/.zshrc`, run `djehuty daemon stop`, then delete `~/.config/djehuty`, `~/.local/state/djehuty`, and the keys with `djehuty key delete <provider>`.

## Limits of this version

- macOS and zsh only.
- The list is drawn by the shell under the cursor line. It is not a floating window. Icons are plain characters, not pictures.
- Sub-commands and flags come from 27 built-in tool specs. Other tools get files, folders and program names.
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

```sh
zig build test                    # unit tests
zig build e2e                     # real daemon + real interactive zsh + fake cloud server
zig build bench -Doptimize=fast   # speed limits
zig build test --fuzz             # fuzz the parsers
scripts/release.sh 0.1.0          # universal binary in dist/
```

## License

MIT
