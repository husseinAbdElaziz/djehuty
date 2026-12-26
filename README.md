<p align="center">
  <img src="docs/icon.png" alt="Djehuty icon" width="160">
</p>

# Djehuty

**Shell autocomplete that learns how you work.** Inline suggestions, a completion menu and AI help for zsh and bash. Fast, private, and it runs on your machine.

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

Named after Djehuty (Thoth), the ancient Egyptian god of writing and knowledge.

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

- **Inline suggestions.** Djehuty completes the command while you type, from your own history. One key accepts it. On a real shell history this saved about half of the key presses.
- **Completion menu.** A list under the cursor shows what can come next: subcommands, flags, files, folders, git branches and scripts. It is drawn inside the terminal, so it works in every terminal app and needs no special permission.
- **Context aware.** Suggestions depend on the folder, the git project and the command you just ran. A command that cannot work here is not suggested.
- **Natural language to command.** Type what you want, press Ctrl-G, and get the command. You review it first. Djehuty never runs it for you.
- **AI in the terminal.** `djehuty ask`, `djehuty explain` and `djehuty chat` answer questions, explain a failed command, or chat. Djehuty also writes your commit message.
- **Fast and private.** A suggestion is ready in under 1 ms. No account, no telemetry. Nothing leaves your machine unless you choose a cloud model.

### Examples

Git branches of the current repository:

```
~/my-app ❯ git checkout │feature/login
                      * feature/login  branch
                      ● main           current branch
                      * fix/typo       branch
```

The command you usually run next. Here `git add .` just ran:

```
~/my-app ❯ git add .
~/my-app ❯ │git commit -m "
```

An earlier line, reused when only one word is new:

```
~/my-app ❯ curl api.test/users/1 -H "Accept: text/plain"
~/my-app ❯ curl api.test/users/2 │-H "Accept: text/plain"
```

A commit message, written by a model on your machine from the staged changes:

```
~/my-app ❯ git commit -m "│feat: add logout function"
```

## Supported shells and systems

| Feature | zsh | bash 4.4+ |
| --- | :---: | :---: |
| Learns from your history | ✓ | ✓ |
| Inline suggestions while you type | ✓ | Linux |
| Completion menu | ✓ | Linux |
| Suggestion on a key press | Right arrow | Alt-G |
| Natural language to command (Ctrl-G) | ✓ | ✓ |
| Commit messages | ✓ | Linux |
| `ask`, `explain`, `chat` | ✓ | ✓ |

zsh and bash share one history. On a Mac, bash has no inline suggestions and no menu: press Alt-G there. Details: [bash](docs/technical.md#bash).

| System | Default AI model | API keys |
| --- | --- | --- |
| macOS 26 or newer (Apple Silicon and Intel) | Apple on-device model | macOS Keychain |
| Linux (x86_64 and aarch64) | none, until you pick one | environment variable |

Djehuty works in every terminal app.

## Installation

### 1. Install

On macOS and Linux:

```sh
curl -fsSL https://raw.githubusercontent.com/husseinAbdElaziz/djehuty/main/scripts/install.sh | sh
```

Or with [Homebrew](https://brew.sh):

```sh
brew install husseinAbdElaziz/tap/djehuty
djehuty init
```

You can also [download a binary or build from source](docs/technical.md#installation).

The setup finds your shell (zsh or bash) and asks three questions: which AI model to use, the API key if the model needs one, and whether to add Djehuty to the start file of your shell. To change the model later, run `djehuty init` again.

<details>
<summary>Set up zsh by hand</summary>

Add this as the last line of `~/.zshrc`:

```sh
eval "$(djehuty init zsh)"
```

</details>

<details>
<summary>Set up bash by hand</summary>

Requires bash 4.4 or newer. The bash that ships with macOS is 3.2 and is too old.

Add this as the last line of `~/.bashrc` (on macOS: `~/.bash_profile`):

```sh
eval "$(djehuty init bash)"
```

</details>

### 2. Open a new terminal

Djehuty is ready. To check the setup:

```sh
djehuty doctor
```

It also prints exactly what leaves your machine with the current settings.

## Usage

Just type. Djehuty suggests as you go.

### Key bindings

**zsh, and bash on Linux**

| Key | Action |
| --- | --- |
| Right arrow or End | Accept the inline suggestion |
| Alt-F | Accept one word of it |
| Down / Up | Move in the menu |
| Tab | Insert the selected row, or the first one |
| Enter | Run the line as typed. After Down / Up, insert the selected row. |
| Esc | Close the menu for this command line |
| Ctrl-G | Turn the text you typed into a command |

**bash on a Mac**

| Key | Action |
| --- | --- |
| Alt-G | Insert the best suggestion |
| Ctrl-G | Turn the text you typed into a command |

The Ctrl-G and Alt-G keys can be changed: [environment variables](docs/technical.md#environment-variables).

### Commands

| Command | Description |
| --- | --- |
| `djehuty ask <question>` | Answer a question. Piped text becomes part of it: `git diff \| djehuty ask review this` |
| `djehuty cmd <request>` | Turn a request in plain English into a command. Same as Ctrl-G. |
| `djehuty explain` | Explain why the last command failed, and suggest a fix |
| `djehuty chat` | Chat in the terminal |
| `djehuty stats` | Show how much Djehuty typed for you this week |
| `djehuty doctor` | Check the setup |

Full list: [command reference](docs/technical.md#command-reference).

## AI models

Suggestions from your history and the menu need no model. A model adds natural language, `ask`, `explain`, `chat`, commit messages, and suggestions for lines your history cannot answer.

| Provider | Runs | Needs |
| --- | --- | --- |
| `apple` (default on macOS) | on your Mac | Apple Intelligence turned on |
| `anthropic` | cloud | API key |
| `openai` | cloud | API key |
| Local server (LM Studio, Ollama, llama.cpp) | on your machine | a running server |
| `claude` | the Claude Code CLI | Claude Code, logged in. No API key. |
| `none` (default on Linux) | | nothing. AI is off. |

Switch with `djehuty init`, or directly:

```sh
djehuty config set provider anthropic
djehuty key set anthropic               # macOS: stores the key in the Keychain
export ANTHROPIC_API_KEY=<your key>     # Linux: add this line to ~/.zshenv or ~/.bashrc
```

Details: [AI providers](docs/technical.md#ai-providers).

## Privacy

- **Local by default.** No account, no telemetry, no network. On macOS the default model runs on the device. On Linux AI is off until you pick a model.
- **The prompt stays local.** What you type is never sent to a cloud provider, unless you turn that on yourself.
- **Your code stays local.** Staged changes are read only by a model on your machine, to write a commit message. They are never sent to a cloud.
- **Secrets are redacted.** Passwords, tokens and keys are removed before any cloud request. This is a best effort, not a guarantee.
- **No keys in files.** API keys live in the macOS Keychain, or in an environment variable on Linux.

`djehuty doctor` prints exactly what leaves your machine. Details: [privacy and security](docs/technical.md#privacy-and-security).

## Performance

You never wait for a suggestion.

| Step | Time |
| --- | --- |
| Find a suggestion in a history of 20,000 commands | 0.08 ms |
| Draw it in the shell, with a menu of 40 rows | 0.6 ms |
| Added shell startup time | 4 ms |

Measured on an Apple Silicon Mac. A 60 Hz screen draws a frame every 16.7 ms, so the suggestion is ready long before the next one.

The AI model is slower. It is asked only after you stop typing, and only when your history has no answer. Nothing else waits for it. Details: [performance](docs/technical.md#performance).

## Troubleshooting

| Problem | Fix |
| --- | --- |
| No suggestions | Run `djehuty doctor`, then `djehuty daemon restart` |
| Nothing happens in bash | `bash --version` must report 4.4 or newer |
| "the model is not available" | Turn on Apple Intelligence in System Settings, or pick another provider |
| Conflict with zsh-autosuggestions | Use one of the two. Both draw text after the cursor. |

More: [troubleshooting](docs/technical.md#troubleshooting).

## Updating and uninstalling

If you used the install script, run it again to update. With Homebrew:

```sh
brew upgrade djehuty && djehuty daemon restart     # update
djehuty daemon stop && brew uninstall djehuty      # uninstall
```

To remove everything, with your settings, history and keys: [uninstall](docs/technical.md#uninstall).

## Documentation

[docs/technical.md](docs/technical.md) is the full reference:

- [How it works](docs/technical.md#how-it-works)
- [What it suggests](docs/technical.md#what-it-suggests) and [how it ranks](docs/technical.md#ranking)
- [Configuration](docs/technical.md#configuration)
- [AI providers](docs/technical.md#ai-providers)
- [Privacy and security](docs/technical.md#privacy-and-security)
- [Limitations](docs/technical.md#limitations)

## Contributing

Bug reports and pull requests are welcome. To build and test you need [Zig](https://ziglang.org/download/) 0.17.1:

```sh
zig build test     # unit tests
zig build e2e      # end-to-end tests, with a real shell
```

More: [development](docs/technical.md#development).

## License

[MIT](LICENSE)
