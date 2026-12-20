import os
import re
import select
import sys
import time
import tty
from pathlib import Path

CYCLES = 20
BATCH = 10
QUERY = b"\x1b[6n"


def lines(start, end):
    return b"".join(b"row%05d\r\n" % n for n in range(start, end))


def gaps(screen):
    actual = [int(n) for n in re.findall(r"^row(\d+)$", screen, re.M)]
    expected = set(range(BATCH * (CYCLES + 1)))
    return len(expected - set(actual)), len(actual) - len(set(actual))


def wait_for(name):
    deadline = time.monotonic() + 30
    while not Path(name).exists():
        if time.monotonic() >= deadline:
            sys.exit(1)
        time.sleep(.01)


def write():
    tty.setraw(0)
    for cycle in range(CYCLES + 1):
        wait_for(f"go-{cycle}")
        sys.stdout.buffer.write(lines(cycle * BATCH, (cycle + 1) * BATCH))
        if cycle == 0:
            sys.stdout.buffer.write(QUERY)
        sys.stdout.flush()
        Path(f"sent-{cycle}").touch()
    wait_for("detached")
    data = b""
    while select.select([0], [], [], 1)[0]:
        chunk = os.read(0, 4096)
        if not chunk or len(data) + len(chunk) > 4096:
            sys.exit(1)
        data += chunk
    replies = re.findall(rb"\x1b\[\d+;1R", data)
    if data != (b"\x1b[%d;1R" % (BATCH + 1)) * len(replies):
        sys.exit(1)
    Path("status").write_text(str(len(replies)))
    Path("status").rename("replies")
    time.sleep(30)


if __name__ == "__main__":
    write()
