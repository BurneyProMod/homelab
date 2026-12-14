#!/usr/bin/env bash
# Unit-test the Grafana alert queries with promtool (tests/promtool/).
# Each Grafana rule's refId A query becomes a Prometheus alert named by the
# rule uid, so the queries, selectors and no-data behaviour are exercised
# against synthetic series. Uses promtool from PATH, else the Prometheus
# image the monitoring stack runs (PROMTOOL_IMAGE overrides).
#   bash scripts/test-alert-rules.sh
set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MON="$REPO_DIR/iac/docker/kwsdisplay/monitoring"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

python3 - "$MON/grafana/provisioning/alerting/alert_rules.yml" > "$tmp/rules.yml" <<'PY'
import sys, yaml
src = yaml.safe_load(open(sys.argv[1]))
rules = []
for g in src["groups"]:
    for r in g["rules"]:
        a = next(q for q in r["data"] if q["refId"] == "A")
        rules.append({"alert": r["uid"], "expr": a["model"]["expr"]})
print(yaml.safe_dump({"groups": [{"name": "grafana", "rules": rules}]}, sort_keys=False))
PY
cp "$REPO_DIR/tests/promtool/alert-rules-test.yml" "$tmp/test.yml"
# The Prometheus image runs as nobody.
chmod 755 "$tmp"; chmod 644 "$tmp"/*.yml

if command -v promtool >/dev/null; then
  (cd "$tmp" && promtool test rules test.yml)
else
  image="${PROMTOOL_IMAGE:-$(sed -nE 's/^ *image: *(prom\/prometheus[^ ]*).*/\1/p' "$MON/compose.yaml" | head -1)}"
  docker run --rm -v "$tmp:/t:ro" -w /t --entrypoint promtool "$image" test rules test.yml
fi
