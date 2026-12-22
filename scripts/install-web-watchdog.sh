#!/usr/bin/env bash
# Install (or update) the Zimmer web watchdog on a host, and prove it is armed.
#
# scripts/install-worker-watchdog.sh runs this last, so every deploy that converges the
# worker watchdog converges this one, with the same ZIMMER_WATCHDOG_SSH_EXTRA. What the
# watchdog does is described in scripts/web-watchdog.sh.
#
# ZIMMER_WEB_WATCHDOG_RESTART (0 or 1, default 1) is written into the unit on every run:
# 0 collects evidence and pages without restarting anything.
#
# Usage: install-web-watchdog.sh <tailnet-host-or-ip>
set -euo pipefail

HOST="${1:?usage: install-web-watchdog.sh <tailnet-host-or-ip>}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESTART="${ZIMMER_WEB_WATCHDOG_RESTART:-1}"
case "$RESTART" in
  0 | 1) ;;
  *) echo "::error::ZIMMER_WEB_WATCHDOG_RESTART must be 0 or 1 (got '${RESTART}')"; exit 2 ;;
esac

# Same options, in the same order, as install-worker-watchdog.sh, which explains them.
SSH_OPTS=()
if [ -n "${ZIMMER_WATCHDOG_SSH_EXTRA:-}" ]; then
  read -r -a SSH_OPTS <<<"${ZIMMER_WATCHDOG_SSH_EXTRA}"
fi
SSH_OPTS+=(
  -o BatchMode=yes
  -o StrictHostKeyChecking=accept-new
  -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR
  -o ConnectTimeout=15
  -o ServerAliveInterval=10
  -o ServerAliveCountMax=3
)
# shellcheck disable=SC2029  # callers pass complete remote commands
run() { ssh "${SSH_OPTS[@]}" "root@${HOST}" "$@"; }
# shellcheck disable=SC2029
run_q() { ssh -n "${SSH_OPTS[@]}" "root@${HOST}" "$@"; }

echo "Installing the web watchdog on ${HOST}"

run 'cat > /usr/local/sbin/.zimmer-web-watchdog.new && chmod 0755 /usr/local/sbin/.zimmer-web-watchdog.new && mv /usr/local/sbin/.zimmer-web-watchdog.new /usr/local/sbin/zimmer-web-watchdog' \
  <"${SCRIPT_DIR}/web-watchdog.sh"

# gdb is what reads the stacks of a frozen process. Without it the watchdog still restarts
# web and still records /proc, so a failed install is a warning. NEEDRESTART_SUSPEND keeps
# this apt run from restarting services: restarting sysbox breaks the running worker.
run_q "command -v gdb >/dev/null || { export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1; timeout 300 sh -c 'apt-get -o DPkg::Lock::Timeout=60 update -qq; apt-get -o DPkg::Lock::Timeout=60 install -y -qq --no-install-recommends gdb' >/dev/null; }" ||
  echo "::warning::gdb could not be installed on ${HOST}; a frozen web process will be restarted without native or Ruby stacks"

run "cat > /etc/systemd/system/zimmer-web-watchdog.service" <<UNIT
[Unit]
Description=Zimmer web watchdog (restarts a web container that stops answering /up)
Documentation=https://github.com/tadasant/zimmer/issues/1818
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
Environment=ZIMMER_WEB_WATCHDOG_RESTART=${RESTART}
ExecStart=/usr/local/sbin/zimmer-web-watchdog
# Above the sum of the script's own limits, which add up to about 20 minutes at worst.
TimeoutStartSec=1800
UNIT

run "cat > /etc/systemd/system/zimmer-web-watchdog.timer" <<'UNIT'
[Unit]
Description=Run the Zimmer web watchdog every 30s
Documentation=https://github.com/tadasant/zimmer/issues/1818

[Timer]
OnBootSec=2min
OnUnitActiveSec=30s
AccuracySec=5s
Unit=zimmer-web-watchdog.service

[Install]
WantedBy=timers.target
UNIT

run_q "systemctl daemon-reload && systemctl enable --now zimmer-web-watchdog.timer >/dev/null"

# Once, now, so a probe that cannot run fails the deploy that shipped it.
if ! run_q "systemctl start zimmer-web-watchdog.service && systemctl is-active --quiet zimmer-web-watchdog.timer"; then
  echo "::error::the web watchdog is not running on ${HOST}"
  run_q "systemctl status zimmer-web-watchdog.timer --no-pager; journalctl -u zimmer-web-watchdog.service -n 30 --no-pager" || true
  exit 1
fi

echo "Web watchdog armed on ${HOST}; last run:"
run_q "journalctl -u zimmer-web-watchdog.service -n 5 --no-pager -o cat" || true
