"""Edge (Caddy) rules used by scripts/check-policy.py.

caddy_sites(text): parse config/caddy/Caddyfile into
    {host: {"edge_auth": [...], "lan_only": bool, "upstream": str}}
  edge_auth lists what Caddy itself enforces: "forward-auth" (Authentik
  outpost, via the snippet or written inline) and "basic".

edge_violations(sites, public_hosts): inventory/network.yml public_hosts must
  list exactly the Caddy sites, with the same upstream and edge_auth, and
  every site must be gated to LAN/WireGuard unless the entry says
  `access: public`.
"""
from __future__ import annotations

import re

_SITE = re.compile(r"^([a-z0-9.-]+\.[a-z]+) \{\n(.*?)^\}", re.S | re.M)
_ADDR = r"([A-Za-z0-9.:/-]+)"


def _upstream(body: str) -> str:
    m = re.search(r"import (?:proxy_lan|forward_auth) " + _ADDR, body)
    if m:
        return m.group(1)
    targets = [t for t in re.findall(r"^\s*reverse_proxy " + _ADDR, body, re.M)
               if not t.startswith("/")]
    return targets[-1] if targets else ""


def caddy_sites(text: str) -> dict[str, dict]:
    sites = {}
    for host, body in _SITE.findall(text):
        auth = []
        if "import forward_auth" in body or re.search(r"^\s*forward_auth ", body, re.M):
            auth.append("forward-auth")
        if re.search(r"^\s*basic_?auth\b", body, re.M):
            auth.append("basic")
        sites[host] = {
            "edge_auth": auth,
            "lan_only": "import proxy_lan" in body or "remote_ip" in body,
            "upstream": _upstream(body),
        }
    return sites


def edge_violations(sites: dict[str, dict], public_hosts: list[dict]) -> list[str]:
    out = []
    inv = {e["host"]: e for e in public_hosts or []}
    for host in sorted(set(sites) - set(inv)):
        out.append(f"{host}: served by Caddy but missing from network.yml public_hosts")
    for host in sorted(set(inv) - set(sites)):
        out.append(f"{host}: in network.yml public_hosts but not served by Caddy")
    for host in sorted(set(sites) & set(inv)):
        site, entry = sites[host], inv[host]
        want = sorted(entry.get("edge_auth") or [])
        if sorted(site["edge_auth"]) != want:
            out.append(f"{host}: edge_auth {want} in network.yml, Caddy enforces {sorted(site['edge_auth'])}")
        if site["upstream"] != str(entry.get("upstream", "")):
            out.append(f"{host}: upstream {entry.get('upstream')!r} in network.yml, Caddy uses {site['upstream']!r}")
        if not site["lan_only"] and entry.get("access") != "public":
            out.append(f"{host}: not gated to LAN/WireGuard (gate it, or declare access: public)")
        if not entry.get("app_auth"):
            out.append(f"{host}: no app_auth recorded")
    return out
