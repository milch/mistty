import json
import os
import signal
import sys
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from acceptance import bundled, gone, owner, refused
from launch import children, require, wait_for


def fixture_cleanup():
    with bundled() as fixture:
        fixture.call("daemon", "start")
        daemon = owner(fixture)
        checkpoint = fixture.root / "mistty-dev-recovery.json"
        checkpoint.chmod(0o644)
        try:
            with patch("launch.shutil.rmtree", side_effect=AssertionError("Removed a live fixture")):
                try:
                    fixture.cleanup()
                except RuntimeError as error:
                    require(str(fixture.root) in str(error), "Identify the surviving fixture")
                else:
                    raise AssertionError("Ignored failed stop")
            require(owner(fixture) == daemon, "Failed stop must preserve daemon endpoints")
        finally:
            checkpoint.chmod(0o600)
        require(fixture.matches(daemon, "misttyd"), "Verified daemon loss target")
        os.kill(daemon, signal.SIGKILL)
        wait_for(lambda: gone(daemon), "Fixture loss")
    require(not fixture.root.exists(), "Clean up a dead fixture with stale endpoints")
    print("PASS failed stop preserves verified daemon and dead fixture cleanup succeeds")


def login(fixture):
    root = fixture.root
    (root / ".zlogin").write_text(r'''
        [[ -o login && -o interactive && -t 0 ]] || return
        [[ $HOME = $XDG_STATE_HOME && $PWD = $HOME ]] || return
        [[ $MISTTY_SOCKET = $HOME/mistty-dev.sock ]] || return
        [[ $GHOSTTY_RESOURCES_DIR -ef $HOME/Mistty-dev.app/Contents/Resources/ghostty ]] || return
        [[ -x $GHOSTTY_BIN_DIR/mistty-cli && -x $MISTTY_BIN_DIR/codex ]] || return
        [[ -n $MISTTY_PANE_INSTANCE && -n $MISTTY_PANE_ID ]] || return
        [[ -f $TERMINFO/78/xterm-ghostty && $TERM = xterm-ghostty ]] || return
        autoload -Uz add-zsh-hook
        verify_shims() {
            [[ $path[1] -ef $HOME/Mistty-dev.app/Contents/Resources/shims/claude ]] && touch "$HOME/login"
        }
        add-zsh-hook precmd verify_shims
    ''')
    fixture.call("daemon", "start")
    fixture.call("window", "create")
    fixture.call("session", "create", "--directory", str(root), "--exec", "/bin/zsh")
    wait_for((root / "login").exists, "Isolated zsh login and bundled resources")
    print("PASS private interactive login shell and bundle resources")


def direct(fixture):
    checkpoint = fixture.root / "mistty-dev-recovery.json"
    saved = checkpoint.read_bytes()
    fixture.config.write_text("[daemon]\nenabled=false\n")
    with fixture.gui(direct=True):
        require(not (fixture.root / "mistty-dev-gui.sock").exists(), "Daemon endpoint withdrawn")
        require(json.loads(fixture.call("window", "list")) == [], "Direct IPC listener")
        require("listener" in refused(fixture, "daemon", "start", "--fresh"), "Direct ownership")
    require(checkpoint.read_bytes() == saved, "Direct launch did not mutate daemon recovery")
    fixture.config.write_text("[daemon]\nenabled=true\n")


def recovery(fixture, choice, native):
    call = fixture.call
    call("daemon", "start")
    call("window", "create")
    call("session", "create", "--directory", str(fixture.root))
    previous = json.loads(call("pane", "active"))
    daemon = owner(fixture)
    job, = children(daemon)
    checkpoint = fixture.root / "mistty-dev-recovery.json"
    saved = checkpoint.read_bytes()
    def lose_daemon():
        require(fixture.matches(daemon, "misttyd"), "Daemon loss target")
        os.kill(daemon, signal.SIGKILL)

    if native and choice == "restore":
        with fixture.gui() as gui:
            wait_for(lambda: fixture.inspect()["rendered"], "GUI before daemon crash")
            lose_daemon()
            wait_for(lambda: not fixture.inspect()["attachment"], "Disconnected GUI after crash")
            require(fixture.matches(gui), "Unexpected loss must not terminate GUI")
    else:
        lose_daemon()
    wait_for(lambda: gone(daemon) and gone(job), "Lost daemon and child")
    require(all((fixture.root / f"mistty-dev{suffix}.sock").is_socket() for suffix in ("", "-gui")),
            "Stale fixture endpoints")
    require("--restore" in refused(fixture, "daemon", "start"), "Recovery required")
    require(saved == checkpoint.read_bytes(), "Checkpoint unchanged on refusal")
    if native:
        direct(fixture)
        with fixture.gui(recovery=choice):
            state = fixture.inspect()
            require(state["windows"] == ([1] if choice == "restore" else []), "Explicit GUI recovery")
    else:
        call("daemon", "start", "--" + choice)
    require(owner(fixture) != daemon, "New owner")
    if choice == "restore":
        current = json.loads(call("pane", "active"))
        require(previous["id"] == current["id"] and previous["epoch"] != current["epoch"]
                and previous["instance"] != current["instance"], "Restored jobs have new identities")
        refused(fixture, "pane", "run-command", "stale", "--epoch", previous["epoch"],
                "--instance", previous["instance"])
    else:
        require(json.loads(call("window", "list")) == [] and not children(owner(fixture)), "Fresh start")
    call("daemon", "stop", "--yes", "--discard")
    require(json.loads(checkpoint.read_text())["windows"] == [], "Intentional empty marker")
    if native:
        direct(fixture)
    print(f"PASS daemon loss, {choice}, stop" + (", direct IPC after crash and stop" if native else ""))


def attached_stop(fixture):
    call = fixture.call
    with fixture.gui(end=True):
        call("session", "create", "--directory", str(fixture.root))
        wait_for(lambda: fixture.inspect()["rendered"], "Live shell before CLI stop")
        before = json.loads(call("pane", "active"))
        daemon = owner(fixture)
        job, = children(daemon)
        require("1 pane" in refused(fixture, "daemon", "stop"), "Require explicit CLI confirmation")
        checkpoint = fixture.root / "mistty-dev-recovery.json"
        checkpoint.chmod(0o644)
        try:
            refused(fixture, "daemon", "stop", "--yes")
            require(fixture.inspect()["attachment"] and owner(fixture) == daemon, "Failed stop keeps GUI")
        finally:
            checkpoint.chmod(0o600)
        call("pane", "run-command", '"$GHOSTTY_BIN_DIR/mistty-cli" daemon stop --yes')
        wait_for(lambda: gone(daemon) and gone(job), "Stop initiated in the GUI pane")
    with fixture.gui(recovery="restore", end=True):
        current = json.loads(call("pane", "active"))
        require(current["id"] == before["id"] and current["instance"] != before["instance"]
                and current["epoch"] != before["epoch"], "CLI stop restored new job in same pane")
        wait_for(lambda: fixture.inspect()["rendered"], "Restored pane")
        call("daemon", "stop", "--yes")
    with fixture.gui(recovery="fresh"):
        require(fixture.inspect()["panes"] == 0, "Fresh start after external CLI stop")
    print("PASS failed stop stays attached, in-pane and external CLI stop quit GUI, restore and fresh start")


if __name__ == "__main__":
    if "--headless" in sys.argv:
        fixture_cleanup()
    else:
        with bundled() as fixture:
            attached_stop(fixture)
    with bundled() as fixture:
        login(fixture)
    for choice in ("restore", "fresh"):
        with bundled() as fixture:
            recovery(fixture, choice, "--headless" not in sys.argv)
