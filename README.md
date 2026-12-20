# Mistty

A native macOS terminal built on [libghostty](https://github.com/ghostty-org/ghostty), with tmux-style session management built in. Sessions, tabs, split panes, and a fuzzy switcher live inside the terminal — no separate multiplexer to run, configure, or keep alive.

The same, GPU-accelerated rendering engine you are used to from Ghostty. Mistty wraps it in a SwiftUI shell that organizes your work into a tree of windows, sessions, tabs, and panes you can drive entirely from the keyboard or script from the command line.

> Requires macOS 14 (Sonoma) or later on Apple Silicon.

## Features

- **Session manager** (`Cmd+J`) — one fuzzy palette over your open sessions, recent directories (via [zoxide](https://github.com/ajeetdsouza/zoxide)), and SSH hosts from `~/.ssh/config`. Type a few letters, hit return, and you're in the right place.
- **Sessions, tabs, and split panes** — a working-directory-scoped session holds tabs; tabs hold split panes. Standard terminal multiplexing without tmux.
- **Sidebar** (`Cmd+S`) — a persistent tree of your sessions and tabs.
- **Popups** — launch TUIs like `lazygit` or quick commands you run all the time by binding them to a keyboard shortcut.
- **Window mode** (`Cmd+X`) — a modal layer for moving, resizing, zooming, and rearranging panes with single keystrokes, plus one-key standard layouts.
- **Copy mode** (`Cmd+Shift+C`) — vim-style keyboard navigation, selection, search, and link/path hints for yanking or opening without the mouse. Also try **yank mode** (`Cmd+Shift+V`) or **copy mode** (`Cmd+Shift+O`) to copy or open text shaped like numbers, URLs, paths, and more, with a few keystrokes.
- **State restoration** — relaunch and your sessions, tabs, panes, and working directories come back; allow-listed programs (nvim, ssh, …) relaunch too. Configure restoration strategies like passing environment variables, or repeating the previous arguments.
- **CLI control** (`mistty-cli`) — script sessions, tabs, and panes; send keys, run commands, and read pane text over a local socket.
- **Configurable** — a single TOML file at `~/.config/mistty/config.toml`, plus full passthrough to any [Ghostty option](https://ghostty.org/docs/config/reference).
- **Attention** — jump to panes across windows when an agent needs input or finishes a turn, or when a program sends an OSC 9 or 777 notification.

## Install

### Homebrew (recommended)

```sh
brew install --cask milch/mistty/mistty
```

This installs `Mistty.app` and puts the `mistty-cli` tool on your `PATH`.

It is recommended to install [zoxide](https://github.com/ajeetdsouza/zoxide) to populate recent directories in the session manager:

```sh
brew install zoxide
```

### Build from source

See [Building from source](docs/user-guide/installation.md#building-from-source) — you'll need Xcode, [Nix](https://nixos.org/download/) (for the pinned Zig that builds libghostty), and [just](https://github.com/casey/just).

## Quick start

Launch Mistty and you get one window with a single session, tab, and pane. From there:

| Shortcut                | Action                                                             |
| ----------------------- | ------------------------------------------------------------------ |
| `Cmd+J`                 | Session manager — jump to a session, recent directory, or SSH host |
| `Cmd+Shift+J`           | Review pending Attention items                                    |
| `Cmd+T`                 | New tab                                                            |
| `Cmd+D` / `Cmd+Shift+D` | Split pane right / down                                            |
| `Cmd+X`                 | Window mode — move, resize, zoom, and lay out panes                |
| `Cmd+Shift+C`           | Copy mode — keyboard scrollback, selection, and link hints         |
| `Cmd+S`                 | Toggle the sidebar                                                 |
| `Cmd+1`…`Cmd+9`         | Focus tab N (`Ctrl+1`…`9` focus session N)                         |

Every shortcut is rebindable. The [keyboard shortcuts reference](docs/user-guide/keyboard-shortcuts.md) lists them all.

## Agent status and attention

The sidebar and `Cmd+J` show Attention across Mistty windows. Each window's Sessions section stays local. Click a sidebar row or a notification banner, or select an Attention result in the picker, to focus the originating split. Press `Cmd+Shift+J` to open a searchable list of pending Attention items. If only one item is pending, Mistty focuses it directly. In `Cmd+J`, start a search with `is:waiting` to show agents waiting for input. Add more terms to narrow the results, for example `is:waiting codex`.

A pane can show an agent's status alongside an unread terminal notification. Viewing the pane acknowledges unread notifications and completions. A waiting item stays in Attention until the agent leaves the waiting state. A reviewed completion still shows Done on its pane until the agent starts work again or exits.

When Mistty resumes a conversation, it keeps Done and whether you reviewed it. Unread completions return to Attention. Working and Waiting appear again only when the agent reports them. Terminal notifications clear on relaunch.

The bottom toolbar shows nonzero agent counts across all windows and a bell count for notification rows. It hides shortcut hints first and then count labels as the window narrows. Switch opens the session picker. Review follows the same behavior as `Cmd+Shift+J` and is disabled when Attention is empty.

Add or update these entries in `~/.config/mistty/config.toml`. The values shown are the defaults. Set `show = false` under `[ui.toolbar]` to hide the bottom toolbar. The sidebar and keyboard shortcuts stay available.

```toml
[ui.toolbar]
show = true

[shortcuts]
next_attention = "cmd+shift+j"

[integrations]
claude = true
codex = true
```

### Claude Code and Codex

For new shells, Mistty puts the enabled wrappers on `PATH`. Each switch controls its own automatic wrapper. Open a new shell after changing either setting. Existing shells keep their current `PATH`, and an agent already running keeps the integration it started with. Shell aliases, functions, and later edits to `PATH` can take precedence. In Fish under nix-darwin, startup can reset `PATH` and `XDG_DATA_DIRS` before Fish loads the bundled Ghostty vendor integration. If the vendor integration is skipped, source it in your Fish configuration or use the explicit wrapper paths below.

Run either wrapper explicitly in a Mistty pane even when its automatic entry is disabled.

```sh
"$MISTTY_BIN_DIR/claude" --resume
"$MISTTY_BIN_DIR/codex" resume --last
MISTTY_REAL_CODEX=/absolute/path/to/codex "$MISTTY_BIN_DIR/codex"
```

`MISTTY_REAL_CLAUDE` and `MISTTY_REAL_CODEX` select an absolute path to the underlying executable for that invocation. The wrappers support local interactive launches and resumes. Headless commands such as `claude --print` and `codex exec`, remote connections, and nested agents run without automatic tracking.

When Mistty restores a workspace or reopens a closed window, each tracked foreground agent resumes its own conversation in the saved directory. Two splits in the same directory can resume different conversations. Mistty uses the session UUID reported by the hooks and launches the bundled wrapper again. Codex resumes with `--no-daemon` so hooks stay tied to the pane. Without a valid session UUID, the usual [restore rules](docs/user-guide/configuration.md#restorecommand--state-restoration) apply.

- Claude Code loads Mistty's bundled plugin alongside your settings and hooks. Waiting for permissions and multiple-choice questions requires a recognized native or Homebrew installation at version 2.1.335 or later. Older versions and unrecognized executable paths skip automatic waiting for both.
- Codex receives Mistty's hooks as per-invocation configuration. Trusted hooks report session activity, turn completion, and waiting for tool approval. A `-c` or `--config` entry that defines an event takes precedence for that event. An override of `hooks.Interrupt`, `hooks.PostToolUse`, or `hooks.Stop` also disables Mistty’s automatic permission waiting for that launch. Review new or changed Mistty hooks in Codex's startup prompt or with `/hooks`. Codex remains usable if you skip or decline trust. If Codex uses a shared background server, launch it with `--no-daemon` for pane tracking. Mistty accepts reports from the process started in the pane.

Development builds log hook decisions and pane status changes to the macOS unified log. To inspect the last ten minutes without collecting prompts, answers, or terminal text, run

~~~sh
/usr/bin/log show --last 10m --predicate 'subsystem == "com.mistty.app.dev" AND category == "Agent"'
~~~

### Reporting and querying pane status

A foreground script can set status with `mistty-cli pane status`. Run it inside a Mistty pane to target that pane by default, or pass `--pane` with a pane ID. Status values are `working`, `needs-input`, `done`, and `idle`. Status belongs to the pane's live foreground job. Query a pane by ID or list the panes in a tab. The responses include agent and status when present as well as unread and attention flags and available notification details.

```sh
mistty-cli pane status needs-input
mistty-cli pane status working --pane 12
mistty-cli pane get 12 --format json
mistty-cli pane list --tab 3 --format json
```

## Documentation

The [**user guide**](docs/user-guide/README.md) covers everything in depth:

- [Installation](docs/user-guide/installation.md) — Homebrew, zoxide, and building from source
- [Getting started](docs/user-guide/getting-started.md) — windows, sessions, tabs, panes, and the session manager
- [Keyboard shortcuts](docs/user-guide/keyboard-shortcuts.md) — every binding, plus window mode
- [Copy mode](docs/user-guide/copy-mode.md) — vim-style navigation and link hints
- [Configuration](docs/user-guide/configuration.md) — the full `config.toml` reference
- [CLI](docs/user-guide/cli.md) — scripting Mistty with `mistty-cli`

A fully-commented sample config lives at [`docs/config-example.toml`](docs/config-example.toml). There's also a [Neovim smart-splits integration](docs/integrations/neovim-smart-splits.md) for seamless vim ↔ pane navigation.

## Development

| Command                 | Description                                            |
| ----------------------- | ------------------------------------------------------ |
| `just setup`            | Initialize submodules (first-time)                     |
| `just build-libghostty` | Build libghostty from the vendored Ghostty (needs Nix) |
| `just build`            | Build the app (debug)                                  |
| `just run`              | Build, install to `/Applications`, and launch          |
| `just test`             | Run the test suite                                     |
| `just fmt`              | Format Swift sources                                   |
| `just info`             | Show project info                                      |

Run `just --list` for the full set. The architecture and contributor notes live in [`docs/user-guide/installation.md`](docs/user-guide/installation.md) and the design docs under [`docs/`](docs/).

## License

[MIT](LICENSE).
