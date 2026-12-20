import json
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from launch import Fixture, children, descriptors, require, wait_for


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
    case "$line" in
        burst|load-4|load-16)
            /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -e '
                my $block = ("\e[32mcompile\e[0m" . ("x" x 46) . "\n") x 128;
                my ($rate) = $ARGV[0] =~ /load-(\d+)/;
                my $blocks = $rate ? $rate * 128 * 4 : 1024;
                my $start = clock_gettime(CLOCK_MONOTONIC);
                $| = 1 if $rate;
                for (1..$blocks) {
                    print $block;
                    next unless $rate;
                    my $delay = $start + $_ / ($rate * 128) - clock_gettime(CLOCK_MONOTONIC);
                    sleep($delay) if $delay > 0;
                }
                print "$ARGV[0]-complete\n";
            ' "$line"
            ;;
    esac
done
"""


def cpu_seconds(pid):
    value = subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "time="], text=True).strip()
    return sum(float(field) * 60 ** i for i, field in enumerate(reversed(value.split(":"))))


def sustained_output(fixture, client, daemon, rate):
    gui_start, server_start = cpu_seconds(client), cpu_seconds(daemon)
    start = time.monotonic()
    fixture.call("pane", "run-command", f"load-{rate}", "--pane", "1")
    response = fixture.response()
    require(response == f"load-{rate}-complete".encode(), f"sustained output failed {response!r}")
    elapsed = time.monotonic() - start
    gui, server = cpu_seconds(client) - gui_start, cpu_seconds(daemon) - server_start
    print(f"PASS sustained target_MiB_s={rate} output_MiB={rate * 4} elapsed_s={elapsed:.3f} "
          f"gui_cpu_s={gui:.2f} daemon_cpu_s={server:.2f} total_cpu_s={gui + server:.2f}", flush=True)


def measure(app, count, mode):
    fixture = Fixture()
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
            samples = []
            for _ in range(count):
                response = fixture.response()
                if response.startswith(b"rejected "):
                    raise RuntimeError(response.decode())
                samples.append(json.loads(response))
            require({row["pane"] for row in samples} == set(range(1, count + 1)), "visible panes")
            require(all(row["ready"] == (mode == "ready") and
                        (row["history_ns"] > 0) == (mode == "ready") for row in samples), "native decoder")
            if count == 1 and mode == "full":
                for rate in (4, 16):
                    sustained_output(fixture, client, daemon, rate)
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
        burst = ""
        if count == 1 and mode == "full":
            burst = f"burst_8MiB_ms={samples[0]['burst_ns'] / 1e6:.3f} "
        print(f"PASS {mode} panes={count} visible=1 history=10000 grid=24 "
              f"first_ms={samples[0]['frame_ns']/1e6:.3f} "
              f"transfer/init/history_ms_median={transfer:.3f}/{initialize:.3f}/{history:.3f} "
              f"switch_ms_median={switch_ms} input_ms_median/max={statistics.median(inputs):.3f}/{max(inputs):.3f} "
              f"{burst}pause_ms_median/max={statistics.median(pauses):.3f}/{max(pauses):.3f} "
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
