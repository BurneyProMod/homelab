#!/usr/bin/env bash
# Read-only probe of one Linux host or container. Prints "### <section>" headers.
# Never prints environment variables; redacts secret-looking values in cron.
# Usage: bash probe-host.sh   (or piped: ssh host bash -s < probe-host.sh)
export LC_ALL=C PATH=$PATH:/usr/sbin:/sbin:/usr/local/bin
sec(){ echo "### $1"; }
redact(){ sed -E 's/((pass|token|secret|key|auth)[A-Za-z_]*=)[^ ]+/\1<redacted>/Ig'; }
SUDO=""; [ "$(id -u)" -ne 0 ] && sudo -n true 2>/dev/null && SUDO="sudo -n"

sec meta
echo "hostname=$(hostname)"
. /etc/os-release 2>/dev/null; echo "os=${PRETTY_NAME:-unknown}"
echo "kernel=$(uname -r)"
echo "virt=$(systemd-detect-virt 2>/dev/null || echo unknown)"
echo "uptime_s=$(cut -d. -f1 /proc/uptime)"
echo "ips=$(hostname -I 2>/dev/null | tr ' ' ',')"

sec systemd_failed
systemctl list-units --state=failed --no-legend --plain 2>/dev/null | awk '{print $1}'
sec systemd_enabled
systemctl list-unit-files --state=enabled --type=service,timer --no-legend 2>/dev/null | awk '{print $1}'
sec systemd_running
systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}'

sec cron
for u in root $(id -un); do echo "# user=$u"; $SUDO crontab -l -u "$u" 2>/dev/null | grep -vE '^\s*(#|$)' | redact; done
echo "# /etc/cron.d"; for f in /etc/cron.d/*; do [ -f "$f" ] || continue; grep -vE '^\s*(#|$)|^[A-Z_]+=' "$f" | sed "s|^|$(basename "$f"): |" | redact; done

sec listen
$SUDO ss -tlnpH 2>/dev/null | awk '{p=$6; sub(/.*\(\("/,"",p); sub(/".*/,"",p); print $4, p}' | sort -u

sec df
df -PT -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs 2>/dev/null | awk 'NR>1{print $7, $2, $3, $6}'

sec fstab
grep -vE '^\s*(#|$)' /etc/fstab 2>/dev/null

sec docker
if command -v docker >/dev/null 2>&1; then
  D="docker"; docker ps >/dev/null 2>&1 || D="$SUDO docker"
  ids=$($D ps -aq 2>/dev/null)
  [ -n "$ids" ] && $D inspect --format '{"name":"{{.Name}}","image":"{{.Config.Image}}","state":"{{.State.Status}}","health":"{{if .State.Health}}{{.State.Health.Status}}{{end}}","has_healthcheck":{{if .Config.Healthcheck}}true{{else}}false{{end}},"restart":"{{.HostConfig.RestartPolicy.Name}}","restarts":{{.RestartCount}},"started":"{{.State.StartedAt}}","project":"{{index .Config.Labels "com.docker.compose.project"}}","config_files":"{{index .Config.Labels "com.docker.compose.project.config_files"}}","workdir":"{{index .Config.Labels "com.docker.compose.project.working_dir"}}"}' $ids
  sec compose_files
  $D inspect --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' $ids 2>/dev/null | tr ',' '\n' | sort -u | while read -r f; do [ -n "$f" ] && { [ -r "$f" ] && sha256sum "$f" || $SUDO sha256sum "$f" 2>/dev/null || echo "unreadable $f"; }; done
else
  echo "none"
fi
