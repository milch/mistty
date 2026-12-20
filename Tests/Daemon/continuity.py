import base64
import contextlib
import json
import os
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from counter import BATCH, CYCLES, QUERY, gaps, lines


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def observe(message):
    print(message, file=sys.stderr, flush=True)


def wait_for(condition, label):
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        result = condition()
        if result:
            return result
        time.sleep(.05)
    raise TimeoutError(label)


def children(pid):
    result = subprocess.run(["/usr/bin/pgrep", "-P", str(pid)], capture_output=True)
    require(result.returncode in (0, 1), "child enumeration")
    return sorted(map(int, result.stdout.split()))


def identity(pid):
    info = subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "pid=,tty=,lstart="],
                                   text=True).strip().split(None, 2)
    require(len(info) == 3 and info[1] != "??", "no controlling tty")
    return tuple(info)


def descriptors(pid):
    listing = subprocess.check_output(["/usr/sbin/lsof", "-nP", "-p", str(pid), "-Ff"])
    count = len(re.findall(rb"^f\d+$", listing, re.M))
    require(count > 0, "descriptor enumeration")
    return count


def environment(root):
    return dict(HOME=str(root), XDG_STATE_HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root),
                PATH="/usr/bin:/bin:/usr/sbin:/sbin", LANG="en_US.UTF-8",
                MISTTY_PROOF_DRIVER="1")


DAEMON = Path(".build/debug/misttyd").resolve()


@contextlib.contextmanager
def job(root, *argv):
    with subprocess.Popen([DAEMON, "--proof-root", root, "--", *argv], cwd=root,
                          env=environment(root), start_new_session=True,
                          stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL) as daemon:
        def ready():
            require(daemon.poll() is None, f"daemon exited {daemon.returncode}")
            return (root / "mistty-gui.sock").is_socket

        child = None
        try:
            wait_for(ready, "daemon start")
            child, = wait_for(lambda: children(daemon.pid), "PTY job start")
            yield daemon.pid, child
        finally:
            daemon.terminate()
            try:
                daemon.wait(3)
            except subprocess.TimeoutExpired:
                daemon.kill()
                daemon.wait()
            if child is not None:
                def exited():
                    return subprocess.run(["/bin/ps", "-p", str(child)], capture_output=True).returncode == 1

                wait_for(exited, "fixture job did not exit after PTY shutdown")


class Window:
    def __init__(self, process):
        self.process = process

    def command(self, action):
        p = self.process
        p.stdin.write(action.encode() + b"\n")
        p.stdin.flush()
        if action == "quit":
            return
        require(select.select([p.stdout], [], [], 5)[0], "GUI driver timeout")
        response = p.stdout.readline()
        require(response, f"GUI driver exited {p.poll()}")
        return json.loads(response)

    def wait(self, label, condition):
        def inspect():
            state = self.command("inspect")
            return state and condition(state) and state
        return wait_for(inspect, label)

    def close(self, forced):
        if forced:
            self.process.kill()
            expected = -signal.SIGKILL
        else:
            self.command("quit")
            expected = 0
        require(self.process.wait(5) == expected, "GUI exit status")


@contextlib.contextmanager
def attach(executable, root, forced=False):
    with subprocess.Popen([executable, "--daemon-proof", root], cwd=root, env=environment(root),
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as process:
        try:
            window = Window(process)
            window.wait("native window ready", lambda s: (s["columns"], s["rows"]) != (80, 24))
            yield window
            window.close(forced)
        finally:
            if process.poll() is None:
                process.kill()


def editor(executable, root, nvim):
    script = """
        for ((i=1; i<=100; i++)); do echo shell-$i; done
        "$1" --clean -n -i NONE
        echo shell-returned
        read -r
    """
    with job(root, "/bin/bash", "--norc", "--noprofile", "-i", "-c", script, "fixture", nvim) as (_, shell):
        editor_pid, = wait_for(lambda: children(shell), "editor start")

        def identities():
            pair = identity(shell), identity(editor_pid)
            require(pair[0][1] == pair[1][1], "editor tty mismatch")
            observe(f"shell {pair[0]} editor {pair[1]}")
            return pair

        before = identities()
        for cycle in range(3):
            with attach(executable, root, forced=cycle == 1) as window:
                if cycle == 0:
                    window.wait("editor alternate screen", lambda s: "[No Name]" in s["viewport"])
                    window.command("edit")
                state = window.wait("unsaved edit", lambda s: "misty" in s["viewport"]
                                    and "INSERT" in s["viewport"] and "shell-1" not in s["screen"])
                require(identities() == before, "process identity changed")
                if cycle < 2:
                    continue
                window.command("resize")
                resized = window.wait("alternate screen resize", lambda s: s["rows"] != state["rows"]
                                      and s["columns"] != state["columns"] and "misty" in s["viewport"]
                                      and len(s["viewport"].splitlines()) == s["rows"]
                                      and "INSERT" in s["viewport"].splitlines()[-1])
                window.command("append")
                window.wait("live edit after resize", lambda s: "mistyproof" in s["viewport"])
                window.command("exit")
                window.wait("shell return", lambda s: "shell-returned" in s["viewport"]
                            and "shell-1\n" not in s["viewport"])
                window.command("scroll")
                window.wait("shell history", lambda s: "shell-1\n" in s["viewport"])
                require(identity(shell) == before[0] and not children(shell), "shell after editor")
                observe(f'PASS Neovim edit after quit and SIGKILL, alternate screen, '
                        f'{state["columns"]}x{state["rows"]} to {resized["columns"]}x{resized["rows"]}, '
                        'live input, shell scrollback')


def compare_reference(state):
    columns, rows = state["columns"], state["rows"]
    stream = lines(0, BATCH) + QUERY + lines(BATCH, (CYCLES + 1) * BATCH)
    size = dict(columns=columns, rows=rows, pixelWidth=10 * columns, pixelHeight=20 * rows)
    request = dict(size=size, chunks=[base64.b64encode(stream).decode()])
    result = subprocess.run([DAEMON, "--probe"], input=json.dumps(request).encode() + b"\n",
                            capture_output=True, check=True, timeout=10)
    reference = json.loads(result.stdout)
    require(reference["replies"] == [f"\x1b[{BATCH + 1};1R"], "reference cursor")
    expected = reference["text"].splitlines()
    require(state["screen"].splitlines() == expected, "grid and history diverged from reference")
    require(state["viewport"].splitlines() == expected[-(rows - 1):], "viewport differs from reference")


def writer(executable, root):
    script = Path(__file__).resolve().with_name("counter.py")
    with job(root, sys.executable, "-IB", script) as (daemon, child):
        before = identity(child)
        observe(f"counter {before}")

        def batch(cycle):
            (root / f"go-{cycle}").touch()
            wait_for((root / f"sent-{cycle}").exists, "detached counter batch")

        with attach(executable, root) as window:
            batch(0)
            window.wait("live counter", lambda s: f"row{BATCH - 1:05d}" in s["viewport"])
        baseline = descriptors(daemon)
        require(children(daemon) == [child] and not children(child), "unexpected baseline children")
        for cycle in range(1, CYCLES + 1):
            batch(cycle)
            with attach(executable, root, forced=cycle % 2 == 1) as window:
                last = f"row{(cycle + 1) * BATCH - 1:05d}"
                state = window.wait("restored counter", lambda s: last in s["viewport"])
                require(identity(child) == before, "counter identity changed")
            wait_for(lambda: descriptors(daemon) == baseline, "descriptor leak")
            require(children(daemon) == [child] and not children(child), "child leak")
        after = identity(child)
        missing, duplicates = gaps(state["screen"])
        wait_for((root / "replies").exists, "query response count")
        replies = int((root / "replies").read_text())
        compare_reference(state)
        observe(f"counter {after}, {CYCLES} cycles, {baseline} daemon descriptors, 1 child, "
                f"missing={missing} duplicates={duplicates} replies={replies}")
        print(*before[:2], *after[:2], missing, duplicates, replies)


def run():
    broken = lines(0, 5) + lines(6, BATCH * (CYCLES + 1))
    missing, duplicates = gaps(broken.decode().replace("\r", ""))
    observe(f"Injected gap: missing={missing} duplicates={duplicates}")
    if sys.argv[1:] == ["--negative-control"]:
        print(1, "fixture", 1, "fixture", missing, duplicates, 1)
        return
    require((missing, duplicates) == (1, 0), "negative control")
    nvim = shutil.which("nvim")
    require(nvim, "install nvim")
    require(Path("/dev/console").stat().st_uid == os.getuid(), "graphical login required")
    with tempfile.TemporaryDirectory(prefix="mistty-", dir="/private/tmp") as tmp:
        base = Path(tmp)
        app = base / "MisttyProof.app"
        shutil.copytree("build/Mistty-dev.app", app, symlinks=True)
        subprocess.run(["/usr/bin/plutil", "-replace", "CFBundleIdentifier", "-string",
                        f"com.mistty.proof.{uuid.uuid4()}", app / "Contents/Info.plist"], check=True)
        subprocess.run(["/usr/bin/codesign", "-s", "-", "-f", app], check=True)
        executable = app / "Contents/MacOS/Mistty"
        with tempfile.TemporaryDirectory(prefix="mistty-editor-", dir="/private/tmp") as path:
            editor(executable, Path(path), nvim)
        with tempfile.TemporaryDirectory(prefix="mistty-counter-", dir="/private/tmp") as path:
            writer(executable, Path(path))


if __name__ == "__main__":
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, lambda number, _: sys.exit(128 + number))
    run()
