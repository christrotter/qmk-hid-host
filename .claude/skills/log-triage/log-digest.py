#!/usr/bin/env python3
"""Boil the mk22 setup's logs down to one digest of what went wrong, for the log-triage skill.

Usage: log-digest.py [--days N] [--out PATH]

Reads, for the last N days (default 7), every rolled-over file of:
  ~/Library/Logs/qmk-hid-host.log (+ .N.log)    the host: WARN and ERROR lines, host restarts, the tray's exits
  ~/Library/Logs/qmk-hid-host-flash.log         Build & Flash: lines that say something failed
  ~/Library/Logs/qmk-hid-host-scans.csv (+ .N)  the keyboard's scan telemetry: seconds under the scan floor
Lines are grouped by signature: the message with numbers, hex ids, addresses and times replaced, so the same problem
counts once. INFO lines are reported only when one signature is unusually chatty (a loop or a flapping state).
The meeting doctor's per-run files are left out: they're diagnostics the user runs on purpose.

Writes the digest as markdown to --out (default ~/git/qmk-hid-host/target/log-triage/digest.md) and prints its path
and a one-line summary. Times are UTC, as in the logs. Exit 0 ok, 1 no logs found.
"""
import argparse
import csv
import glob
import os
import re
import sys
from collections import defaultdict
from datetime import datetime, timedelta, timezone

HOME = os.path.expanduser("~")
LOGS = f"{HOME}/Library/Logs"
OUT = f"{HOME}/git/qmk-hid-host/target/log-triage/digest.md"
MASTER = "arcboard_mk22"
FLOOR = 1000  # master scans/s (the user, 2026-12-18)
BURST_FLOOR = 800  # allowed only for a burst of 1-2 s
CHATTY_PER_HOUR = 600  # an INFO signature logged more than this in one hour is reported
EXAMPLE_LEN = 400

HOST_LINE = re.compile(r"^(\d{4}-\d\d-\d\dT[\d:.]+Z)\s+(TRACE|DEBUG|INFO|WARN|ERROR)\s+(\S+?):\s(.*)$")
FLASH_LINE = re.compile(r"^(\d{4}-\d\d-\d\dT[\d:.]+Z)\s+(.*)$")
FLASH_BAD = re.compile(r"fail|error|✗|traceback|exception|stopped|refused|timed? ?out|mismatch|could not|couldn't|can't",
                       re.IGNORECASE)
FLASH_FINE = re.compile(r"no error condition|setting timeout", re.IGNORECASE)  # dfu-util's normal chatter
TRAY_EXIT = re.compile(r"^\[tray\] host exited, (.*)$")


def utc(text):
    text = text.rstrip("Z")
    if "." in text:
        head, frac = text.split(".", 1)
        text = f"{head}.{frac[:6]}"
        return datetime.strptime(text, "%Y-%m-%dT%H:%M:%S.%f").replace(tzinfo=timezone.utc)
    return datetime.strptime(text, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)


def signature(msg):
    s = re.sub(r"\b\d{1,3}(\.\d{1,3}){3}(:\d+)?\b", "<ip>", msg)
    s = re.sub(r"\b\d{4}-\d\d-\d\d[T ][\d:.]+Z?\b", "<time>", s)
    s = re.sub(r"\b\d{8}-\d{6}\b", "<stamp>", s)
    s = re.sub(r"\b(0x)?[0-9A-Fa-f]{8,}\b", "<hex>", s)
    s = re.sub(r"\b0x[0-9A-Fa-f]+\b", "<hex>", s)
    s = re.sub(r"(?<![A-Za-z_\d])\d+(\.\d+)?", "N", s)  # keeps names like arcboard_mk22
    s = re.sub(r"[{\[].*[}\]]$", "<payload>", s)  # a trailing json body (wled calls) varies per call
    s = re.sub(r"\s+", " ", s).strip()
    return s[:200]


def files(stem, ext):
    """The current file and its rollovers, oldest first."""
    found = glob.glob(f"{LOGS}/{stem}.{ext}") + glob.glob(f"{LOGS}/{stem}.[0-9].{ext}") + glob.glob(f"{LOGS}/{stem}.[0-9][0-9].{ext}")

    def age(path):
        m = re.search(r"\.(\d+)\.[a-z]+$", path)
        return -(int(m.group(1)) if m else 0)

    return sorted(set(found), key=age)


class Group:
    def __init__(self):
        self.count = 0
        self.first = None
        self.last = None
        self.days = set()
        self.hours = defaultdict(int)
        self.example = ""

    def add(self, t, line):
        self.count += 1
        if self.first is None or t < self.first:
            self.first = t
        if self.last is None or t >= self.last:
            self.last = t
            self.example = line[:EXAMPLE_LEN]
        self.days.add(t.date())
        self.hours[t.replace(minute=0, second=0, microsecond=0)] += 1


def fmt(t):
    return t.strftime("%m-%d %H:%M") if t else "-"


def read_host(since):
    groups = defaultdict(Group)  # (level, target, signature)
    starts, exits = [], defaultdict(list)
    paths = files("qmk-hid-host", "log")
    last_t = None
    for path in paths:
        with open(path, errors="replace") as f:
            for raw in f:
                line = raw.rstrip("\n")
                m = HOST_LINE.match(line)
                if not m:
                    e = TRAY_EXIT.match(line)
                    if e and last_t and last_t >= since:
                        exits[e.group(1)].append(last_t)
                    continue
                t = utc(m.group(1))
                last_t = t
                if t < since:
                    continue
                level, target, msg = m.group(2), m.group(3), m.group(4)
                if level == "INFO" and msg.startswith("host: started"):
                    starts.append(t)
                if level in ("TRACE", "DEBUG"):
                    continue
                groups[(level, target, signature(msg))].add(t, line)
    return paths, groups, starts, exits


def read_flash(since):
    groups = defaultdict(Group)
    paths = files("qmk-hid-host-flash", "log")
    for path in paths:
        with open(path, errors="replace") as f:
            for raw in f:
                m = FLASH_LINE.match(raw.rstrip("\n"))
                if not m or not FLASH_BAD.search(m.group(2)) or FLASH_FINE.search(m.group(2)):
                    continue
                t = utc(m.group(1))
                if t >= since:
                    groups[signature(m.group(2))].add(t, raw.rstrip("\n"))
    return paths, groups


def read_scans(since):
    """Episodes of the master under the floor: runs of seconds under FLOOR, gaps of up to 2 s joined."""
    paths = files("qmk-hid-host-scans", "csv")
    rows = []
    for path in paths:
        with open(path, errors="replace") as f:
            for row in csv.DictReader(f):
                try:
                    if row.get("device") != MASTER:
                        continue
                    t = utc(row["time"])
                    if t >= since:
                        rows.append((t, int(row["scans"]), row))
                except (KeyError, ValueError, TypeError):
                    continue
    rows.sort(key=lambda r: r[0])
    episodes, cur = [], None
    for t, scans, row in rows:
        if scans < FLOOR:
            if cur and (t - cur["end"]).total_seconds() <= 3:
                cur["end"] = t
                cur["seconds"] += 1
                cur["low"] = min(cur["low"], scans)
            else:
                cur = {"start": t, "end": t, "seconds": 1, "low": scans}
                episodes.append(cur)
    # within the rule: 1-2 s and never under BURST_FLOOR
    breaking = [e for e in episodes if e["seconds"] > 2 or e["low"] < BURST_FLOOR]
    return paths, len(rows), episodes, breaking


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=float, default=7)
    ap.add_argument("--out", default=OUT)
    args = ap.parse_args()
    now = datetime.now(timezone.utc)
    since = now - timedelta(days=args.days)

    host_paths, host, starts, exits = read_host(since)
    flash_paths, flash = read_flash(since)
    scan_paths, scan_rows, episodes, breaking = read_scans(since)
    if not (host_paths or flash_paths or scan_paths):
        print(f"log-digest: no logs in {LOGS}")
        return 1

    out = []
    w = out.append
    w(f"# Log digest, {fmt(since)} to {fmt(now)} UTC ({args.days:g} days)\n")
    w("Files: " + ", ".join(os.path.basename(p) for p in host_paths + flash_paths + scan_paths) + "\n")
    oldest = None
    for p in host_paths[:1]:
        with open(p, errors="replace") as f:
            for raw in f:
                m = HOST_LINE.match(raw)
                if m:
                    oldest = utc(m.group(1))
                    break
    if oldest and oldest > since:
        w(f"**Coverage gap:** the oldest host log line is {fmt(oldest)}; earlier lines were rolled away.\n")

    w("## Host restarts and exits\n")
    w(f"- `host: started` {len(starts)} times" + (f", by day: {dict(sorted((d.strftime('%m-%d'), sum(1 for s in starts if s.date() == d)) for d in {s.date() for s in starts}))}" if starts else "") + "\n")
    for how, ts in sorted(exits.items(), key=lambda kv: -len(kv[1])):
        note = " (signal 15: a deploy, a restart or quitting the app)" if how == "signal 15" else ""
        w(f"- tray: host exited, {how}: {len(ts)} times, last {fmt(max(ts))}{note}\n")

    for level in ("ERROR", "WARN"):
        rows = sorted(((k, g) for k, g in host.items() if k[0] == level), key=lambda kg: -kg[1].count)
        w(f"\n## Host {level} ({len(rows)} signatures, {sum(g.count for _, g in rows)} lines)\n")
        for (lvl, target, sig), g in rows:
            peak = max(g.hours.values())
            w(f"### {g.count}x `{target}`: {sig}\n")
            w(f"- seen on {len(g.days)} day(s), first {fmt(g.first)}, last {fmt(g.last)}, peak {peak}/hour\n")
            w(f"- latest: `{g.example}`\n")

    chatty = sorted(((k, g) for k, g in host.items() if k[0] == "INFO" and max(g.hours.values()) > CHATTY_PER_HOUR),
                    key=lambda kg: -kg[1].count)
    w(f"\n## Chatty INFO (over {CHATTY_PER_HOUR}/hour; {len(chatty)} signatures)\n")
    for (lvl, target, sig), g in chatty:
        w(f"### {g.count}x `{target}`: {sig}\n")
        w(f"- peak {max(g.hours.values())}/hour, first {fmt(g.first)}, last {fmt(g.last)}\n")
        w(f"- latest: `{g.example}`\n")

    rows = sorted(flash.items(), key=lambda kg: -kg[1].count)
    w(f"\n## Build & Flash failures ({len(rows)} signatures)\n")
    for sig, g in rows:
        w(f"### {g.count}x {sig}\n")
        w(f"- first {fmt(g.first)}, last {fmt(g.last)}\n")
        w(f"- latest: `{g.example}`\n")

    w(f"\n## Scan floor ({MASTER}, {scan_rows} seconds of telemetry)\n")
    w(f"- {len(episodes)} dips under {FLOOR}; {len(breaking)} break the floor rule (over 2 s, or under {BURST_FLOOR})\n")
    for e in sorted(breaking, key=lambda e: (e["low"], -e["seconds"]))[:15]:
        w(f"  - {fmt(e['start'])}:{e['start'].strftime('%S')}, {e['seconds']} s, low {e['low']}\n")
    if breaking:
        w("- `./pipeline.sh scans` reads one window with the host's lines around it\n")

    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    with open(args.out, "w") as f:
        f.write("\n".join(line.rstrip("\n") for line in out) + "\n")
    errs = sum(1 for k in host if k[0] == "ERROR")
    warns = sum(1 for k in host if k[0] == "WARN")
    print(f"log-digest: {args.out}: {errs} error and {warns} warning signatures, {len(chatty)} chatty, "
          f"{len(flash)} flash failures, {len(breaking)} scan-floor breaks, {len(starts)} host starts")
    return 0


if __name__ == "__main__":
    sys.exit(main())
