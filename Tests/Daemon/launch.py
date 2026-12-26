import contextlib
import ctypes
import fcntl
import json
import os
import re
import select
import shutil
import signal
import subprocess
import time
import uuid
from pathlib import Path


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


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
                PATH="/usr/bin:/bin:/usr/sbin:/sbin", LANG="en_US.UTF-8")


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

    def prepare(self, source="build/Mistty-dev.app"):
        for product in ("Mistty", "mistty-cli", "misttyd"):
            binary = Path(source) / "Contents/MacOS" / product
            require(b"MISTTY_FIXTURE_ROOT" in binary.read_bytes(), "Private fixture support required")
        shutil.copytree(source, self.app, symlinks=True)
        subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string", self.identifier,
                        self.app / "Contents/Info.plist"], check=True)
        subprocess.run(["codesign", "-fs", "-", self.app], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", self.app], check=True)
        self.cli.symlink_to(self.app / "Contents/MacOS/mistty-cli")
        self.config.parent.mkdir(parents=True)

    def call(self, *args):
        return subprocess.check_output([self.cli, *args], cwd=self.root, env=self.env,
                                       timeout=15, text=True)

    def matches(self, pid, binary="Mistty"):
        buffer = ctypes.create_string_buffer(4096)
        length = ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidpath(pid, buffer, len(buffer))
        apps = (self.app, self.root / "Previous.app") if binary == "misttyd" else (self.app,)
        return length > 0 and any(os.fsdecode(buffer.value) == str(app / "Contents/MacOS" / binary)
                                  for app in apps)

    def teardown(self, pid):
        if self.matches(pid):
            os.kill(pid, signal.SIGKILL)
            wait_for(lambda: not self.matches(pid), "GUI teardown")

    def launch(self, output, fifo, env):
        cmd = ["/usr/bin/open", "-gn", "--stdout", output, "--stdin", fifo]
        for key, value in dict(self.env, **env).items():
            cmd.extend(["--env", f"{key}={value}"])
        subprocess.run([*cmd, self.app], check=True, timeout=10)

    @contextlib.contextmanager
    def gui(self, forced=False, direct=False, recovery=None, end=False):
        output = self.root / "out"
        os.mkfifo(output)
        fifo = self.root / "in"
        os.mkfifo(fifo)
        with open(fifo, "r+b", buffering=0) as driver, open(output, "r+b", buffering=0) as reader:
            self.reader = reader
            self.pending = b""
            env = {}
            if direct:
                env["MISTTY_FIXTURE_DIRECT"] = "1"
            if recovery:
                env["MISTTY_FIXTURE_RECOVERY"] = recovery
            try:
                self.launch(output, fifo, env)
                reply = self.response()
                match = re.fullmatch(rb"direct (\d+)" if direct else rb"attached (\d+)", reply)
                require(match, "GUI handshake")
                pid = int(match[1])
                require(self.matches(pid), "fixture executable")
                self.driver = driver
                yield pid
                if not end:
                    require(self.matches(pid), "Unexpected GUI exit")
                if forced:
                    self.teardown(pid)
                else:
                    if not end:
                        self.action("quit")
                    require(self.response() == b"terminated", "AppKit quit")
                wait_for(lambda: not self.matches(pid), "GUI exit")
            finally:
                for path in (fifo, output):
                    path.unlink(missing_ok=True)
                candidates = subprocess.run(["/usr/bin/pgrep", "-x", "Mistty"], capture_output=True)
                require(candidates.returncode in (0, 1), "GUI enumeration")
                for candidate in candidates.stdout.split():
                    self.teardown(int(candidate))

    def action(self, action):
        self.driver.write(action.encode() + b"\n")

    def response(self):
        deadline = time.monotonic() + 12
        while b"\n" not in self.pending:
            remaining = deadline - time.monotonic()
            require(remaining > 0 and select.select([self.reader], [], [], remaining)[0], "GUI driver timeout")
            self.pending += os.read(self.reader.fileno(), 65536)
        line, self.pending = self.pending.split(b"\n", 1)
        return line

    def inspect(self, action="inspect"):
        self.action(action)
        return json.loads(self.response())

    def daemon_pids(self):
        candidates = subprocess.run(["/usr/bin/pgrep", "-x", "misttyd"], capture_output=True)
        require(candidates.returncode in (0, 1), "Daemon enumeration")
        return [pid for pid in map(int, candidates.stdout.split()) if self.matches(pid, "misttyd")]

    def cleanup(self):
        if not self.root.exists():
            return
        if self.daemon_pids():
            try:
                subprocess.run([self.cli, "daemon", "stop", "--yes"], cwd=self.root, env=self.env,
                               timeout=15, capture_output=True, check=True)
            except (OSError, subprocess.SubprocessError) as error:
                if live := self.daemon_pids():
                    raise RuntimeError(f"Failed to stop fixture {live}. Preserved {self.root}") from error
            wait_for(lambda: not self.daemon_pids(), f"Fixture daemon still running. Preserved {self.root}")
        lock = self.root / "mistty-dev.lock"
        with lock.open("a") as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise RuntimeError(f"Fixture owner still holds {lock}. Preserved {self.root}") from error
            require(not self.daemon_pids(), f"Fixture daemon still running. Preserved {self.root}")
            shutil.rmtree(self.root)


def survival(force):
    fixture = Fixture()
    try:
        fixture.prepare()
        with fixture.gui(forced=force):
            call = fixture.call
            status = call("daemon", "status")
            daemon = int(re.search(r"pid (\d+)", status)[1])
            require(os.getsid(daemon) == daemon, "daemon session")
            require(fixture.inspect()["windows"] == [1], "First GUI window")
            call("session", "create", "--exec", "/bin/cat")
            pane = json.loads(call("pane", "active"))
            job, = children(daemon)
            initial = identity(job)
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
        fixture.call("daemon", "start")
        with fixture.gui() as pid:
            state = fixture.inspect()
            require(state["windows"] == [], "Empty attachment")
            fixture.action("disconnect")
            wait_for(lambda: fixture.inspect()["attachment"] not in ("", state["attachment"]),
                     "Zero-window status and reconnect")
            state = fixture.inspect()
            for item in ("New Window", "Reopen Closed Window", "Split Pane Horizontally",
                         "Quit and End All Sessions…"):
                require(item in state["menus"], f"Missing menu {item}")
            fixture.action("new")
            wait_for(lambda: fixture.inspect()["windows"] == [1], "New Window via Cmd+N")
            fixture.call("session", "create", "--exec", "/bin/cat")
            wait_for(lambda: fixture.inspect()["mounted"] == [1], "CLI to GUI")
            wait_for(lambda: fixture.inspect()["rendered"], "Terminal geometry")
            time.sleep(.3)
            original = fixture.inspect()["columns"]
            for _ in range(2):
                if fixture.inspect()["key"] != 1:
                    print("SKIP sidebar menu without key focus", file=sys.stderr)
                    break
                widths = {fixture.inspect()["columns"]}
                fixture.action("Toggle Sidebar")
                deadline = time.monotonic() + .5
                while time.monotonic() < deadline:
                    widths.add(fixture.inspect()["columns"])
                    time.sleep(.01)
                require(len(widths - {0}) > 2, f"Expected animated sidebar, saw {widths}")
            else:
                require(fixture.inspect()["columns"] == original, "Restored sidebar width")
                print("PASS sidebar animates in both directions")
            if fixture.inspect()["key"] == 1:
                fixture.action("Split Pane Horizontally")
            else:
                fixture.call("pane", "create", "--tab", "1", "--direction", "horizontal")
            wait_for(lambda: fixture.inspect()["mounted"] == [1, 2], "Both halves of split")
            daemon = int(re.search(r"pid (\d+)", fixture.call("daemon", "status"))[1])
            require(not set(children(pid)) - {daemon}, "Frontend must not launch jobs")
            require(len(children(daemon)) == 2, "Two daemon jobs")
            jobs = children(daemon)
            fixture.action("disconnect")
            wait_for(lambda: fixture.inspect()["attachment"] not in ("", state["attachment"]),
                     "Fresh snapshot after stream loss")
            require(children(daemon) == jobs, "No command replay on reconnect")
            fixture.call("pane", "create", "--tab", "1", "--direction", "vertical")

            def focused(pane):
                current = fixture.inspect()
                return current["selected"] == pane and current["responder"]

            wait_for(lambda: focused(3), "Nested split receives keyboard focus")
            fixture.call("pane", "close", "3")
            wait_for(lambda: focused(2), "Surviving pane receives keyboard focus after close")
            fixture.action("append")
            wait_for(lambda: "proof" in fixture.call("pane", "get-text", "--pane", "2"),
                     "Typed keys reach the surviving pane without a click")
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


def detached_config():
    fixture = Fixture()
    try:
        fixture.prepare()
        call = fixture.call
        def configure(name, font):
            fixture.config.write_text(
                f'font_size={font}\n[ghostty]\nenv="MISTTY_QA={name}"\n'
                f'[[popup]]\nname="{name}"\ncommand="/bin/cat"\n')

        def check_shell(expected):
            call("pane", "run-command", 'printf "env-%s\\n" "$MISTTY_QA"')
            wait_for(lambda: "env-" + expected in call("pane", "get-text"), "Shell environment")

        configure("before", 13)
        with fixture.gui():
            call("session", "create", "--directory", str(fixture.root))
            wait_for(lambda: fixture.inspect()["rendered"], "Initial terminal")
            before = json.loads(call("pane", "active"))
        configure("after", 15)
        with fixture.gui():
            require(fixture.inspect()["font"] == 15, "Fresh GUI font")
            call("popup", "toggle", "after")
            wait_for(lambda: len(fixture.inspect()["mounted"]) == 2, "New popup on reattach")
            call("popup", "toggle", "after")
            wait_for(lambda: fixture.inspect()["mounted"] == [1], "Popup hidden")
            after = json.loads(call("pane", "active"))
            require(before["instance"] == after["instance"] and before["epoch"] == after["epoch"], "Same job")
            check_shell("before")
            call("tab", "create", "--session", "1")
            check_shell("after")
            attachment = fixture.inspect()["attachment"]
            configure("reconnect", 14)
            fixture.action("disconnect")
            wait_for(lambda: fixture.inspect()["attachment"] not in ("", attachment), "Reconnected")
            wait_for(lambda: fixture.inspect()["font"] == 14, "Refresh GUI config on reconnect")
            call("popup", "toggle", "reconnect")
            wait_for(lambda: len(fixture.inspect()["mounted"]) == 2, "Updated popup on reconnect")
        print("PASS detached config refresh, GUI reconnect and launch-only environment")
    finally:
        fixture.cleanup()


def theme_and_history():
    fixture = Fixture()
    try:
        fixture.prepare()
        call = fixture.call
        theme = '[ghostty]\ntheme="3024 Day"\n'
        fixture.config.write_text(theme)
        call("daemon", "start")
        call("window", "create")
        call("session", "create", "--exec", "sh -c 'stty -echo; echo history-marker; seq 1 500; echo ready; cat'")

        def rendered(light):
            pixels = fixture.inspect("pixel")
            return len(pixels) == 3 and (min(pixels) > 220 if light else max(pixels) < 100)

        def has_history(enabled):
            screen = fixture.inspect("screen").get("screen", "")
            return "ready" in screen and ("history-marker" in screen) == enabled

        with fixture.gui():
            wait_for(lambda: has_history(True) and rendered(True), "Light theme and history on attachment")
            call("tab", "create", "--session", "1", "--exec", "/bin/cat")
            wait_for(lambda: fixture.inspect()["mounted"] == [2] and rendered(True), "Light theme on creation")
            call("pane", "focus", "1")
            wait_for(lambda: has_history(True) and rendered(True), "Light theme on reveal")
            call("pane", "run-command", "\x1b]11;#010203\x07")
            wait_for(lambda: rendered(False), "Program background override")
            call("pane", "focus", "2")
            wait_for(lambda: fixture.inspect()["mounted"] == [2] and rendered(True), "Other pane theme")
            call("pane", "focus", "1")
            wait_for(lambda: has_history(True) and rendered(False), "Program override survives reveal")
            call("pane", "run-command", "\x1b]111\x07")
            wait_for(lambda: rendered(True), "Program reset restores configured theme")
            fixture.config.write_text("scrollback_lines=0\n")
            call("config", "reload")
            wait_for(lambda: has_history(False) and rendered(False), "Visible history cleared on reload")
            call("pane", "run-command", "history-marker" + "\nline" * 500 + "\nready-again")
            wait_for(lambda: "ready-again" in fixture.inspect("screen").get("screen", ""), "Output after reload")
            require(has_history(False), "Visible history stays disabled")
        print("PASS native theme on attach, create, reveal and reload, visible history limit")
    finally:
        fixture.cleanup()


def native():
    fixture = Fixture()
    try:
        fixture.prepare()
        call = fixture.call
        with fixture.gui():
            require(fixture.inspect()["windows"] == [1], "First enable empty window")
            call("session", "create", "--exec", "sh -c 'stty -echo; echo fixture-ready; cat'")

            def shown(marker):
                return marker in fixture.inspect()["markers"]

            wait_for(lambda: shown("fixture-ready"), "Native snapshot")
            wait_for(lambda: fixture.inspect()["rendered"], "Metal contents")
            ready = fixture.inspect()
            require(ready["mounted"] == [1] and ready["responder"], "Mounted remote responder")
            call("pane", "run-command", "fixture-live")
            wait_for(lambda: shown("fixture-live"), "CLI live output")
            fixture.action("input")
            wait_for(lambda: shown("fixture-ime") and shown("fixture-paste"), "IME and named-board paste")
            fixture.action("copy")
            wait_for(lambda: fixture.inspect()["copied"], "Copy action and selection validation")
            fixture.action("search")
            wait_for(lambda: fixture.inspect()["matches"] > 0, "Copy-mode search on native content")
            fixture.action("leave-search")
            before_resize = fixture.inspect()["columns"]
            fixture.action("resize")
            wait_for(lambda: 0 < fixture.inspect()["columns"] < before_resize, "Display resize")

            fixture.config.write_text("font_size=15\n[daemon]\nenabled=true\n[ghostty]\ntheme=\"3024 Day\"\n")
            call("config", "reload")
            wait_for(lambda: fixture.inspect()["font"] == 15, "CLI reload")
            wait_for(lambda: fixture.inspect()["background"] == "f7f7f7", "Native theme reload")
            fixture.config.write_text("font_size=13\n[daemon]\nenabled=true\n")
            fixture.action("reload")
            wait_for(lambda: fixture.inspect()["font"] == 13, "GUI reload")

            wait_for(lambda: fixture.inspect()["background"] != "f7f7f7", "Native theme reset")
            call("tab", "create", "--session", "1", "--exec", "/bin/cat")
            wait_for(lambda: fixture.inspect()["mounted"] == [2], "Only selected tab mounted")
            call("pane", "run-command", "fixture-hidden", "--pane", "1")
            call("pane", "focus", "1")
            wait_for(lambda: shown("fixture-hidden"), "Hidden write on fresh snapshot")
            require(fixture.inspect()["mounted"] == [1], "Reveal original pane")
            fixture.action("popup")
            wait_for(lambda: fixture.inspect()["mounted"] == [1, 3], "Popup mounted above terminal")
            popup = fixture.inspect()
            require(popup["selected"] == 3 and popup["responder"], "Popup receives focus")
            require(popup["popupInputBlocked"], "Old responder released before snapshot")
            call("pane", "run-command", "fixture-barrier", "--pane", "1")
            wait_for(lambda: "fixture-barrier" in call("pane", "get-text", "--pane", "1"),
                     "Background terminal response")
            text = json.loads(call("pane", "get-text", "--pane", "1"))["text"]
            require("fixture-stale" not in text and "fixture-barrier" in text.splitlines(),
                    "No keyboard, paste or IME input reached underlying job")
            call("popup", "close", "1")
            wait_for(lambda: fixture.inspect()["mounted"] == [1] and fixture.inspect()["responder"],
                     "Popup dismissed")
            call("pane", "run-command", "fixture-top" + "\nline" * 90 + "\nfixture-bottom")
            wait_for(lambda: shown("fixture-bottom"), "Scrolled live grid")
            fixture.action("scroll")
            wait_for(lambda: shown("fixture-top"), "Scroll to top")
            wait_for(lambda: "fixture-top" in call("pane", "get-text"), "CLI scrolled viewport")
            fixture.action("search")
            wait_for(lambda: fixture.inspect()["matches"] > 0, "Search while scrolled")
            fixture.config.write_text("font_size=13\nsidebar_visible=false\n[notifications]\nenabled=false\n")
            call("config", "reload")
            wait_for(lambda: not fixture.inspect()["notifications"], "GUI received UI-only reload")
            require(fixture.inspect()["matches"] > 0 and shown("fixture-top"), "Reload preserved search and scroll")
            fixture.action("leave-search")
            fixture.action("bottom")
            wait_for(lambda: "fixture-bottom" in call("pane", "get-text"), "CLI live grid")
            fixture.action("disconnect")
            wait_for(lambda: fixture.inspect()["attachment"] not in ("", ready["attachment"])
                     and shown("fixture-bottom"), "Reconnect snapshot")
        with fixture.gui():
            wait_for(lambda: shown("fixture-bottom"), "Reattached native output")
            program = r"""
                $| = 1;
                system("/bin/stty", "raw", "-echo") == 0 or die;
                print "\e[?1h\e[?1000h\e[?1006hfixture-ready";
                my $got = "";
                while (length($got) < 100 && sysread(STDIN, $got, 1, length($got))) {
                    if ($got =~ /^\eOA\e\[<0;\d+;\d+M\e\[<0;\d+;\d+m$/) {
                        print "fixture-key fixture-mouse";
                        sleep 20;
                    }
                }
            """
            call("tab", "create", "--session", "1", "--exec", f"/usr/bin/perl -e '{program}'")
            wait_for(lambda: fixture.inspect()["mounted"] == [4] and shown("fixture-ready"), "Input modes")
            fixture.action("key")
            wait_for(lambda: shown("fixture-key") and shown("fixture-mouse"), "Cursor and mouse modes")
        print("PASS native render, input, copy, search, resize, theme reload, hidden writes, popup, viewport and reconnect")
    finally:
        fixture.cleanup()


if __name__ == "__main__":
    detached_config()
    theme_and_history()
    native()
    workspace()
    survival(False)
    survival(True)
