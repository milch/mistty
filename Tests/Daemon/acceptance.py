import contextlib
import json
import re
import subprocess
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from launch import Fixture, children, identity, require, wait_for


@contextlib.contextmanager
def bundled():
    fixture = Fixture()
    try:
        fixture.prepare()
        yield fixture
    finally:
        fixture.cleanup()


def owner(fixture):
    pid = int(re.search(r"pid (\d+)", fixture.call("daemon", "status"))[1])
    require(fixture.matches(pid, "misttyd"), "Private daemon executable")
    return pid


def refused(fixture, *args):
    result = subprocess.run([fixture.cli, *args], cwd=fixture.root, env=fixture.env,
                            capture_output=True, text=True, timeout=15)
    require(result.returncode != 0, "Expected CLI refusal")
    return result.stderr


def gone(pid):
    return subprocess.run(["/bin/ps", "-p", str(pid)], capture_output=True).returncode == 1


def workspace(fixture, native):
    call = fixture.call
    root = fixture.root
    fixture.config.write_text('[daemon]\nenabled=true\n[[popup]]\nname="hidden"\ncommand="/bin/cat"\n')
    (root / "agent").write_text(r'''
        set -eu
        test "$PWD" = "$HOME" && test "$HOME" = "$XDG_STATE_HOME" || exit 1
        test "$MISTTY_SOCKET" = "$HOME/mistty-dev.sock" || exit 1
        echo $$ >> "$HOME/started"
        export MISTTY_WRAPPER_PID=$$
        MISTTY_AGENT_GENERATION=$("$GHOSTTY_BIN_DIR/mistty-cli" agent register codex $$)
        export MISTTY_AGENT_GENERATION
        touch "$HOME/registered-$MISTTY_PANE_ID"
        while read -r action; do
            case "$action" in
                hook)
                    printf '{"hook_event_name":"Stop","session_id":"%s"}' "$1" |
                        "$GHOSTTY_BIN_DIR/mistty-cli" agent hook codex
                    echo $$ >> "$HOME/hooks"
                    ;;
                notify) printf '\033]777;notify;fixture;complete\007' ;;
                prompt) printf '\033]52;c;?\007' ;;
            esac
        done
    ''')
    (root / "counter").write_text(r'''
        $| = 1;
        open my $f, ">>", "$ENV{HOME}/started" or die;
        print $f "$$\n";
        close $f;
        while (1) { print "tick-", ++$n, "\n"; select undef, undef, undef, 0.1 }
    ''')
    call("daemon", "start")
    daemon = owner(fixture)
    call("window", "create")
    call("session", "create", "--directory", str(root))
    for pane in ("1", "2"):
        if pane == "2":
            call("pane", "create", "--tab", "1", "--direction", "horizontal")
        call("pane", "run-command", f"exec sh ./agent {uuid.uuid4()}", "--pane", pane)
        wait_for((root / ("registered-" + pane)).exists, "Agent registration")
    call("pane", "create", "--tab", "1", "--direction", "vertical")
    call("pane", "run-command", "exec /usr/bin/perl ./counter", "--pane", "3")
    call("popup", "toggle", "hidden")
    call("popup", "toggle", "hidden")
    call("window", "create")
    call("session", "create", "--directory", str(root), "--exec", "/bin/cat")

    def pane(number):
        return json.loads(call("pane", "get", number))

    def tick():
        text = json.loads(call("pane", "get-text", "--pane", "3"))["text"]
        return max(map(int, re.findall(r"tick-(\d+)", text)), default=0)

    def jobs():
        require(json.loads(call("popup", "list", "--session", "1"))[0]["isVisible"] is False, "Hidden popup")
        require(owner(fixture) == daemon, "Original daemon")
        return {pid: identity(pid) for pid in children(daemon)}

    wait_for(tick, "Counter running")
    call("window", "focus", "1")
    original = jobs()
    require(len(original) == 5, "Two agents, counter, popup and second window")
    targets = [pane(n)["instance"] for n in ("1", "2", "3", "5")]
    if native:
        with fixture.gui() as pid:
            wait_for(lambda: fixture.inspect()["mounted"] == [1, 2, 3, 5], "Visible split panes")
            require(fixture.inspect()["windows"] == [1, 2], "Two windows")
            require(jobs() == original, "Initial GUI launch")
            busy = root / "busy"
            fixture.launch(busy, "/dev/null", {})
            wait_for(lambda: busy.exists() and "terminated" in busy.read_text(), "Second GUI exit")
            require(busy.read_text().splitlines()[0] == f"busy {pid}", "Busy activation target")
    before = tick()
    extra = json.loads(call("pane", "create", "--tab", "1", "--direction", "horizontal"))
    extra_pid, = set(children(daemon)) - original.keys()
    call("pane", "resize", str(extra["id"]), "--direction", "left", "--amount", "5")
    flags = ["--pane", str(extra["id"]), "--epoch", extra["epoch"], "--instance", extra["instance"]]
    call("pane", "send-keys", "printf 'detached%s\\n' OK", *flags)
    call("pane", "run-command", "", *flags)
    wait_for(lambda: "detachedOK" in call("pane", "get-text", "--pane", str(extra["id"])), "Detached I/O")
    call("pane", "close", str(extra["id"]))
    wait_for(lambda: gone(extra_pid), "Detached close")
    call("pane", "run-command", "hook", "--pane", "1")
    wait_for(lambda: (root / "hooks").exists() and pane("1").get("status") == "done", "Detached hook")
    require(pane("1")["unread"] and not pane("2")["unread"], "Scoped unread after CLI review")
    require(pane("1")["unread"], "No implicit acknowledgement")
    wait_for(lambda: tick() > before, "Counter continued while detached")
    require(jobs() == original, "Detached jobs")
    if native:
        call("pane", "focus", "3")
        with fixture.gui(forced=True):
            wait_for(lambda: fixture.inspect()["mounted"] == [1, 2, 3, 5], "Reattached splits")
            require(fixture.inspect()["banners"] == 0, "No backlog")
            call("pane", "run-command", "notify", "--pane", "2")
            wait_for(lambda: fixture.inspect()["banners"] == 1, "One live notification")
            call("pane", "run-command", "prompt", "--pane", "2")
            wait_for(lambda: fixture.inspect()["prompts"] == 1, "Private denial prompt")
            call("pane", "focus", "1")
            wait_for(lambda: fixture.inspect()["selected"] == 1, "Attention target")
            if fixture.inspect()["key"] == 1:
                wait_for(lambda: fixture.inspect()["reviewed"] == 1 and not pane("1")["unread"],
                         "Review on actual focus")
            else:
                print("SKIP active-window review without fixture key focus", file=sys.stderr)
            require(jobs() == original, "After normal quit")
        with fixture.gui(end=True):
            wait_for(lambda: fixture.inspect()["mounted"] == [1, 2, 3, 5], "Crash reattach")
            require(fixture.inspect()["banners"] == 0 and fixture.inspect()["prompts"] == 0,
                    "No notification or clipboard replay")
            require(targets == [pane(n)["instance"] for n in ("1", "2", "3", "5")], "No pane replacement")
            fixture.action("cancel-end")
            wait_for(lambda: "5 panes across 2 windows" in fixture.inspect()["confirmation"], "Cancel end-all")
            attached = jobs()
            fixture.action("confirm-end")
    else:
        attached = jobs()
        require("5 pane" in refused(fixture, "daemon", "stop"), "Stop confirmation")
        call("daemon", "stop", "--yes", "--discard")
    wait_for(lambda: gone(daemon), "End-all exit")
    wait_for(lambda: all(gone(pid) for pid in original), "Job teardown")
    require(not json.loads((root / "mistty-dev-recovery.json").read_text())["windows"], "Clear checkpoint")
    started = (root / "started").read_text().splitlines()
    hooks = (root / "hooks").read_text().splitlines()
    require(len(started) >= 3 and hooks == [started[0]], "Fixture launch and hook attribution")
    received = int((root / "accepted-agent-reports").read_text())
    require(original == attached, "PID, TTY and start times")
    print(",".join(map(str, original)), ",".join(map(str, attached)), received,
          sum(not gone(pid) for pid in original), len(started) - 3)


if __name__ == "__main__":
    with bundled() as fixture:
        workspace(fixture, "--headless" not in sys.argv)
