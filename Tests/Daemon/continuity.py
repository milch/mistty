import base64
import contextlib
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from counter import BATCH, CYCLES, QUERY, gaps, lines
from launch import Fixture, children, descriptors, environment, identity, require, wait_for


def observe(message):
    print(message, file=sys.stderr, flush=True)


def exited(pid):
    return subprocess.run(["/bin/ps", "-p", str(pid)], capture_output=True).returncode == 1


@contextlib.contextmanager
def workspace(*argv):
    fixture = Fixture()
    try:
        fixture.prepare()
        fixture.call("daemon", "start")
        daemon = int(re.search(r"pid (\d+)", fixture.call("daemon", "status"))[1])
        require(os.getsid(daemon) == daemon, "daemon session")
        fixture.call("window", "create")
        fixture.call("session", "create", "--directory", str(fixture.root), "--exec",
                     " ".join(shlex.quote(str(arg)) for arg in argv))
        child, = wait_for(lambda: children(daemon), "PTY job start")
        yield fixture, daemon, child
        fixture.call("daemon", "stop", "--yes")
        wait_for(lambda: exited(child) and exited(daemon), "fixture shutdown")
    finally:
        fixture.cleanup()


def wait_screen(fixture, label, condition, stable=False):
    grid = since = None

    def inspect():
        nonlocal grid, since
        state = fixture.inspect("screen")
        if not state or not condition(state):
            grid = None
            return None
        if stable:
            size = state["columns"], state["rows"]
            if grid != size:
                grid, since = size, time.monotonic()
            if time.monotonic() - since < .25:
                return None
        return state
    return wait_for(inspect, label)


@contextlib.contextmanager
def attach(fixture, forced=False):
    with fixture.gui(forced=forced):
        wait_for(lambda: fixture.inspect()["rendered"], "native rendering")
        wait_screen(fixture, "native window ready", lambda s: (s["columns"], s["rows"]) != (80, 24))
        yield


def editor(nvim):
    script = """
        for ((i=1; i<=100; i++)); do echo shell-$i; done
        "$1" --clean -n -i NONE
        echo shell-returned
        read -r
    """
    with workspace("/bin/bash", "--norc", "--noprofile", "-i", "-c", script, "fixture", nvim) as (fixture, _, shell):
        editor_pid, = wait_for(lambda: children(shell), "editor start")

        def identities():
            pair = identity(shell), identity(editor_pid)
            require(pair[0][1] == pair[1][1], "editor tty mismatch")
            observe(f"shell {pair[0]} editor {pair[1]}")
            return pair

        before = identities()
        for cycle in range(3):
            with attach(fixture, forced=cycle == 1):
                if cycle == 0:
                    wait_screen(fixture, "editor alternate screen", lambda s: "[No Name]" in s["viewport"])
                    fixture.action("edit")
                state = wait_screen(fixture, "unsaved edit", lambda s: "misty" in s["viewport"]
                                    and len(s["viewport"].splitlines()) == s["rows"]
                                    and "INSERT" in s["viewport"].splitlines()[-1] and "shell-1" not in s["screen"], stable=True)
                require(identities() == before, "process identity changed")
                if cycle < 2:
                    continue
                fixture.action("resize")
                resized = wait_screen(fixture, "alternate screen resize", lambda s: s["rows"] < state["rows"]
                                      and s["columns"] < state["columns"] and "misty" in s["viewport"]
                                      and len(s["viewport"].splitlines()) == s["rows"]
                                      and "INSERT" in s["viewport"].splitlines()[-1], stable=True)
                fixture.action("append")
                wait_screen(fixture, "live edit after resize", lambda s: "mistyproof" in s["viewport"])
                fixture.action("restore-size")
                wait_screen(fixture, "edit after growing", lambda s: s["rows"] > resized["rows"]
                            and s["columns"] > resized["columns"] and "mistyproof" in s["viewport"]
                            and len(s["viewport"].splitlines()) == s["rows"]
                            and "INSERT" in s["viewport"].splitlines()[-1], stable=True)
                fixture.action("exit")
                wait_screen(fixture, "shell return", lambda s: "shell-returned" in s["viewport"]
                            and "shell-1\n" not in s["viewport"])
                fixture.action("scroll")
                wait_screen(fixture, "shell history", lambda s: "shell-1\n" in s["viewport"])
                require(identity(shell) == before[0] and not children(shell), "shell after editor")
                observe(f'PASS Neovim edit after quit and SIGKILL, alternate screen, '
                        f'{state["columns"]}x{state["rows"]} to {resized["columns"]}x{resized["rows"]}, '
                        'live input, shell scrollback')


def compare_reference(fixture, state):
    columns, rows = state["columns"], state["rows"]
    stream = lines(0, BATCH) + QUERY + lines(BATCH, (CYCLES + 1) * BATCH)
    size = dict(columns=columns, rows=rows, pixelWidth=10 * columns, pixelHeight=20 * rows)
    request = dict(size=size, chunks=[base64.b64encode(stream).decode()])
    result = subprocess.run([fixture.app / "Contents/MacOS/misttyd", "--probe"],
                            input=json.dumps(request).encode() + b"\n", cwd=fixture.root,
                            env=environment(fixture.root), capture_output=True, check=True, timeout=10)
    reference = json.loads(result.stdout)
    require(reference["replies"] == [f"\x1b[{BATCH + 1};1R"], "reference cursor")
    expected = reference["text"].splitlines()
    require(state["screen"].splitlines() == expected, "grid and history diverged from reference")
    require(state["viewport"].splitlines() == expected[-(rows - 1):], "viewport differs from reference")


def detached_descriptors(daemon):
    samples = []

    def stable():
        samples.append(descriptors(daemon))
        return len(samples) >= 3 and len(set(samples[-3:])) == 1 and samples[-1]

    return wait_for(stable, "stable detached descriptor count")


def writer():
    script = Path(__file__).resolve().with_name("counter.py")
    with workspace(sys.executable, "-IB", script) as (fixture, daemon, child):
        fixture.env["MISTTY_FIXTURE_FIXED_GRID"] = "1"
        root = fixture.root
        before = identity(child)
        observe(f"counter {before}")

        def batch(cycle):
            (root / f"go-{cycle}").touch()
            wait_for((root / f"sent-{cycle}").exists, "detached counter batch")

        baseline = detached_descriptors(daemon)
        with attach(fixture):
            batch(0)
            initial = wait_screen(fixture, "live counter", lambda s: f"row{BATCH - 1:05d}" in s["viewport"], stable=True)
        wait_for(lambda: descriptors(daemon) == baseline, "first attachment descriptor leak")
        require(children(daemon) == [child] and not children(child), "unexpected baseline children")
        for cycle in range(1, CYCLES + 1):
            batch(cycle)
            with attach(fixture, forced=cycle % 2 == 1):
                last = f"row{(cycle + 1) * BATCH - 1:05d}"
                state = wait_screen(fixture, "restored counter", lambda s: last in s["viewport"]
                                    and s["rows"] == initial["rows"] and s["columns"] == initial["columns"])
                require(identity(child) == before, "counter identity changed")
            wait_for(lambda: descriptors(daemon) == baseline, "descriptor leak")
            require(children(daemon) == [child] and not children(child), "child leak")
        (root / "detached").touch()
        after = identity(child)
        missing, duplicates = gaps(state["screen"])
        wait_for((root / "replies").exists, "query response count")
        replies = int((root / "replies").read_text())
        compare_reference(fixture, state)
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
    editor(nvim)
    writer()


if __name__ == "__main__":
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, lambda number, _: sys.exit(128 + number))
    run()
