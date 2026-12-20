import json
import re
import shutil
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from launch import Fixture, children, identity, require, wait_for

OLD, NEW = "1.9.0", "1.10.0"
FIRST_RELEASE_CODEC = "ghostty-83fb95624-patches-966606220a2da365-native-ReleaseFast-app-runtime-none-lib-vt-v1"


def sign(app, build):
    for key in ("CFBundleVersion", "CFBundleShortVersionString"):
        subprocess.run(["plutil", "-replace", key, "-string", build, app / "Contents/Info.plist"], check=True)
    resources = app / "Contents/Resources"
    (resources / "bin/build").write_text(build)
    if build == OLD:
        (resources / "shims/codex").rename(resources / "shims/disabled")
    subprocess.run(["codesign", "-fs", "-", app], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)


def rejection(fixture):
    env = dict(fixture.env, MISTTY_FIXTURE_INCOMPATIBLE="1")
    result = subprocess.run([fixture.cli, "daemon", "start", "--fresh"], cwd=fixture.root, env=env,
                            capture_output=True, text=True, timeout=15)
    require(result.returncode != 0, "Refuse incompatible explicit start")
    log = fixture.root / "rejection"
    cmd = ["/usr/bin/open", "-gnW", "--stdout", log]
    for key, value in env.items():
        cmd.extend(["--env", f"{key}={value}"])
    subprocess.run([*cmd, fixture.app], check=True, timeout=15)
    for diagnostic in (result.stderr, log.read_text()):
        require(all(text in diagnostic for text in [OLD, NEW, "compatible build", "daemon stop --yes"]),
                "Both builds and recovery options")


def upgrade(fixture):
    fixture.prepare()
    call = fixture.call
    staged = fixture.root / "Next.app"
    shutil.copytree(fixture.app, staged, symlinks=True)
    sign(fixture.app, OLD)
    sign(staged, NEW)
    fixture.config.write_text('[daemon]\nenabled=true\n[[popup]]\nname="hidden"\ncommand="/bin/cat"\n')
    agent = fixture.root / "agent"
    agent.write_text(r'''
        set -eu
        touch "$HOME/began"
        test "$(cat "$MISTTY_BIN_DIR/build")" = "$1"
        case "$MISTTY_SHIM_PATH" in *shims/codex*) exit 1;; esac
        touch "$HOME/resources"
        export MISTTY_WRAPPER_PID=$$
        MISTTY_AGENT_GENERATION=$("$GHOSTTY_BIN_DIR/mistty-cli" agent register codex $$)
        export MISTTY_AGENT_GENERATION
        touch "$HOME/registered"
        echo fixture-ready
        while read action; do
            if test "$action" = hook; then
                printf '{"hook_event_name":"Stop","session_id":"%s"}' "$2" | "$GHOSTTY_BIN_DIR/mistty-cli" agent hook codex
            fi
        done
    ''')

    def gui_running():
        return subprocess.check_output(["just", "_gui-running", fixture.app], text=True).strip()

    def owner():
        return int(re.search(r"pid (\d+)", call("daemon", "status"))[1])

    def mounted():
        return "fixture-ready" in fixture.inspect()["markers"]

    with fixture.gui():
        initial = fixture.inspect()
        require(gui_running() == "running", "Installer waits for the active frontend")
        require(initial["build"] == initial["owner"] == OLD, "Old builds")
        require(initial["codec"] == FIRST_RELEASE_CODEC,
                "A codec change requires a previous supported daemon fixture and tested reader")
        daemon = owner()
        call("session", "create", "--directory", str(fixture.root))
        call("pane", "run-command", f"sh ./agent {OLD} {uuid.uuid4()}")
        for flag in ["began", "resources", "registered"]:
            wait_for((fixture.root / flag).exists, flag)
        wait_for(mounted, "Old pane resources and agent registration")
        old_pane = json.loads(call("pane", "active"))
        job, = children(daemon)
        process = identity(job)

    require(gui_running() == "stopped", "Installer ignores the detached daemon")
    endpoints = [fixture.root / f"mistty-dev{suffix}.sock" for suffix in ("", "-gui")]
    sockets = [path.stat().st_ino for path in endpoints]
    checkpoint = fixture.root / "mistty-dev-recovery.json"
    fixture.app.rename(fixture.root / "Previous.app")
    staged.rename(fixture.app)
    rejection(fixture)
    require([path.stat().st_ino for path in endpoints] == sockets, "No socket replacement")
    require(owner() == daemon and identity(job) == process, "Original jobs after refusal")
    require(json.loads(call("pane", "active")) == old_pane, "Same pane after refusal")
    require(OLD in call("version"), "Old daemon reports original version")
    call("pane", "run-command", "hook")
    wait_for(lambda: json.loads(call("pane", "active")).get("status") == "done",
             "New CLI accepts hook from old agent")
    print("PASS incompatible GUI and CLI leave old daemon, sockets, pane and hook intact")

    with fixture.gui():
        state = fixture.inspect()
        versions = call("version")
        require(f"misttyd: {OLD}" in versions and f"Mistty.app: {NEW}" in versions, "Separate GUI and daemon versions")
        require(state["build"] == NEW and state["owner"] == OLD, "New GUI with old owner")
        wait_for(mounted, "Old snapshot in new GUI")
        require(owner() == daemon and identity(job) == process, "No command replay")
        call("popup", "toggle", "hidden")
        call("popup", "toggle", "hidden")
        require(json.loads(call("popup", "list"))[0]["isVisible"] is False, "Hidden popup")
    jobs = children(daemon)
    require(len(jobs) == 2, "Two live jobs")
    time.sleep(2)
    require(owner() == daemon and children(daemon) == jobs, "Detached hidden popup")
    command = """sh -c 'test "$(cat "$MISTTY_BIN_DIR/build")" = %s || exit 1
        case "$MISTTY_SHIM_PATH" in *shims/codex*) echo fixture-live;; *) exit 1;; esac
        exec /bin/cat'""" % NEW
    call("session", "create", "--exec", command)
    with fixture.gui():
        wait_for(lambda: "fixture-live" in fixture.inspect()["markers"], "New pane with new shim and resources")
        require(owner() == daemon and identity(job) == process, "Original owner and job")
        call("session", "close", "1")
        call("session", "close", "2")
        wait_for(lambda: not children(daemon), "Drained jobs")
        time.sleep(2)
        require(owner() == daemon, "Attached GUI blocks retirement")
        require(fixture.inspect()["windows"] == [1], "Preserve sessionless window")
    wait_for(lambda: all(not path.exists() for path in endpoints), "Withdraw retired sockets")
    wait_for(lambda: subprocess.run(["/bin/ps", "-p", str(daemon)], capture_output=True).returncode == 1,
             "Old owner exit")
    require(json.loads(checkpoint.read_text())["idleUpgrade"], "Clean upgrade marker")
    call("daemon", "start")
    require(owner() != daemon and NEW in call("version"), "New daemon after drain")
    require("idleUpgrade" not in json.loads(checkpoint.read_text()), "Upgrade consumed once")
    with fixture.gui():
        state = fixture.inspect()
        require(state["build"] == state["owner"] == NEW, "New bundle owns workspace")
        require(state["windows"] == [1] and not state["panes"], "Window restored without jobs")
    print("PASS two signed builds, compatible attach, fresh resources, hidden popup and idle retirement")


if __name__ == "__main__":
    fixture = Fixture()
    try:
        upgrade(fixture)
    finally:
        fixture.cleanup()
