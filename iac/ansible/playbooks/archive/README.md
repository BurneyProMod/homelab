# Archived playbooks

Kept for reference only. Do not run these; their premises no longer hold.

| Playbook | Archived | Why |
| --- | --- | --- |
| `remove-burntv-mount.yml` | 2026-12-11 | Assumed `/mnt/burntv` (burndev NFS) was retired. It is not: burndev still exports it, and CTs 114 (files) and 123 (stash) mount it. The node mount failures came from burndev being down at node boot after the 2026-11-11 power cuts. Kept by decision on 2026-12-11. |
