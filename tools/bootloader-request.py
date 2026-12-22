#!/usr/bin/env python3
"""Sends one request to the host's Bootloader side (src/bootloader.rs; the firmware's bootloader.md, step 4) and waits
for its answer, as the menu-bar app's Bootloader tab will: writes bootloader-run.json (the run, naming the board) and
bootloader-request.json next to the config, keeps the run file fresh while it waits, and prints the outcome from
bootloader-status.json.

    tools/bootloader-request.py SERIAL info
    tools/bootloader-request.py SERIAL pull
    tools/bootloader-request.py SERIAL wipe [--this-half]
    tools/bootloader-request.py SERIAL push-files --backup bootloader-backups/<SERIAL>/<time>
    tools/bootloader-request.py SERIAL write-settings --writes '[{"offset": 15, "hex": "05"}]' [--then-reboot]
    tools/bootloader-request.py SERIAL hold      keeps the run on (the sync leaves the board alone) until Ctrl-C

SERIAL is the USB serial of the half plugged in (the full 32 characters, as usb-devices.json lists it). The board the
host is using is refused unless --live-board is given. The run file goes stale 30 s after this exits, and the file sync
picks the board up again then.

Prints the status json; the host's log has "bootloader: ..." lines. Exit codes: 0 ok, 1 the request failed, 2 bad
arguments, 3 no answer from the host (not running, or an older build) within --timeout.
"""

import argparse
import json
import os
import random
import sys
import time

CONFIG_DIR = os.path.expanduser("~/Documents/qmk-hid-host")
RUN_FILE = "bootloader-run.json"
REQUEST_FILE = "bootloader-request.json"
STATUS_FILE = "bootloader-status.json"
RENEW = 5  # s between rewrites of the run file (the host takes 30 s as stale)


def write_json(path, value):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(value, f, indent=2)
    os.replace(tmp, path)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("serial")
    p.add_argument("action", choices=["info", "pull", "wipe", "push-files", "write-settings", "hold"])
    p.add_argument("--backup", help="push-files: a pull's folder, as its result names it")
    p.add_argument("--this-half", action="store_true", help="wipe: only the half plugged in")
    p.add_argument("--writes", help="write-settings: a json list of {offset, hex}")
    p.add_argument("--then-reboot", action="store_true", help="write-settings: reboot the half after")
    p.add_argument("--live-board", action="store_true", help="allow the board the host is using")
    p.add_argument("--timeout", type=float, default=120, help="s to wait for the answer (default 120)")
    p.add_argument("--config-dir", default=CONFIG_DIR)
    a = p.parse_args()

    run = {"serials": [a.serial.upper()], "live_board": a.live_board}
    run_path = os.path.join(a.config_dir, RUN_FILE)
    write_json(run_path, run)
    if a.action == "hold":
        print(f"holding the run on {a.serial.upper()} (Ctrl-C to stop)", flush=True)
        try:
            while True:
                time.sleep(RENEW)
                write_json(run_path, run)
        except KeyboardInterrupt:
            return 0

    request = {"id": random.randint(1, 1 << 30), "action": a.action, "serial": a.serial.upper(), "live_board": a.live_board}
    if a.action == "push-files":
        if not a.backup:
            p.error("push-files needs --backup")
        request["backup"] = a.backup
    if a.action == "wipe" and a.this_half:
        request["this_half"] = True
    if a.action == "write-settings":
        if not a.writes:
            p.error("write-settings needs --writes")
        request["writes"] = json.loads(a.writes)
        request["then_reboot"] = a.then_reboot
    write_json(os.path.join(a.config_dir, REQUEST_FILE), request)

    status_path = os.path.join(a.config_dir, STATUS_FILE)
    start = renewed = time.time()
    last_step = None
    while time.time() - start < a.timeout:
        time.sleep(0.25)
        if time.time() - renewed >= RENEW:
            write_json(run_path, run)
            renewed = time.time()
        try:
            with open(status_path) as f:
                status = json.load(f)
        except (OSError, ValueError):
            continue
        if status.get("id") != request["id"]:
            continue
        if status.get("state") == "running":
            if status.get("step") != last_step:
                last_step = status.get("step")
                print(f"  {time.time() - start:5.1f} s  {last_step}", flush=True)
            continue
        print(json.dumps(status, indent=2))
        return 0 if status.get("ok") else 1
    print(f"no answer from the host within {a.timeout:.0f} s (is it running a build with bootloader.rs?)", file=sys.stderr)
    return 3


if __name__ == "__main__":
    sys.exit(main())
