#!/usr/bin/env python3
"""Inspect or update the existing BinDrive DSM task without recreating it.

TLS validates the NAS hostname over the app's loopback tunnel. Credentials stay
in Keychain. This script only accepts the known user-owned metadata index task.
API parameter reference: https://github.com/N4S4/synology-api/blob/master/synology_api/task_scheduler.py
"""
import argparse
import copy
import json
import subprocess
from pathlib import Path
from urllib.parse import urlencode

import certifi
import urllib3

TASK_NAME = "BinDrive NAS Metadata Index v1"
ACCOUNT = "share"
HOSTNAME = "nas.example.com"
COMMAND = "nice -n 19 /volume1/share/.bindrive-system/bin/bindrive-nas-indexer --max-age=24h"


def weekly_configuration(current):
    result = copy.deepcopy(current)
    if current.get("name") != TASK_NAME or current.get("owner") != ACCOUNT or current.get("type") != "script":
        raise ValueError("Task identity does not match BinDrive's user-owned index task")
    result["schedule"].update(week_day="0", hour=3, minute=30, date_type=0,
                              repeat_hour=0, repeat_min=0, repeat_date=0)
    result["extra"]["script"] = COMMAND
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true", help="apply Sunday 03:30 schedule")
    parser.add_argument("--run-if-stale", action="store_true", help="run known task; its 24h guard avoids redundant scans")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    root = Path.home() / "Library/Group Containers/YOUR_TEAM_ID.com.workbuddy.bindrive.shared/Library/Application Support/BinDrive"
    runtime = json.loads((root / "Tailscale/runtime.json").read_text())
    if runtime.get("status") != "ready" or not runtime.get("listen", "").startswith("127.0.0.1:"):
        raise RuntimeError("BinDrive loopback tunnel is not ready")
    base = "https://" + runtime["listen"]
    pool = urllib3.PoolManager(ca_certs=certifi.where(), cert_reqs="CERT_REQUIRED",
        assert_hostname=HOSTNAME, server_hostname=HOSTNAME,
        timeout=urllib3.Timeout(connect=8, read=30), retries=False)

    def call(fields, path="entry.cgi"):
        response = pool.request("POST", base + "/webapi/" + path,
            body=urlencode(fields).encode(), headers={"Content-Type": "application/x-www-form-urlencoded"})
        if response.status != 200:
            raise RuntimeError(f"DSM HTTP status {response.status}")
        payload = json.loads(response.data)
        if not payload.get("success"):
            raise RuntimeError(f"DSM API failure {payload.get('error')}")
        return payload.get("data", {})

    password = subprocess.check_output(["/usr/bin/security", "find-generic-password", "-s",
        "com.workbuddy.bindrive.synology-credential", "-a", ACCOUNT, "-w"],
        stderr=subprocess.DEVNULL).decode().rstrip("\n")
    sid = call(dict(api="SYNO.API.Auth", version=6, method="login", account=ACCOUNT,
        passwd=password, session="BinDriveNASMaintenance", format="sid"), "auth.cgi")["sid"]
    password = None
    try:
        def task_call(method, **params):
            return call(dict(api="SYNO.Core.TaskScheduler", version=1 if method in ("list", "run") else 2, method=method, _sid=sid, **params))
        listing = task_call("list", offset=0, limit=200)
        matches = [t for t in listing.get("tasks", []) if t.get("name") == TASK_NAME and t.get("owner") == ACCOUNT]
        if len(matches) != 1:
            raise RuntimeError("Expected exactly one existing BinDrive metadata task")
        task = matches[0]
        current = task_call("get", id=task["id"], real_owner=ACCOUNT)
        proposed = weekly_configuration(current)
        if args.apply:
            if not task.get("can_edit"):
                raise RuntimeError("DSM does not allow editing this task")
            task_call("set", id=task["id"], real_owner=ACCOUNT, owner=ACCOUNT,
                name=current["name"], enable=json.dumps(current["enable"]), type=current["type"],
                schedule=json.dumps(proposed["schedule"]), extra=json.dumps(proposed["extra"]))
            after = task_call("get", id=task["id"], real_owner=ACCOUNT)
            if after["schedule"]["week_day"] != "0" or after["extra"]["script"] != COMMAND:
                raise RuntimeError("Schedule readback does not match requested configuration")
        else:
            after = current
        if args.run_if_stale:
            if after["extra"]["script"] != COMMAND or not task.get("can_run"):
                raise RuntimeError("Refusing to run an unexpected or unguarded task")
            task_call("run", tasks=json.dumps([dict(id=task["id"], real_owner=ACCOUNT)]))
        result = dict(before=current, after=after, proposed=proposed, applied=args.apply,
                      runRequested=args.run_if_stale,
                      listing=task_call("list", offset=0, limit=200).get("tasks", []))
        result["listing"] = [t for t in result["listing"] if t.get("id") == task["id"]]
        output = json.dumps(result, ensure_ascii=False, indent=2) + "\n"
        if args.output:
            args.output.parent.mkdir(parents=True, exist_ok=True)
            args.output.write_text(output)
        print(output)
    finally:
        call(dict(api="SYNO.API.Auth", version=6, method="logout", session="BinDriveNASMaintenance", _sid=sid), "auth.cgi")
        pool.clear()


if __name__ == "__main__":
    main()
