import json
import re
import statistics
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from continuity import children, descriptors, require, wait_for
from launch import Fixture


JOB = r"""#!/bin/sh
set -eu
stty -echo
printf '\033[2J\033[H\033[3J'
awk 'BEGIN {
    for (i=1;i<=10024;i++)
        printf "row-%d compiling module-%d from Sources/Package/Feature.swift%s", i, i, (i==10024?"":"\n")
}'
while read -r line; do
    if [ "$line" = ping ]; then printf '\npong'; fi
done
"""


def measure(app, count, mode):
    fixture = Fixture()
    fixture.env.pop("MISTTY_PROOF_DRIVER")
    fixture.env["MISTTY_HISTORY"] = mode
    try:
        fixture.prepare(app)
        job = fixture.root / "job.sh"
        job.write_text(JOB)
        call = fixture.call
        call("daemon", "start")
        daemon = int(re.search(r"pid (\d+)", call("daemon", "status"))[1])
        call("window", "create")
        call("session", "create", "--exec", f"/bin/sh {job}")
        for _ in range(1, count):
            call("tab", "create", "--session", "1", "--exec", f"/bin/sh {job}")
        for pane in range(1, count + 1):
            wait_for(lambda: "row-10024 compiling module-10024 from Sources/Package/Feature.swift"
                     in json.loads(call("pane", "get-text", "--pane", str(pane)))["text"], "detached output")
        require(len(children(daemon)) == count, "fixture process count")
        detached = descriptors(daemon)

        with fixture.gui() as client:
            def reports(minimum):
                data = (fixture.root / "driver").read_text()
                require("rejected " not in data, "native profile failure")
                rows = [json.loads(line) for line in data.splitlines(keepends=True)
                        if line.startswith("{") and line.endswith("\n")]
                return rows if len(rows) >= minimum else None

            samples = []
            while len(samples) < count:
                samples = wait_for(lambda: reports(len(samples) + 1), "native sample")
            require(len(samples) == count, "one native sample per pane")
            require({row["pane"] for row in samples} == set(range(1, count + 1)), "visible panes")
            require(all(row["ready"] == (mode == "ready") and
                        (row["history_ns"] > 0) == (mode == "ready") for row in samples), "native decoder")
            daemon_fds, client_fds = descriptors(daemon), descriptors(client)
        call("daemon", "stop", "--yes")
        workers = [json.loads((fixture.root / f"pane-{i}.json").read_text()) for i in range(1, count + 1)]
        require(all(len(worker["cuts"]) == 1 for worker in workers), "one snapshot per pane")
        cuts = [worker["cuts"][0] for worker in workers]
        require(all(cut["history_rows"] == 10000 and cut["grid_rows"] == 24 for cut in cuts),
                "daemon retained history and grid")
        require(all(cut["snapshot_bytes"] > 256 * 1024 for cut in cuts), "multi-chunk snapshots")
        pauses = [cut["pause_ns"] / 1e6 for cut in cuts]
        inputs = [sample["input_ns"] / 1e6 for sample in samples]
        switches = [sample["frame_ns"] / 1e6 for sample in samples[1:]]
        switch_ms = f"{statistics.median(switches):.3f}" if switches else "n/a"
        transfer, initialize, history = (statistics.median(row[key] for row in samples) / 1e6
                                         for key in ("transfer_ns", "initialize_ns", "history_ns"))
        print(f"PASS {mode} panes={count} visible=1 history=10000 grid=24 "
              f"first_ms={samples[0]['frame_ns']/1e6:.3f} "
              f"transfer/init/history_ms_median={transfer:.3f}/{initialize:.3f}/{history:.3f} "
              f"switch_ms_median={switch_ms} input_ms_median/max={statistics.median(inputs):.3f}/{max(inputs):.3f} "
              f"pause_ms_median/max={statistics.median(pauses):.3f}/{max(pauses):.3f} "
              f"snapshot_bytes_max={max(c['snapshot_bytes'] for c in cuts)} "
              f"daemon_peak_MiB={max(w['max_rss'] for w in workers)/2**20:.2f} "
              f"client_peak_MiB={samples[-1]['max_rss']/2**20:.2f} "
              f"daemon_fds_detached/attached={detached}/{daemon_fds} client_fds={client_fds}",
              flush=True)
    finally:
        fixture.cleanup()


if __name__ == "__main__":
    for count in (1, 10, 50):
        for mode in ("full", "ready"):
            measure(sys.argv[1], count, mode)
