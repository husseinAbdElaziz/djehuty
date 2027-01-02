<p align="center">
  <img src="docs/icon.png" alt="Djehuty icon" width="160">
</p>

# Djehuty

Shell autocomplete that learns how you work, for zsh, bash and PowerShell. It suggests the rest of your command as you type and shows a menu of what can come next. It can also turn plain English into a command. Everything runs on your machine unless you pick a cloud model.

[![CI](https://github.com/husseinAbdElaziz/djehuty/actions/workflows/ci.yml/badge.svg)](https://github.com/husseinAbdElaziz/djehuty/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

```
~/my-app ❯ git ch│eckout feature/login
             ↺ git checkout feature/login  history
             ↺ git checkout main           history
             › checkout                    Switch branches or restore files
             › cherry-pick                 Apply commits from another branch
```

`│` is the cursor. The text after it is the suggestion. Press Right arrow to accept it.

Djehuty is the Egyptian name of Thoth, the god of writing and knowledge.

## Contents

- [Features](#features)
- [Supported shells and systems](#supported-shells-and-systems)
- [Installation](#installation)
- [Usage](#usage)
- [AI models](#ai-models)
- [Privacy](#privacy)
- [Performance](#performance)
- [Troubleshooting](#troubleshooting)
- [Updating and uninstalling](#updating-and-uninstalling)
- [Documentation](#documentation)
- [Contributing](#contributing)

## Features

- Completes the command while you type, from your own history. In one test on a long history it saved about half of the key presses.
- Shows a menu with subcommands, flags, files, git branches, scripts and the URLs you used before. The shell draws it, so it works in every terminal app.
- Knows the flags of most tools, because it reads their man page. For a tool without one, run `mytool --help` once.
- Knows where you are. Suggestions change with the folder, the git project and the command you just ran, and a command that can't work here is skipped.
- Turns plain English into a command with Ctrl-G. Djehuty never runs it. You read it and press Enter yourself.
- Writes a commit message from your staged changes, and a name for a new branch.
- Answers questions and explains failed commands in the terminal, with `djehuty ask`, `djehuty explain` and `djehuty chat`.

### Examples

Git branches of the current repository:

```
~/my-app ❯ git checkout │feature/login
                      * feature/login  branch
                      ● main           current branch
                      * fix/typo       branch
```

The command you usually run next, here after `git add .`:

```
~/my-app ❯ git add .
~/my-app ❯ │git commit -m "
```

An old line with one word changed:

```
~/my-app ❯ curl api.test/users/1 -H "Accept: text/plain"
~/my-app ❯ curl api.test/users/2 │-H "Accept: text/plain"
```

A commit message for the staged changes, written by a model on your machine:

```
~/my-app ❯ git commit -m "│feat: add logout function"
```

## Supported shells and systems

Djehuty works in zsh 5.9 or newer and in bash 4.4 or newer, with the same features and one shared history. The bash that comes with macOS is 3.2, which is too old. `brew install bash` gets you a new one. There is more about bash in the [reference](docs/technical.md#bash).

| System | Default AI model | API keys |
| --- | --- | --- |
| macOS 26 or newer (Apple Silicon and Intel) | Apple on-device model | macOS Keychain |
| Linux (x86_64 and aarch64) | none, until you pick one | environment variable |
| Windows 10 and 11, PowerShell 7.4 or newer | none, until you pick one | environment variable |

Windows support is new, see [Windows](docs/technical.md#windows).

## Installation

### 1. Install

On macOS and Linux (also in WSL):

```sh
curl -fsSL https://raw.githubusercontent.com/husseinAbdElaziz/djehuty/main/scripts/install.sh | sh
```

Or with [Homebrew](https://brew.sh):

```sh
brew install husseinAbdElaziz/tap/djehuty
djehuty init
```

On Windows, in PowerShell:

```powershell
irm https://raw.githubusercontent.com/husseinAbdElaziz/djehuty/main/scripts/install.ps1 | iex
```

You can also [download a binary or build from source](docs/technical.md#installation).

`djehuty init` finds your shell and asks up to three questions: which AI model to use, the API key if that model needs one, and whether to add Djehuty to your shell's start file. Run it again any time to change the model. The install script starts it for you.

<details>
<summary>Set up zsh by hand</summary>

Add this as the last line of `~/.zshrc`:

```sh
eval "$(djehuty init zsh)"
```

</details>

<details>
<summary>Set up bash by hand</summary>

Add this as the last line of `~/.bashrc` (on macOS: `~/.bash_profile`):

```sh
eval "$(djehuty init bash)"
```

</details>

### 2. Open a new terminal

That's it. If something looks wrong, check the setup:

```sh
djehuty doctor
```

It also lists what leaves your machine with your current settings.

## Usage

### Key bindings

| Key | Action |
| --- | --- |
| Right arrow or End | Accept the inline suggestion |
| Alt-F | Accept one word of it |
| Down / Up | Move in the menu |
| Tab | Complete the current word. After Down / Up, insert the selected row. |
| Enter | Run the line as typed. After Down / Up, insert the selected row. |
| Esc | Close the menu for this command line |
| Ctrl-G | Turn the text you typed into a command |

In bash, Alt-G also inserts the best suggestion.

To give Tab back to your shell, run `djehuty config set suggest.tab shell`. You can change the Ctrl-G and Alt-G keys with [environment variables](docs/technical.md#environment-variables).

### Commands

| Command | Description |
| --- | --- |
| `djehuty ask <question>` | Answer a question. Piped text becomes part of it: `git diff \| djehuty ask review this` |
| `djehuty cmd <request>` | Turn a request in plain English into a command. Same as Ctrl-G. |
| `djehuty explain` | Explain why the last command failed, and suggest a fix |
| `djehuty chat` | Chat in the terminal |
| `djehuty stats` | Show how much Djehuty typed for you this week |
| `djehuty doctor` | Check the setup |

The [command reference](docs/technical.md#command-reference) has the full list.

## AI models

Suggestions from your history and the menu work without a model. You need one for Ctrl-G, `ask`, `explain`, `chat` and commit messages. It also helps with lines your history has no answer for.

| Provider | Runs | Needs |
| --- | --- | --- |
| `apple` (default on macOS) | on your Mac | Apple Intelligence turned on |
| `anthropic` | cloud | API key |
| `openai` | cloud | API key |
| Local server (LM Studio, Ollama, llama.cpp) | on your machine | a running server |
| `claude` | the Claude Code CLI | Claude Code, logged in. No API key. |
| `none` (default on Linux and Windows) | | nothing. AI is off. |

Switch with `djehuty init`, or directly:

```sh
djehuty config set provider anthropic
djehuty key set anthropic               # macOS: stores the key in the Keychain
export ANTHROPIC_API_KEY=<your key>     # Linux: add this line to ~/.zshenv or ~/.bashrc
```

See [AI providers](docs/technical.md#ai-providers) for local servers and other programs.

## Privacy

Djehuty has no account and no telemetry. With the default settings it doesn't use the network at all.

If you pick a cloud model:

- What you type at the prompt stays on your machine. Only what you send with Ctrl-G, `ask`, `explain` or `chat` goes to the cloud, unless you also turn on cloud suggestions. Your code changes stay too, unless you turn on `privacy.cloud_changes`.
- Staged changes are never sent. Only a model on your machine reads them.
- Passwords, tokens and keys are removed from a request before it's sent. It can miss some, so don't paste secrets on purpose.
- Your API key is kept in the macOS Keychain. On Linux and Windows it's read from an environment variable. Djehuty never writes it to a file.

More in [privacy and security](docs/technical.md#privacy-and-security).

## Performance

With 20,000 commands in your history, finding a suggestion takes about 0.08 ms. Drawing it with a 40-row menu takes about 0.6 ms, and loading the plugin adds about 4 ms to a new shell. Measured on an Apple Silicon Mac.

An AI model is much slower, so Djehuty asks it only when your history has no answer and you stopped typing. More in [performance](docs/technical.md#performance).

## Troubleshooting

| Problem | Fix |
| --- | --- |
| No suggestions | Run `djehuty doctor`, then `djehuty daemon restart` |
| Nothing happens in bash | `bash --version` must report 4.4 or newer |
| "the model isn't available" | Turn on Apple Intelligence in System Settings, or pick another provider |
| `↺: command not found`, or zsh-autosuggestions stopped working | See [zsh-autosuggestions](docs/technical.md#zsh-autosuggestions) |

There are more fixes in the [reference](docs/technical.md#troubleshooting).

## Updating and uninstalling

If you used the install script, run it again to update. With Homebrew:

```sh
brew upgrade djehuty && djehuty daemon restart     # update
djehuty daemon stop && brew uninstall djehuty      # uninstall
```

This keeps your settings, history and keys. To delete those too, see [uninstall](docs/technical.md#uninstall).

## Documentation

The [docs site](https://husseinabdelaziz.github.io/djehuty/) has everything on separate pages, with search. The [reference](docs/technical.md) has the same details in one file:

- [All settings](docs/technical.md#configuration)
- [How it works](docs/technical.md#how-it-works)
- [How it picks a suggestion](docs/technical.md#ranking)
- [Limitations](docs/technical.md#limitations)

## Contributing

Bug reports and pull requests are welcome. To build and test you need [Zig](https://ziglang.org/download/) 0.17.1:

```sh
zig build test     # unit tests
zig build e2e      # end-to-end tests, with a real shell
```

[Development](docs/technical.md#development) explains the code layout and the other build commands.

## License

[MIT](LICENSE)
