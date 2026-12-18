#!/usr/bin/env python3
"""The keyboard's scan telemetry (firmware 5.23.0; src/telemetry.rs) against the host's log: each dip in the scan rate,
how low and how long, where the main loop's time went, and what the host was doing.

  tools/scans.py [MINUTES]     the last MINUTES (default 10)
  tools/scans.py --all [M]     every second too, not only the dips

A dip is a run of seconds under 95% of the window's normal scans (its 90th percentile) (gaps of up to 2 s joined). Times are local.
Columns per second: scans, longest pass (ms), file thread (ms) and its longest run without a break (ms), idle (main
loop waiting) / other threads (ms), flash pages programmed / sectors erased, flash reads and KB read (firmware 5.24.0; from 5.25.0 the chip's, after the line cache),
host file packets, file rpcs to the other half, copy (- unknown, = same, C copying,
! failed), the share of littlefs's reads the line cache answered (5.25.0). Exit codes: 0 ok, 1 no telemetry in the window.
"""

import csv
import os
import re
import statistics
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

LOGS = Path.home() / "Library/Logs"
CSV = Path(os.environ.get("SCANS_CSV", LOGS / "qmk-hid-host-scans.csv"))  # overridable, for a test
LOG = Path(os.environ.get("SCANS_LOG", LOGS / "qmk-hid-host.log"))
COPY = {"0": "-", "1": "=", "2": "C", "3": "!"}
# the host's lines worth seeing beside a dip
EVENTS = re.compile(r"live edit|backed up|put layers\.bin|pulled|no reply|sync now|merged|layers-factory|layer-names|flash")


def utc(text):
    return datetime.strptime(text[:23].rstrip("Z"), "%Y-%m-%dT%H:%M:%S.%f").replace(tzinfo=timezone.utc)


def local(t):
    return t.astimezone().strftime("%H:%M:%S")


def read_seconds(since):
    rows = []
    # the host keeps this file and .1 to .9 (.9 the oldest); a file last written before `since` has nothing for us
    paths = [CSV.with_suffix(f".{n}.csv") for n in range(9, 0, -1)] + [CSV]
    for path in paths:
        if not path.exists() or path.stat().st_mtime < since.timestamp():
            continue
        with path.open() as f:
            for r in csv.DictReader(f):
                try:
                    t = utc(r["time"])
                except (ValueError, KeyError):
                    continue
                if t >= since:
                    r["t"] = t
                    rows.append(r)
    return rows


def read_events(since):
    out = []
    if not LOG.exists():
        return out
    for line in LOG.read_text(errors="replace").splitlines()[-20000:]:
        m = re.match(r"(\S+Z)\s+\w+\s+\S+:\s+(.*)", line)
        if not m or not EVENTS.search(m.group(2)):
            continue
        try:
            t = utc(m.group(1))
        except ValueError:
            continue
        if t >= since:
            out.append((t, m.group(2)))
    return out


def num(r, k):
    # a column a file from an older host doesn't have (reads, read_kb, storage_run_ms: firmware 5.24.0) reads 0
    return float(r.get(k) or 0)


def row_text(r):
    return (f"{local(r['t'])}  {int(r['scans']):>5}  {int(r['longest_us']) / 1000:>5.1f}  {float(r['storage_ms']):>6.1f} "
            f"{num(r, 'storage_run_ms'):>5.1f} {float(r['idle_ms']):>6.1f} {float(r['other_ms']):>6.1f}  {r['pages']:>4} "
            f"{r['erases']:>3}  {num(r, 'reads'):>5.0f} {num(r, 'read_kb'):>6.1f}  {r['host_packets']:>4} "
            f"{r['split_rpcs']:>4}  {COPY.get(r['copy'], r['copy']):<4}  {r.get('cache_hit_pct') or '':>4}")


HEAD = "time      scans longest   file   run   idle  other  page ers  reads readKB  host  rpc  copy  hit%"


def dips(rows, normal):
    found, current, gap = [], [], 0
    for r in rows:
        low = int(r["scans"]) < 0.95 * normal
        if low:
            current.append(r)
            gap = 0
        elif current:
            gap += 1
            if gap > 2:
                found.append(current)
                current, gap = [], 0
    if current:
        found.append(current)
    return found


def main():
    args = sys.argv[1:]
    every = "--all" in args
    args = [a for a in args if a != "--all"]
    minutes = int(args[0]) if args else 10
    since = datetime.now(timezone.utc) - timedelta(minutes=minutes)
    rows = read_seconds(since)
    if not rows:
        print(f"no telemetry in the last {minutes} min ({CSV}): firmware 5.23.0 or later, and the host running?")
        return 1
    events = read_events(since - timedelta(seconds=30))
    scans = sorted(int(r["scans"]) for r in rows)
    normal = scans[int(len(scans) * 0.9) - 1 if len(scans) >= 10 else -1]  # the 90th percentile: a long dip isn't normal
    print(f"{len(rows)} s of telemetry from {local(rows[0]['t'])} to {local(rows[-1]['t'])}; normal (90th percentile) {normal:.0f} scans")
    if every:
        print(HEAD)
        for r in rows:
            print(row_text(r))
    found = dips(rows, normal)
    if not found:
        print("no dips")
    for d in found:
        start, end = d[0]["t"], d[-1]["t"]
        scans = [int(r["scans"]) for r in d]
        total = lambda k: sum(num(r, k) for r in d)
        print()
        print(f"dip {local(start)}-{local(end)}: {len(d)} s, low {min(scans)}, mean {statistics.mean(scans):.0f} "
              f"(normal {normal:.0f}); file thread {total('storage_ms'):.0f} ms, idle {total('idle_ms'):.0f} ms, "
              f"other {total('other_ms'):.0f} ms; longest file thread run {max(num(r, 'storage_run_ms') for r in d):.1f} ms; "
              f"{total('reads'):.0f} flash reads ({total('read_kb'):.0f} KB); {total('pages'):.0f} pages, {total('erases'):.0f} erases, "
              f"{total('host_packets'):.0f} host packets, {total('split_rpcs'):.0f} rpcs")
        for t, text in events:
            if start - timedelta(seconds=15) <= t <= end + timedelta(seconds=1):
                print(f"  {local(t)}  {text}")
        print("  " + HEAD)
        for r in d:
            print("  " + row_text(r))
    return 0


if __name__ == "__main__":
    sys.exit(main())
