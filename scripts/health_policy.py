"""Which failed systemd units are real problems (used by scripts/audit/compare.py).

Inside an unprivileged LXC some mounts always fail (no permission for
mqueue, /run/lock, tmpfs /tmp, rpc_pipefs, debugfs and friends); that is
noise there and only there. On a physical host or VM the same unit failing
is a real problem and is reported. Other accepted failures are listed per
host in inventory/hosts.yml `known_failed_units`.
"""
from __future__ import annotations

import re

LXC_NOISE_UNITS = re.compile(r"^(dev-mqueue|run-lock|tmp|run-rpc_pipefs|sys-kernel-.*)\.mount$")


def unexpected_failed_units(probe: str, units: list[str], known: set[str]) -> list[str]:
    """probe: audit probe name ("ct<vmid>-<name>" for an LXC, else the host id).
    known: "<host>:<unit>" pairs accepted in the inventory."""
    is_lxc = re.match(r"ct\d+-", probe) is not None
    return [u for u in units
            if not (is_lxc and LXC_NOISE_UNITS.match(u)) and f"{probe}:{u}" not in known]
