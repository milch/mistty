# CLI

`mistty-cli` controls a running Mistty instance over a local Unix-domain socket. Use it to script your terminal: spin up sessions and panes, send keystrokes, run commands, and read back pane contents.

The Homebrew cask puts `mistty-cli` on your `PATH` automatically. A source build symlinks it into `~/.local/bin` (via `just run` / `just install`).

```sh
mistty-cli --help                  # top-level help
mistty-cli session --help          # help for a noun
mistty-cli version                 # CLI, daemon and attached app versions
```

## Daemon lifecycle

Inside Mistty, `type -a mistty-cli` lists the available CLI versions. If Homebrew takes precedence, run `"$GHOSTTY_BIN_DIR/mistty-cli" daemon --help` to check the bundled one. From Terminal.app, unset `MISTTY_SOCKET` and use the CLI in the intended app's `Contents/MacOS` directory. Development and release have separate daemons.

| Goal | Command or action |
| --- | --- |
| Keep jobs running while closing the GUI | Cmd+Q |
| Inspect the owner, epoch and pane count | `mistty-cli daemon status` |
| Apply supported config changes to a running workspace | `mistty-cli config reload` |
| Start a daemon without a GUI | `mistty-cli daemon start` |
| Check what a stop will end | `mistty-cli daemon stop` asks for confirmation when windows exist. An empty daemon stops immediately. |
| Save the workspace, close all panes and quit the attached GUI | `mistty-cli daemon stop --yes` |
| Restart from a saved layout with new jobs | Reopen Mistty and choose **Restore Workspace**, or use `mistty-cli daemon start --restore` |
| Discard a saved layout at startup | Choose **Start Fresh** or use `mistty-cli daemon start --fresh` |
| Close all panes and erase recovery on stop | `mistty-cli daemon stop --yes --discard` or **Quit and End All Sessions…** |

**Run `daemon stop` from Terminal.app to read the final response.** Stopping closes every pane, including the one issuing the command if you run it inside Mistty. When closing a pane, Mistty sends `SIGHUP` to the shell and foreground process groups. After 300 ms it sends `SIGKILL` to any remaining members of those groups. Background jobs in separate process groups that ignore hangup can keep running.

Recovery uses the [restore rules](configuration.md#restorecommand--state-restoration). It starts new jobs and cannot recover unsaved changes, scrollback or connections to surviving background processes. A failed checkpoint save leaves the daemon running. The updated CLI refuses a recoverable stop of an older daemon that cannot save a populated workspace on shutdown.

## Output and IDs

Window, session, tab and pane queries print human-readable text to a terminal and **JSON when piped**. Use `--format human` or `--format json` to choose explicitly.

```sh
mistty-cli session list | jq '.[].id'
mistty-cli session list --format json
mistty-cli session list | jq '.[] | select(.attentionCount > 0)'
```

The **Attention** column (`attentionCount` in JSON) counts panes needing attention in each window, session or tab, including hidden tabs. A pane counts once if it has an unread completion, a pending notification or an agent waiting for input. Reviewing a waiting pane clears its unread flag, but it still needs attention until the agent resumes. Use `mistty-cli pane list --tab ID` to see each pane's `needsAttention`, `unread` and `status`. Listing items leaves them unread. Older servers may omit the count, shown as `-`.

Most commands take a numeric ID. Where an ID accepts `0`, that means "the active one" (active pane, active session). Many commands default to the active target when the ID is omitted.

## session

Sessions are working-directory-scoped groups of tabs.

| Command | Description |
|---|---|
| `session list` | List all sessions |
| `session get <id>` | Session details |
| `session create` | Create a session |
| `session reparent <id> --directory <path>` | Change a session's working directory (new tabs inherit it; existing panes keep their live CWD) |
| `session close <id>` | Close a session |

`session create` options: `--name <label>`, `--directory <path>`, `--exec <command>`, `--window <id>` (defaults to the focused window).

```sh
mistty-cli session create --name api --directory ~/code/api
```

## tab

| Command | Description |
|---|---|
| `tab list --session <id>` | List tabs in a session |
| `tab get <id>` | Tab details |
| `tab create --session <id>` | Create a tab |
| `tab rename <id> <new-name>` | Rename a tab |
| `tab close <id>` | Close a tab |

`tab create` options: `--name <name>`, `--exec <command>`.

## pane

| Command | Description |
|---|---|
| `pane list --tab <id>` | List panes in a tab |
| `pane get <id>` | Pane details |
| `pane active` | The currently focused pane |
| `pane create --tab <id>` | Split a tab into a new pane |
| `pane focus [<id>]` | Focus a pane (by ID, or directionally — see below) |
| `pane resize <id> --direction <dir>` | Resize a pane |
| `pane close <id>` | Close a pane |
| `pane send-keys <keys> [--pane <id>]` | Type keys into a pane |
| `pane run-command <cmd> [--pane <id>]` | Run a command in a pane |
| `pane get-text [--pane <id>]` | Read a pane's visible text |

Details:

- `pane create` options: `--tab <id>`, `--direction horizontal|vertical`.
- `pane focus` takes a pane ID, **or** `--direction left|right|up|down` with `--session <id>` (`0` = active session) to move focus relative to the current pane.
- `pane resize` options: `--direction up|down|left|right`, `--amount <n>` (default `1`).
- `pane send-keys`, `run-command`, and `get-text` default to `--pane 0` (the active pane).

```sh
# Run a build in the active pane and read the result
mistty-cli pane run-command "npm run build"
mistty-cli pane get-text | tail -n 20

# Split the active tab and focus the new pane to the right
mistty-cli pane create --tab 1 --direction horizontal
mistty-cli pane focus --direction right --session 0
```

## window

| Command | Description |
|---|---|
| `window list` | List all windows |
| `window get <id>` | Window details |
| `window create` | Open a new window |
| `window focus <id>` | Focus a window |
| `window close <id>` | Close a window |

## popup

Drives the popup windows defined in your [config](configuration.md#popup--popup-windows).

| Command | Description |
|---|---|
| `popup list` | List open popups |
| `popup open` | Open a popup |
| `popup toggle <name>` | Toggle a named popup (from config) |
| `popup close <id>` | Close a popup |

`popup open` options: `--name <name>`, `--exec <command>`, `--width <0–1>`, `--height <0–1>`, `--close-on-exit` / `--keep-on-exit`, `--session <id>`. `popup toggle` / `open` default to the active session.

```sh
mistty-cli popup toggle scratch
```

## config

| Command | Description |
|---|---|
| `config show` | Print the resolved Ghostty configuration Mistty forwards |
| `config reload` | Reload supported settings in the daemon and any attached GUI |

Run `config reload` to apply edits immediately, even while the GUI is closed. See [which settings require a restart](configuration.md#reloading).

## debug

| Command | Description |
|---|---|
| `debug state` | Print the live workspace snapshot (windows → sessions → tabs → panes) as JSON |

Useful for inspecting IDs and structure when scripting:

```sh
mistty-cli debug state | jq '.windows[].sessions[].tabs[].panes[].id'
```

## version

```sh
mistty-cli version
```

Prints the CLI version, the running `misttyd` version and the attached `Mistty.app` build. After an upgrade the GUI can be newer than the daemon that owns your jobs. With the GUI closed, the app line says `not attached`. Direct mode reports the CLI and app versions.
