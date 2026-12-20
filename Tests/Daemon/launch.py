import contextlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from continuity import children, environment, identity, require, wait_for


class Fixture:
    def __init__(self):
        token = str(uuid.uuid4())
        self.root = root = Path("/private/tmp/mistty-" + token)
        root.mkdir(mode=0o700)
        self.app = root / "Mistty-dev.app"
        self.cli = root / "mistty-cli"
        self.config = root / ".config/mistty/config.toml"
        self.env = dict(environment(root), MISTTY_FIXTURE_ROOT=str(root),
                        MISTTY_SOCKET=str(root / "mistty-dev.sock"))
        self.identifier = "com.mistty.fixture." + token

    def prepare(self):
        shutil.copytree("build/Mistty-dev.app", self.app, symlinks=True)
        subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string", self.identifier,
                        self.app / "Contents/Info.plist"], check=True)
        subprocess.run(["codesign", "-fs", "-", self.app], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", self.app], check=True)
        self.cli.symlink_to(self.app / "Contents/MacOS/mistty-cli")
        self.config.parent.mkdir(parents=True)
        self.config.write_text("[daemon]\nenabled=true\n")

    def call(self, *args):
        return subprocess.check_output([self.cli, *args], cwd=self.root, env=self.env,
                                       timeout=15, text=True)

    @contextlib.contextmanager
    def gui(self):
        log = self.root / "driver"
        log.write_text("")
        fifo = self.root / "in"
        os.mkfifo(fifo)
        with open(fifo, "r+b", buffering=0) as driver:
            cmd = ["/usr/bin/open", "-gn", "--stdout", log, "--stdin", fifo]
            for key, value in self.env.items():
                cmd.extend(["--env", f"{key}={value}"])
            subprocess.run([*cmd, self.app], check=True, timeout=10)
            match = wait_for(lambda: re.search(r"attached (\d+)", log.read_text()), "GUI handshake")
            pid = int(match[1])
            fifo.unlink()

            def alive():
                command = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "comm="],
                                         text=True, capture_output=True)
                return command.stdout.strip() == str(self.app / "Contents/MacOS/Mistty")

            require(alive(), "fixture executable")
            try:
                self.driver = driver
                yield pid
            finally:
                if alive():
                    driver.write(b"quit\n")
                wait_for(lambda: not alive(), "GUI exit")

    def action(self, action):
        self.driver.write(action.encode() + b"\n")

    def inspect(self):
        log = self.root / "driver"
        length = log.stat().st_size
        self.action("inspect")

        def state():
            with open(log) as reader:
                reader.seek(length)
                for line in reader:
                    if line.startswith("{") and line.endswith("\n"):
                        return json.loads(line)

        return wait_for(state, "Inspect GUI")

    def cleanup(self):
        if (self.root / "mistty-dev-gui.sock").exists():
            subprocess.run([self.cli, "daemon", "stop", "--yes"], env=self.env, timeout=15,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        shutil.rmtree(self.root)


def survival(force):
    fixture = Fixture()
    try:
        fixture.prepare()
        with fixture.gui() as pid:
            call = fixture.call
            status = call("daemon", "status")
            daemon = int(re.search(r"pid (\d+)", status)[1])
            require(os.getsid(daemon) == daemon, "daemon session")
            call("window", "create")
            call("session", "create", "--exec", "/bin/cat")
            pane = json.loads(call("pane", "active"))
            job, = children(daemon)
            initial = identity(job)
            if force:
                os.kill(pid, signal.SIGKILL)
        require(identity(job) == initial, "job after GUI exit")
        require(json.loads(call("pane", "active")) == pane, "pane after GUI exit")
        fixture.config.write_text("[daemon]\nenabled=false\n")
        with fixture.gui():
            require(identity(job) == initial, "job on reattach")
            require(json.loads(call("pane", "active")) == pane, "pane on reattach")
        call("daemon", "stop", "--yes")
        wait_for(lambda: subprocess.run(["ps", "-p", str(job)], capture_output=True).returncode == 1,
                 "job exit")
        print("PASS bundled force quit" if force else "PASS bundled quit")
    finally:
        fixture.cleanup()


def workspace():
    fixture = Fixture()
    try:
        fixture.prepare()
        with fixture.gui() as pid:
            state = fixture.inspect()
            require(state["windows"] == [], "Empty attachment")
            for item in ("New Window", "Reopen Closed Window", "Split Pane Horizontally",
                         "Quit and End All Sessions…"):
                require(item in state["menus"], f"Missing menu {item}")
            fixture.action("new")
            wait_for(lambda: fixture.inspect()["windows"] == [1], "New Window via Cmd+N")
            fixture.call("session", "create", "--exec", "/bin/cat")
            wait_for(lambda: fixture.inspect()["panes"] == 1, "CLI to GUI")
            fixture.action("Split Pane Horizontally")
            wait_for(lambda: fixture.inspect()["panes"] == 2, "Split via menu")
            daemon = int(re.search(r"pid (\d+)", fixture.call("daemon", "status"))[1])
            require(not set(children(pid)) - {daemon}, "Frontend must not launch jobs")
            require(len(children(daemon)) == 2, "Two daemon jobs")
            jobs = children(daemon)
            fixture.action("disconnect")
            wait_for(lambda: fixture.inspect()["attachment"] not in ("", state["attachment"]),
                     "Fresh snapshot after stream loss")
            require(children(daemon) == jobs, "No command replay on reconnect")
            fixture.action("close")
            wait_for(lambda: fixture.inspect()["windows"] == [], "Window close")
            fixture.action("Reopen Closed Window")
            wait_for(lambda: fixture.inspect()["windows"] == [2], "Reopen with no windows")
            require(fixture.inspect()["panes"] == 2, "Reopened layout")
            fixture.action("close")
            wait_for(lambda: fixture.inspect()["windows"] == [], "Close reopened window")
            fixture.action("reopen")
            wait_for(lambda: fixture.inspect()["windows"] == [3], "Cmd+Shift+T with no windows")
            fixture.call("window", "create")
            wait_for(lambda: fixture.inspect()["windows"] == [3, 4], "Second window")
        with fixture.gui():
            require(fixture.inspect()["windows"] == [3, 4], "Reattach windows")
            require(fixture.inspect()["panes"] == 2, "Reattach layout")
        print("PASS bundled workspace menus, close, reopen and reattach")
    finally:
        fixture.cleanup()


if __name__ == "__main__":
    workspace()
    survival(False)
    survival(True)
