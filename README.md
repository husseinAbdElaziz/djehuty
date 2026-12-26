# Djehuty

Djehuty finishes your commands while you type. It learns how you work. For zsh on macOS and Linux. bash gets a small version with no grey text: [what works in bash](docs/technical.md#bash).

```
~/my-app ❯ git ch│eckout feature/login
             ↺ git checkout feature/login  history
             ↺ git checkout main           history
             › checkout                    Switch branches or restore files
             › cherry-pick                 Apply commits from another branch
```

`│` is the cursor. The text after it is grey. Press Right arrow and it is on the line.

Named after Djehuty (Thoth), the ancient Egyptian god of writing and knowledge.

## Why you will like it

- **You type less.** Grey text finishes the command for you. One key takes it. On a real shell history it saved about half of the key presses.
- **You do not have to remember.** A list under the cursor shows what can come next: sub-commands, flags, files, folders, git branches, scripts. Like Fig / Amazon Q, but drawn inside the terminal. So it works in every terminal app and needs no macOS permission.
- **It knows where you are.** The folder, the git project and the command you just ran change what it shows. A command that can not work here is not shown.
- **It speaks English.** Type what you want, press Ctrl-G, and get the command. It never runs it for you.
- **It is fast and private.** A suggestion is ready in under 1 ms. The default AI model runs on your Mac. Nothing leaves it.

It knows the branches of this repo:

```
~/my-app ❯ git checkout │feature/login
                      * feature/login  branch
                      ● main           current branch
                      * fix/typo       branch
```

It knows what you run next. Here `git add .` just ran, and the new line already has the next command in grey:

```
~/my-app ❯ git add .
~/my-app ❯ │git commit -m "
```

It reuses a line when only one word is new:

```
~/my-app ❯ curl api.test/users/1 -H "Accept: text/plain"
~/my-app ❯ curl api.test/users/2 │-H "Accept: text/plain"
```

It writes the commit message. The model on your Mac reads what you staged, and has the message ready when you get to the quote:

```
~/my-app ❯ git commit -m "│feat: add logout function"
```

## Install

You need macOS 26 or newer, zsh (the default shell on a Mac) and [Homebrew](https://brew.sh).

1. Install it. Nothing is built on your Mac, so this takes a few seconds.

   ```sh
   brew tap husseinAbdElaziz/djehuty https://github.com/husseinAbdElaziz/djehuty
   brew install djehuty
   ```

2. Set it up. It asks 3 questions and adds one line to `~/.zshrc`.

   ```sh
   djehuty init
   ```

3. Open a new terminal and start typing.

Something is off? `djehuty doctor` checks the setup.

No Homebrew, or you want to build it yourself? See [other ways to install](docs/technical.md#other-ways-to-install).

On Linux? See [Linux](docs/technical.md#linux).

## Use it

Just type. These keys do the rest:

| Key | What it does |
| --- | --- |
| Right arrow or End | takes the grey text |
| Alt-F | takes one word of the grey text |
| Down / Up | moves in the list |
| Tab | puts the picked row (or the first one) on the line |
| Enter | runs the line as typed. After Down / Up, it takes the picked row instead. |
| Esc | closes the list for this command line |
| Ctrl-G | turns the English you typed into a command. You review it, then press Enter. |

You can also ask it:

| Command | You get |
| --- | --- |
| `djehuty ask how do I undo the last commit` | a short answer |
| `djehuty explain` | why the last command failed, and the fix |
| `djehuty chat` | a chat in the terminal |

More: [everything it can suggest](docs/technical.md#what-it-suggests).

## How fast is it

You never wait for it.

| Step | Time |
| --- | --- |
| Find a suggestion in a history of 20,000 commands | 0.08 ms |
| Show it in the shell, with a list of 40 rows | 0.6 ms |
| Extra time to open a new terminal | 4 ms |

A 60 Hz screen draws a new picture every 16.7 ms. The suggestion is ready long before that.

The AI model is slower. So it is asked only when you stop typing, and only when your history has no answer. Nothing else waits for it.

Measured on an Apple Silicon Mac. More: [how it is measured](docs/technical.md#speed).

`djehuty stats` shows how many letters it typed for you this week.

## Is it private

- The default AI model runs on your Mac. No account. No tracking. No network.
- What you type at the prompt is never sent to a cloud, unless you turn that on yourself.
- Your code changes are read only by a model on your Mac, to write a commit message. They are never sent to a cloud.
- API keys live in the macOS Keychain, never in a file.
- `djehuty doctor` prints exactly what leaves your Mac.

More: [all privacy details](docs/technical.md#privacy).

## Use another AI model

The default is the Apple on-device model. It needs Apple Intelligence turned on.

Djehuty also works with Anthropic, OpenAI, and local servers like LM Studio, Ollama and llama.cpp:

```sh
djehuty config set provider anthropic
djehuty key set anthropic
```

Have [Claude Code](https://claude.com/claude-code)? Djehuty can ask the `claude` program. No API key:

```sh
djehuty config set provider claude
```

No model at all? Grey text from your history and the list still work. `djehuty config set provider none` turns AI off. On Linux that is the default.

More: [all providers and models](docs/technical.md#providers).

## Problems

| Problem | Fix |
| --- | --- |
| No grey text | `djehuty doctor`, then `djehuty daemon restart` |
| "the model is not available" | Turn on Apple Intelligence in System Settings, or pick another provider |
| Clash with zsh-autosuggestions | Use one of the two. Both draw grey text after the cursor. |

More: [all fixes, colors and switches](docs/technical.md#troubleshooting).

## Update or remove

```sh
git pull && scripts/install-local.sh     # update. Then open a new terminal.
scripts/install-local.sh --uninstall     # remove
```

More: [remove everything](docs/technical.md#remove-everything).

## Technical details

[docs/technical.md](docs/technical.md) has the rest: how it works, how it picks a suggestion, every setting, the limits of this version, and how to work on the code.

## License

MIT
