#!/usr/bin/env python3
"""A layer save, end to end, measured: what the keyboard's scan rate does while a save lands (issue 41).

  tools/save-test.py [--timeout S]

Needs the host running, the keyboard on firmware 5.23.0 or later (scan telemetry) with its layers applied and
nothing held. Changes one led in this Mac's layers.json (the one layers-status.json names: the repo's at home base),
as a save from the app would, waits for it to land on both halves and the scan rate to come back, then puts the
file back byte for byte and measures that save too. The file is put back however the test ends, Ctrl-C included.

For each save: the live edit (both halves, ms), when layers.bin was on the keyboard, the copy to the other half,
the scan floor (CLAUDE.md: every second at 1,000 or more, 800 only in a burst of 1-2 s), and the dip (seconds under
95% of the baseline, its low, where the time went). Exit codes: 0 both saves landed, kept the floor and
the scans came back, 1 not, or the keyboard wasn't ready (it says why).
"""

import importlib.util
import json
import os
import re
import signal
import sys
import time
import zlib
from datetime import datetime, timedelta, timezone
from pathlib import Path

import scans  # tools/scans.py: the csv, the log, the dips

CONFIG = Path(os.environ.get("SAVETEST_CONFIG", Path.home() / "Documents/qmk-hid-host"))  # overridable, for a test
STATUS = CONFIG / "layers-status.json"
SYNC_STATUS = CONFIG / "sync-status.json"
LAYER, PART, ROW, COL = "_QWERTY", "leds", 0, 0  # the cell the test changes: the top left key's led
BASELINE_S = 10
SETTLE_MAX_S = 120
FLOOR, BURST_FLOOR, BURST_S = 1000, 800, 2  # the scan floor (CLAUDE.md): 1,000 a second; 800 only in a burst of 1-2 s  # how long to wait for a baseline without a dip
SETTLED_S = 5  # seconds at the baseline's rate that count as recovered
COPY_START_S = 30  # how long after layers.bin to look for the copy to the other half


def now():
    return datetime.now(timezone.utc)


def fail(text):
    print(f"FAIL: {text}")
    return 1


def status():
    try:
        return json.loads(STATUS.read_text())
    except (OSError, ValueError):
        return {}


def crc(data):
    return f"{zlib.crc32(data):08x}"


def gen_layers(path):
    # gen-layers.py's canonical_json, so the file is written as the app's LayerFile would (one row per line)
    script = path.parent / "gen-layers.py"
    if not script.exists():
        script = Path.home() / "git/qmk_firmware/keyboards/handwired/arcboard_mk22/keymaps/christrotter/gen-layers.py"
    spec = importlib.util.spec_from_file_location("gen_layers", script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Log:
    """The host log from where the test started, read as it grows."""

    def __init__(self):
        self.offset = scans.LOG.stat().st_size if scans.LOG.exists() else 0
        self.lines = []

    def poll(self):
        with scans.LOG.open("rb") as f:
            f.seek(self.offset)
            data = f.read()
        end = data.rfind(b"\n") + 1
        self.offset += end
        for line in data[:end].decode(errors="replace").splitlines():
            m = re.match(r"(\S+Z)\s+\w+\s+\S+:\s+(.*)", line)
            if m:
                try:
                    self.lines.append((scans.utc(m.group(1)), m.group(2)))
                except ValueError:
                    pass

    def find(self, pattern, since):
        for t, text in self.lines:
            m = re.search(pattern, text)
            if m and t >= since:
                return t, m
        return None


def rows_since(since):
    return [r for r in scans.read_seconds(since) if r["t"] >= since]


def secs(a, b):
    return f"{(b - a).total_seconds():.1f} s"


def watch(log, t0, target, normal, timeout):
    """Waits for the save of the file with crc `target`, made at t0, to land and the scans to come back."""
    live = put = copy_start = copy_end = recovered = None
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        time.sleep(0.5)
        log.poll()
        if not live:
            live = log.find(rf"live edit \d+: (\d+) cells on the keyboard in (\d+) ms \(layers\.json {target} ", t0)
        if not put:
            # or "already has": a put whose Commit reply came too late, found on the keyboard by the next check
            put = log.find(rf"(?:put|already has) layers\.bin (?:on the keyboard )?\((\d+) cells, from layers\.json {target}\)", t0)
        if not put:
            continue
        rows = rows_since(t0)
        after = [r for r in rows if r["t"] >= put[0]]
        if not copy_start:
            copying = [r for r in after if r["copy"] == "2"]
            if copying:
                copy_start = copying[0]["t"]
            elif after and (after[-1]["t"] - put[0]).total_seconds() > COPY_START_S:
                copy_start = put[0]  # no copy seen: the other half may have had it already
        if copy_start and not copy_end:
            # a failed copy ("!") isn't the end: the keyboard tries again by itself, so wait for "same"
            done = [r for r in after if r["t"] > copy_start and r["copy"] == "1"]
            if done:
                copy_end = done[0]
        if not copy_end:
            continue
        run = 0
        for r in (r for r in rows if r["t"] >= copy_end["t"]):
            run = run + 1 if int(r["scans"]) >= 0.95 * normal else 0
            if run == SETTLED_S:
                recovered = r["t"] - timedelta(seconds=SETTLED_S - 1)
                break
        if recovered and status().get("live", {}).get("target") is None:
            break
    failures = 0
    if put:
        copies = [r["copy"] for r in rows_since(put[0]) if not copy_end or r["t"] <= copy_end["t"]]
        failures = sum(1 for a, b in zip(copies, copies[1:]) if b == "3" and a != "3")
    return {"live": live, "put": put, "copy_start": copy_start, "copy_end": copy_end, "recovered": recovered,
            "failures": failures}


def floor(rows):
    """The scan floor (CLAUDE.md): every second at FLOOR or more; down to BURST_FLOOR only for up to BURST_S in a row."""
    low = [int(r["scans"]) for r in rows]
    if not low:
        return False, "no telemetry"
    run = longest = 0
    for n in low:
        run = run + 1 if n < FLOOR else 0
        longest = max(longest, run)
    under = sum(1 for n in low if n < FLOOR)
    text = f"lowest {min(low)}, {under} s under {FLOOR} (at most {longest} in a row)"
    if min(low) < BURST_FLOOR:
        return False, f"{text}: BROKEN, under {BURST_FLOOR}"
    if longest > BURST_S:
        return False, f"{text}: BROKEN, under {FLOOR} for more than {BURST_S} s"
    return True, f"{text}: kept"


def report(name, t0, seen, normal, log):
    print()
    print(f"== {name} (saved {scans.local(t0)})")
    ok = True
    if seen["live"]:
        t, m = seen["live"]
        print(f"  live edit: {m.group(1)} cells on both halves in {m.group(2)} ms, {secs(t0, t)} after the save")
    else:
        print("  live edit: not seen (over 64 cells, held, or it failed: see ./pipeline.sh logs)")
        ok = False
    if seen["put"]:
        t, m = seen["put"]
        print(f"  layers.bin: on the keyboard {secs(t0, t)} after the save ({m.group(1)} cells)")
    else:
        print("  layers.bin: not put in time")
        ok = False
    if seen["copy_end"]:
        end = seen["copy_end"]
        retried = f", after {seen['failures']} failed and tried again" if seen["failures"] else ""
        if seen["copy_start"] == (seen["put"] and seen["put"][0]):
            print(f"  other half: no copy seen; the copy reads same {secs(t0, end['t'])} after the save{retried}")
        else:
            print(f"  other half: copy from {secs(t0, seen['copy_start'])} to {secs(t0, end['t'])} after the save{retried}")
    else:
        print("  other half: the copy didn't finish in time")
        ok = False
    if seen["recovered"]:
        print(f"  scans back to normal {secs(t0, seen['recovered'])} after the save")
    else:
        print("  scans: not back to normal in time")
        ok = False
    end = seen["recovered"] or now()
    rows = [r for r in rows_since(t0 - timedelta(seconds=2)) if r["t"] <= end]
    floor_ok, floor_text = floor(rows)
    print(f"  scan floor: {floor_text}")
    ok = ok and floor_ok
    found = scans.dips(rows, normal)
    if not found:
        print("  no dip")
    for d in found:
        low = [int(r["scans"]) for r in d]
        total = lambda k: sum(scans.num(r, k) for r in d)
        run = max(scans.num(r, "storage_run_ms") for r in d)
        print(f"  dip {secs(t0, d[0]['t'])} to {secs(t0, d[-1]['t'])} after the save: {len(d)} s, low {min(low)}, "
              f"mean {sum(low) / len(low):.0f} (normal {normal:.0f}); file thread {total('storage_ms'):.0f} ms "
              f"(longest run {run:.1f} ms), idle {total('idle_ms'):.0f} ms, other {total('other_ms'):.0f} ms; "
              f"{total('reads'):.0f} flash reads ({total('read_kb'):.0f} KB), {total('pages'):.0f} pages, "
              f"{total('erases'):.0f} erases, {total('host_packets'):.0f} host packets, {total('split_rpcs'):.0f} rpcs")
    print("  host:")
    for t, text in log.lines:
        if t0 - timedelta(seconds=1) <= t <= end and scans.EVENTS.search(text):
            print(f"    {secs(t0, t):>7}  {text}")
    print("    " + scans.HEAD)
    for r in rows:
        print("    " + scans.row_text(r))
    return ok


def ready():
    s = status()
    if not s:
        return None, f"no {STATUS}: is the host running?"
    if s.get("keyboard") != "applied":
        return None, f"the keyboard's layers are {s.get('keyboard')!r}, not applied: wait for it, or ./pipeline.sh status"
    live = s.get("live") or {}
    if live.get("target") or live.get("batches"):
        return None, f"a live edit is still on its way to flash ({live}): wait a minute and try again"
    try:
        if json.loads(SYNC_STATUS.read_text()).get("incoming"):
            return None, "the keyboard's layer changes are held: answer the Keyboard tab's band first"
    except (OSError, ValueError):
        pass
    path = Path(s.get("layers_path") or "")
    if not path.is_file():
        return None, f"layers-status.json names no layers.json ({path})"
    rows = rows_since(now() - timedelta(seconds=5))
    if not rows:
        return None, f"no scan telemetry in the last 5 s ({scans.CSV}): flash firmware 5.23.0 or later, and is the keyboard awake?"
    return path, None


def main():
    args = sys.argv[1:]
    timeout = float(args[args.index("--timeout") + 1]) if "--timeout" in args else 150
    path, why = ready()
    if not path:
        return fail(why)
    original = path.read_bytes()
    module = gen_layers(path)
    data = json.loads(original)
    layer = next((l for l in data["layers"] if l["name"] == LAYER), None)
    if not layer:
        return fail(f"no {LAYER} layer in {path}")
    old = layer[PART][ROW][COL]
    new = "GREEN" if old == "RED" else "RED"
    layer[PART][ROW][COL] = new
    changed = module.canonical_json(data).encode()

    def put_back(*_):
        if path.read_bytes() != original:
            path.write_bytes(original)
            print(f"put {path.name} back")
        sys.exit(1)

    signal.signal(signal.SIGINT, put_back)
    signal.signal(signal.SIGTERM, put_back)
    print(f"{path}: {LAYER} {PART}[{ROW}][{COL}] {old} -> {new} and back; measuring the baseline for {BASELINE_S} s")
    # a baseline with a dip in it (a copy still running after a flash, say) isn't one: wait for a quiet stretch
    settle_until = time.monotonic() + SETTLE_MAX_S
    while True:
        start = now()
        time.sleep(BASELINE_S)
        base = sorted(int(r["scans"]) for r in rows_since(start))
        if len(base) < BASELINE_S // 2:
            return fail(f"only {len(base)} s of telemetry in {BASELINE_S} s")
        if base[0] >= 0.95 * base[-1]:
            break
        if time.monotonic() > settle_until:
            return fail(f"the scans didn't settle in {SETTLE_MAX_S} s (last {BASELINE_S} s: {base[0]}-{base[-1]}): the keyboard is busy; ./pipeline.sh scans")
        print(f"  not settled ({base[0]}-{base[-1]} scans); measuring again")
    normal = base[len(base) // 2]
    print(f"baseline: {normal} scans (median of {len(base)} s, {base[0]}-{base[-1]})")
    log = Log()
    ok = True
    try:
        for name, content in ((f"save 1: {old} -> {new}", changed), (f"save 2: back to {old}", original)):
            t0 = now()
            path.write_bytes(content)
            seen = watch(log, t0, crc(content), normal, timeout)
            ok = report(name, t0, seen, normal, log) and ok
            if not ok:
                break
            time.sleep(2)
    finally:
        if path.read_bytes() != original:
            path.write_bytes(original)
            print(f"\nput {path.name} back as it was; the host saves that to the keyboard as usual")
    print()
    print("PASS: both saves landed and the scans came back" if ok else "FAIL: see above")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
