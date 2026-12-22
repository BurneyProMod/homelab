#!/usr/bin/env python3
"""Compare expected homelab syslog senders with current files on the NAS.

Only logs/hosts/<sender>/ counts: it checks that each sender's own system log
(cron, systemd, sshd) is fresh. Container lines under services/ and other/ are
not looked at, so a sender that forwards only those would show as missing.
"""
from __future__ import annotations

import argparse
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

import yaml

MANUAL_SENDERS = {
    "opnsense",
    "homeassistant",
    "kws-rpi-1",  # UniFi-only forwarder; general host forwarding needs interactive sudo.
    "synology",
}
EXCLUDED = {
    "lxc-102": "DHCP reservation pending",
    "lxc-104": "DHCP reservation pending",
    "tvpc": "Windows workstation",
}


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--logs-root", type=Path, default=Path("/mnt/syn/logs"))
    p.add_argument("--inventory", type=Path, default=Path("inventory/hosts.yml"))
    p.add_argument("--groups", type=Path, default=Path("iac/ansible/inventory/groups.yml"))
    p.add_argument("--max-age-hours", type=float, default=24.0)
    p.add_argument("--now", type=float, default=time.time(),
                   help="Unix timestamp used for age checks (mainly for tests)")
    p.add_argument("--senders", help="Comma-separated inventory IDs to check instead of the full set")
    args = p.parse_args()
    if args.max_age_hours <= 0:
        p.error("--max-age-hours must be positive")
    return args


def load_senders(inventory_path: Path, groups_path: Path) -> tuple[dict[str, str], list[str]]:
    inv = yaml.safe_load(inventory_path.read_text())
    groups = yaml.safe_load(groups_path.read_text())
    expected = set(groups["all"]["children"]["rsyslog_forwarders"]["hosts"]) | MANUAL_SENDERS

    physical = inv["physical_hosts"]
    lxc = inv["guests"]["lxc"]
    vms = inv["guests"]["vm"]
    senders: dict[str, str] = {}
    for host in physical:
        senders[host["id"]] = host["name"]
    for prefix, guests in (("lxc", lxc), ("vm", vms)):
        for guest in guests:
            senders[f"{prefix}-{guest['id']}"] = f"{guest['name']}-{guest['id']}"
    return senders, sorted(expected)


def latest_log(root: Path, sender: str) -> tuple[float, Path] | None:
    host_dir = root / "hosts" / sender
    try:
        files = [p for p in host_dir.glob("*.log") if p.is_file()]
    except OSError as exc:
        raise RuntimeError(f"cannot inspect {host_dir}: {exc}") from exc
    if not files:
        return None
    latest = max(files, key=lambda p: p.stat().st_mtime)
    return latest.stat().st_mtime, latest


def main() -> int:
    args = parse_args()
    try:
        senders, expected = load_senders(args.inventory, args.groups)
        if args.senders:
            expected = sorted(set(args.senders.split(",")))
        unknown = set(expected) - set(senders)
        if unknown:
            raise RuntimeError(f"unknown inventory IDs: {', '.join(sorted(unknown))}")

        findings = 0
        for host_id in expected:
            sender = senders[host_id]
            latest = latest_log(args.logs_root, sender)
            if latest is None:
                print(f"MISSING {host_id} sender={sender} no current logs under hosts/{sender}/")
                findings += 1
                continue
            mtime, path = latest
            age_hours = max(0.0, (args.now - mtime) / 3600)
            stamp = datetime.fromtimestamp(mtime, timezone.utc).isoformat(timespec="seconds")
            status = "OK" if age_hours <= args.max_age_hours else "STALE"
            if status == "STALE":
                findings += 1
            print(f"{status} {host_id} sender={sender} age_hours={age_hours:.1f} latest={stamp} file={path}")

        if not args.senders:
            for host_id, reason in EXCLUDED.items():
                if host_id in senders:
                    print(f"EXCLUDED {host_id} sender={senders[host_id]} reason={reason}")
        print(f"SUMMARY expected={len(expected)} findings={findings} logs_root={args.logs_root}")
        return 1 if findings else 0
    except (OSError, KeyError, TypeError, ValueError, RuntimeError, yaml.YAMLError) as exc:
        print(f"ERROR {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
