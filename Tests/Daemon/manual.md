# Mistty daemon mode · manual test plan

Allow about 35–45 minutes for the core checks. Use a Mac with a physical keyboard and mouse or trackpad. Run the clipboard checks first. Use the system pasteboard for the manual run to check integration with other apps.

Record the build, commit and local changes, macOS version, hardware, keyboard input sources and test date. Mark each case **Pass**, **Fail** or **Skipped**. For failures, include the case ID, steps, expected and observed results, and whether the failure repeats. Use synthetic data throughout.

See [verification results](#verification-on-2026-12-20) for the isolated run and remaining manual checks.

## Prepare a disposable workspace

Use a separate macOS test account with an empty Mistty config and no saved sessions. This plan changes the system clipboard, clears scrollback and ends jobs. A separate Git worktree shares the account's dev daemon with other dev builds. Stop if you see somebody else's workspace. Keep the test account logged in throughout.

Build with `just bundle` from the daemon worktree. Make the resulting `build/Mistty-dev.app` available to the test account. Use Terminal.app as the **control shell** throughout. Adjust the first line to the bundle you built.

```sh
app="$PWD/build/Mistty-dev.app"
cli="$app/Contents/MacOS/mistty-cli"
unset MISTTY_SOCKET
type -a mistty-cli
"$cli" daemon --help
"$cli" daemon status
```

- [x] **M01 · CLI selection.** The bundled CLI lists `start`, `status` and `stop`. An unavailable daemon is expected before first launch. If one is running, verify its identity before proceeding. An older Homebrew CLI may win on `PATH`. Record that separately and keep using `"$cli"` in Terminal.app.
- In the clean account, create `~/.config/mistty/config.toml` with the following contents. Leave `ghostty.conf` absent. Omitting `[daemon]` exercises the default.

```toml
allow_clipboard_read = "prompt"

[ghostty]
copy-on-select = "clipboard"
clipboard-read = "ask"
clipboard-write = "ask"
env = "MISTTY_QA=before"

[[popup]]
name = "qa"
command = "/bin/zsh"
shortcut = "Cmd-G"
```

- [x] **M02 · First launch.** Run `open "$app"`. Use Cmd+J to create a session, or run `"$cli" session create --name qa` in Terminal.app once the first window opens. Record `"$cli" daemon status`, including PID and epoch. In a Mistty pane run the block below. Expect `before` and a working bundled daemon command. Compare the first `type -a` entry with the bundled path.

```sh
type -a mistty-cli
"$GHOSTTY_BIN_DIR/mistty-cli" daemon --help
echo "$MISTTY_QA" "$MISTTY_PANE_ID" "$MISTTY_PANE_INSTANCE"
echo "$$"; tty
```

## Real clipboard and keyboard

Create `~/mistty-qa.py` in the test account with the following code. Run it from a foreground Mistty shell. It replaces the clipboard with synthetic text on each run. It reports only a result or a byte count. Type verification commands by hand so copying from this document does not replace the test data. Have Python 3, Neovim and a second Mistty window available.

```python
import os, select, subprocess, sys, termios, time, tty

mode = sys.argv[1]
assert mode in ("read", "write", "late", "paste", "large")
seed = {"large": b"x" * 262145, "paste": b"abc"}.get(mode, b"qa")
subprocess.run(["pbcopy"], input=seed, check=True)
if mode in ("write", "late"):
    if mode == "late":
        time.sleep(8)
    os.write(1, b"\x1b]52;c;YQ==\x07")
    time.sleep(17)
    print("unchanged" if subprocess.check_output(["pbpaste"]) == seed else "changed")
    sys.exit()

saved = termios.tcgetattr(0)
data = bytearray()
try:
    tty.setraw(0)
    if mode == "read":
        os.write(1, b"\x1b]52;c;?\x07")
    else:
        os.write(1, b"Press Cmd+V once within 8 seconds\r\n")
    end = time.monotonic() + (18 if mode == "read" else 8)
    while select.select([0], [], [], max(0, end - time.monotonic()))[0]:
        chunk = os.read(0, 8192)
        if not chunk:
            break
        data.extend(chunk)
        if mode == "read" and data.endswith(b"\x07"):
            break
finally:
    termios.tcsetattr(0, termios.TCSADRAIN, saved)
if mode == "read":
    print({b"\x1b]52;c;cWE=\x07": "allowed",
           b"\x1b]52;c;\x07": "denied"}.get(bytes(data), "unexpected reply or timeout"))
else:
    print(len(data), "bytes")
```

Use `python3 ~/mistty-qa.py MODE` for the cases below. Choose once-only decisions unless instructed. The broker expires prompts after 15 seconds. During a prompt, use another window to check that other panes remain responsive.

- [ ] **M02a · Local Network after GUI quit.** From a Mistty pane, run `git ls-remote <LAN-repository> HEAD` against a reachable local server and allow Mistty access if prompted. Record `echo $$` and the daemon PID. Quit with Cmd+Q. From Terminal.app, check that `launchctl print "gui/$(id -u)/com.mistty.app.dev.misttyd"` still shows that PID. Reopen Mistty and repeat the Git command in the same pane. Expect the original shell and daemon PIDs and a successful Git response without another prompt.

- [x] **M03 · Mouse and keyboard copy.** Print `printf 'alpha café 🌊 omega\n'`. Drag across `café 🌊` with the mouse. Type `pbpaste` in Terminal.app and check the exact selection. Repeat using Edit → Copy. Expect no program permission sheet. Enter copy mode with Cmd+Shift+C, search backward with `?alpha` and Return, then use `V` and `y`. Verify the intended line was copied. Exit copy mode with Esc.
- [x] **M04 · Read permission.** Run `read` once for **Deny Once** and once for **Allow Once**. Expect one sheet identifying the foreground Python executable each time and the corresponding `denied` or `allowed` result. Repeat with **Allow in This Session**. A new invocation in this session succeeds silently. A different session prompts. Choose **Deny Once** there. Quit with Cmd+Q, reopen via `open "$app"` and repeat in the original session. It must prompt again.
- [x] **M05 · Write permission and foreground identity.** Run `write`. Choose **Deny** and expect `unchanged`. Repeat with **Allow Once** and expect `changed` and `pbpaste` equal to `a`. In `nvim --clean -n -i NONE` run `:lua io.stdout:write("\027]52;c;YQ==\007"); io.stdout:flush()`. The sheet must identify Neovim. Deny and exit with `:q!`.
- [x] **M06 · Timeout and detach.** Leave a `write` prompt unanswered for 17 seconds. Expect dismissal and `unchanged`. Run `late`, immediately press Cmd+Q, wait 26 seconds, then reopen. Expect `unchanged` and no replayed sheet. Repeat by force-quitting only the GUI while a `write` prompt is open. Wait 18 seconds and reopen. Expect `unchanged` and no pending prompt.
- [x] **M07 · Policy overrides.** Change both clipboard keys under `[ghostty]` to `"deny"`. Run `"$cli" config reload` in Terminal.app. Expect `read` to report `denied` and `write` to report `unchanged` without prompts. Repeat with those two keys removed from TOML and `clipboard-read = deny` and `clipboard-write = deny` on separate lines in `~/.config/mistty/ghostty.conf`. Restore the original TOML, clear the test overrides in `ghostty.conf` and reload.
- [x] **M08 · Oversized paste.** Run `paste` and press Cmd+V once. Expect `3 bytes`. Run `large` and press Cmd+V once. Expect a legible **Paste too large** sheet naming the 256 KiB limit and `0 bytes` after dismissal. Repeat `paste` to confirm recovery. Do not type other keys during either measurement.
- [x] **M09 · IME, focus and popup.** Split with Cmd+D. Compose text with a second input source, commit it once and verify it appears only in the focused split. Repeat with a composition cancelled before switching focus. Open the popup with Cmd+G, record `echo $$`, paste a short token and hide it. The underlying pane must receive no popup input. Reveal the popup and check its PID and text. Hide it again.

## Live sessions and terminal behavior

- [x] **M10 · Quit and forced quit.** Create two windows, two sessions, multiple tabs and a split. Record shell PID, TTY and pane instance in each test pane using M02. In one pane run `nvim --clean -n -i NONE`, record `:echo getpid()`, then type `imisty` without saving or leaving Insert mode. In another pane run the counter below. Cmd+Q, wait five seconds and check `"$cli" daemon status` and `"$cli" window list` in Terminal.app. Reopen and repeat using macOS Force Quit on **Mistty-dev** only.

```sh
i=0; while true; do printf 'tick-%05d\n' "$i"; i=$((i+1)); sleep 1; done
```

Expect the same daemon epoch, process identities, layout, active tabs, popup shell and uninterrupted counter. Check recent ticks for gaps or repeats. Shrink the editor pane, type `proof`, then grow it. Expect `mistyproof`, Insert mode on the last row and no shell history on the alternate screen. Exit with Esc then `:q!` and check shell scrollback. Stop the counter with Ctrl+C. Selection, search position and scroll position may reset on reconnect.

- [x] **M11 · Detached CLI and Attention.** In a pane run `sleep 10; printf '\033]9;qa-finished\007'`, switch to another tab and Cmd+Q. From Terminal.app run `"$cli" session list` and `"$cli" tab create --session ID --name detached` using a real session ID. Wait 12 seconds. Reopen and check that the new tab appears once. Cmd+Shift+J should reach the originating pane, and viewing it should clear the unread item. With notifications permitted and Focus off, repeat with the GUI open in the background and verify banner navigation.
- [x] **M12 · Close versus quit.** Close a disposable split with Cmd+W. Confirm its PID disappears using `ps -p PID` from Terminal.app. The sibling shell must survive. Close a disposable window with Cmd+Shift+W and reopen with Cmd+Shift+T. Expect new jobs for that window. Unrelated panes keep their identities.
- [x] **M13 · Theme and scrollback.** Print `seq 1 500` and scroll back to the start. Add `theme = "3024 Day"` under `[ghostty]` and `scrollback_lines = 0` at the top level. Run `"$cli" config reload`. Check the visible pane, a previously hidden tab and a new pane. Expect the light theme and no old scrollback. Generate more lines and verify the limit still applies after Cmd+Q and reopen. Restore the original config and reload.
- [x] **M14 · Sustained output.** Split the window. Run the following command in one side while typing, selecting and scrolling in the other. Expect responsive input, a final `finished` line and no reconnect banner or lost keystrokes. Record stalls and CPU for both Mistty and misttyd in Activity Monitor. For repeatable numbers run `just daemon-profile` from the worktree separately and retain the `PASS sustained` rows.

```sh
python3 - <<'PY'
import sys, time
for _ in range(4000):
    sys.stdout.write(("x" * 62 + "\n") * 128)
    sys.stdout.flush()
    time.sleep(.001)
print("finished")
PY
```

## Configuration and full restart

- [x] **M15 · Detached config change, review #10.** Record the active pane instance and Cmd+Q. In the test TOML rename the popup from `qa` to `qa-after`, set `font_size = 15` at top level and change the environment entry to `env = "MISTTY_QA=after"`. Reopen without an explicit reload. Expect the new font, the same pane instance and `before` in the original shell. Run `"$cli" popup toggle qa-after` from Terminal.app. Expect the new popup to open. Hide it by toggling again. In a new tab, `echo "$MISTTY_QA"` should print `after`.
- [x] **M16 · Full restart with recovery.** This closes all panes and ends their shells and foreground jobs. Save work and use only the test account. Rename the popup to `qa-restart` and change the environment entry to `env = "MISTTY_QA=restart"` without reloading. Record the window, session and split layout plus shell PIDs and pane instances. Choose **Quit and End All Sessions…** and cancel. Verify the jobs still run. Leave the GUI open.

In Terminal.app, run these commands and verify the test daemon's identity and counts. The second command should require confirmation and leave the GUI attached.

```sh
"$cli" daemon status
"$cli" daemon stop
```

Run the confirmed stop **inside a Mistty test pane** using the matching CLI. Expect the GUI to quit without a connection-lost banner. The shell running the command ends too.

```sh
"$GHOSTTY_BIN_DIR/mistty-cli" daemon stop --yes
```

Back in Terminal.app, `"$cli" daemon status` should report no daemon. Run `open "$app"` and choose **Restore Workspace**. Verify the saved layout, a new epoch, new pane instances and new shell PIDs. In a shell, `echo "$MISTTY_QA"` should print `restart`. From Terminal.app, `"$cli" popup toggle qa-restart` should open the renamed popup without a reload. Unsaved buffers and scrollback are outside cold recovery.

- [x] **M16a · Start fresh.** With only test jobs running and the app open, run `"$cli" daemon stop --yes` from Terminal.app. Check the GUI quits. Relaunch and choose **Start Fresh**. No old sessions should return.
- [x] **M16b · Explicit discard.** Create a disposable session. Run `"$cli" daemon stop --yes --discard` from Terminal.app. Relaunch. Expect no recovery prompt and no old sessions. Repeat via **Quit and End All Sessions…** and confirm. Recreate a session before continuing.

## Additional coverage and cleanup

- [x] **M17 · SSH and agent integration.** If available, use a test SSH host and record remote `echo $$; tty`. With a stable connection, Cmd+Q and reopen. Check the same remote shell and working directory. Separately use a trusted test agent in a hidden tab, let a task finish while detached and check that Attention opens the correct pane once. Record unavailable integrations as skipped. Hosting misttyd remotely is outside this release.
- [x] **M18 · Recovery and upgrades.** Run `just daemon-acceptance` in the worktree for isolated daemon loss, restore, fresh start and compatible/incompatible builds. Require `PASS daemon acceptance`. Never kill a daemon by process name. For a manual crash check, leave the GUI open with a disposable session. Match the exact test PID from `"$cli" daemon status` and bundle in Activity Monitor. Force-quit only that helper. Expect the GUI to remain open and display connection loss after retries. Quit and relaunch the app. Choose **Restore Workspace**. Expect restored layout with new processes. Unsaved edits and terminal history can be lost.
- [x] **Cleanup.** In the disposable account choose **Quit and End All Sessions…** and confirm. Verify `"$cli" daemon status` reports no daemon. Remove only the test files you created, clear the synthetic clipboard and restore any input source or notification settings you changed.

**Report before merge.** Flag any unexpected job loss, wrong-pane input, unauthorized clipboard access, partial paste, missing or duplicated output, or incorrect shutdown target. Include a separate result for M15 and any skipped hardware or integration checks. Keep real clipboard contents, terminal transcripts and credentials out of reports.

## Verification on 2026-12-20

**17 passed, 3 partial** across 20 cases in the isolated run. The table records automated coverage separately from manual checkmarks. Reset them for a new manual run. The cleanup box is separate.

Tested on macOS 27.3 (26C62), Mac16,5, arm64, branch `daemon-mode` at `811f32e` with local daemon changes. The signed dev bundle ran in temporary homes with private sockets. `just daemon-acceptance` also covered release builds and upgrades. All 818 XCTest and 96 Swift Testing cases passed.

For M03–M09 the temporary test build routed clipboard operations to a private pasteboard and drove AppKit events and permission sheets in the app. It used shorter probe delays except for the permission timeout. The system clipboard, physical input devices and input source settings were untouched. M11 used synthetic shortcuts and a notification observer. Recovery choices were supplied through the test driver.

| Cases           | Result         | Evidence                                                                                                                                                                                                                                                                                              |
| --------------- | -------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| M01–M02         | Pass           | No daemon before launch. The default started it, the shell received `before` and the bundled CLI listed the daemon commands. The control shell resolved Homebrew first. The restricted fixture shell had no bare `mistty-cli`. The explicit bundled path worked.                                      |
| M03             | Pass           | Drag and Copy both returned exactly `café 🌊`. Cmd+Shift+C, `?alpha`, Return, V and y copied the full line without a prompt.                                                                                                                                                                          |
| M04–M05         | Pass           | Python read decisions returned the expected OSC replies. A session grant stayed local and reset on reattach. Another window responded during the prompt. Python writes respected deny and allow. The Neovim sheet named `nvim` and denial left the seed unchanged.                                    |
| M06–M08         | Pass           | The sheet expired after 15 seconds. No prompt or write replayed after normal or forced GUI exit. Both config formats denied silently. Paste counts were 3, 0 and 3 bytes. The rejection sheet named the 256 KiB limit.                                                                                |
| M09             | Partial        | A synthetic Japanese composition committed once in the focused split. Cancelling left no text. The popup retained its PID and pasted text without leaking input. Verify with a second macOS input source.                                                                                             |
| M10, M12        | Pass           | Two windows, three tabs, a split and four shell identities survived both GUI exit modes. The counter recorded zero gaps or duplicates over 20 cycles. Neovim retained Insert mode and the unsaved edit across resize. Closing a split ended just its job. Reopening a closed window created new jobs. |
| M11             | Partial        | A detached tab appeared once. Cmd+Shift+J reached the originating pane and cleared unread state. One live notification and no replay were observed. Check navigation from an actual macOS banner.                                                                                                     |
| M13             | Pass           | Rendered pixels and terminal text confirmed the light theme and zero scrollback on visible, hidden and new tabs, including after reattachment.                                                                                                                                                        |
| M14             | Pass           | The split workload finished in 6.26 s with 96 of 96 synthetic keystrokes intact, exact Unicode selection and no reconnect. CPU time was 1.39 s for the GUI and 0.99 s for the daemon. Assess perceived scrolling and typing latency by hand.                                                          |
| M15             | Pass           | Reproduced #10 twice before the fix. After the fix the new popup and font loaded on reattach and reconnect without an explicit reload. The old shell kept its original environment. A new tab received the changed value.                                                                             |
| M16, M16a, M16b | Pass           | Cancel and unconfirmed stop preserved jobs. Confirmed in-pane stop quit the GUI. Restore recreated the layout with a new epoch, four new shell PIDs and pane instances. The new environment and popup loaded. Start Fresh, discard and End All each left an empty workspace.                          |
| M17             | Partial        | The synthetic agent hook arrived once and marked only its pane unread. A live SSH host and a real agent were not exercised.                                                                                                                                                                           |
| M18             | Pass           | Killing the verified test daemon kept the GUI open and produced the connection-loss message after retries. Restore created new processes. Compatible and incompatible upgrade checks passed.                                                                                                          |

The separate optimized `just daemon-profile` run produced these rows. CPU times are in seconds for a single run.

```text
PASS sustained target_MiB_s=4 output_MiB=16 elapsed_s=4.033 gui_cpu_s=1.08 daemon_cpu_s=0.49 total_cpu_s=1.57
PASS sustained target_MiB_s=16 output_MiB=64 elapsed_s=4.036 gui_cpu_s=1.39 daemon_cpu_s=1.23 total_cpu_s=2.62
```
