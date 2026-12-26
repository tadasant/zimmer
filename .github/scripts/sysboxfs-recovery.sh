#!/usr/bin/env bash
# Proves, under a real sysbox, systemd and Docker, what scripts/worker-watchdog.sh does about a
# sysbox-fs that stops answering (docs/operate/nested-docker.md, "Recovering a hung sysbox-fs"):
#
#   busy        load on a healthy sysbox-fs: not recovered
#   slow        a sysbox-fs that answers, but takes seconds to: not recovered
#   disarmed    a hang on a host that has not opted in: reported, nothing touched
#   armed       the same hang, opted in: cleared, with nothing left blocked
#   cut-short   a recovery killed with the worker down: the next run finishes it
#
# The hang is SIGSTOP on sysbox-fs: requests are sent and never answered, which is what its
# clients see in a deadlock. `HANG=deadlock` provokes the real one instead, with stock runc on
# sysbox 0.7.0; it is a race, so CI does not depend on it.
#
# The watchdog is put on this machine by its own installer and run by its own unit. Only two
# things are not the real ones: `ssh`, which runs the command here, and the web container that
# pages go out through, which writes them to a file.
#
# DISPOSABLE MACHINES ONLY. It hangs the host's sysbox-fs on purpose. Needs an image tagged
# `worker`, built from .github/nested-docker/Dockerfile.
set -euo pipefail

HANG="${HANG:-stopped}"
STATE=/var/lib/zimmer-worker-watchdog
UNIT=zimmer-worker-watchdog
# One read must be unanswered this long. Shorter than the default 300 to keep the job short;
# the slow daemon below takes a third of it to answer.
AFTER=45
failures=0
work=$(mktemp -d)
load_pids=()
worker_options=()
# Stock runc for the nested containers, in place of the wrapper that avoids the deadlock.
[ "$HANG" = "stopped" ] || worker_options=(-v /dev/null:/rails/bin/nested-docker/runc)

[ "${GITHUB_ACTIONS:-}" = "true" ] || { echo "this breaks the machine it runs on; CI only"; exit 1; }

expect() { # <what> <wanted> <got>
  if [ "$2" = "$3" ]; then
    echo "ok: $1 ($3)"
  else
    echo "::error::$1: wanted '$2', got '$3'"
    failures=$((failures + 1))
  fi
}

started() { docker inspect -f '{{.State.StartedAt}}' zimmer-worker; }
fs_pid() { systemctl show -p MainPID --value sysbox-fs; }
pages() { docker exec zimmer-web cat /tmp/pages 2>/dev/null || true; }
outcomes() { pages | sed -n 's/^ *"outcome": "\([a-z]*\)".*/\1/p' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' '; }
journal() { sudo journalctl -u "$UNIT" --no-pager -o cat --since "$1"; }
check() { sudo systemctl start "$UNIT.service"; }
blocked_list() {
  sudo sh -c "grep -sHE '^(request_wait_answer|_*fuse_)' /proc/[0-9]*/task/*/wchan" | grep -v fuse_dev_ |
    while IFS= read -r line; do
      task=${line%/wchan:*}
      echo "${line} ($(sudo cat "${task}/comm" 2>/dev/null)) $(sudo cat "${task}/stack" 2>/dev/null | head -8 | tr '\n' ' ')"
    done || true
}
blocked() { blocked_list | grep -c . || true; }

# The most requests waiting on any one connection. The glob needs root as much as the files do.
most_waiting() { sudo sh -c 'cat /sys/fs/fuse/connections/*/waiting' | sort -n | tail -1; }

# settle <armed: 0 or 1>: a fresh worker and a watchdog that remembers nothing.
settle() {
  docker rm -f zimmer-worker >/dev/null 2>&1 || true
  sudo rm -rf "$STATE"
  docker exec zimmer-web rm -f /tmp/pages
  docker run -d --init --name zimmer-worker --label service=zimmer --label role=worker \
    --runtime=sysbox-runc --user 0:0 --restart unless-stopped -e ZIMMER_NESTED_DOCKER=1 "${worker_options[@]}" \
    worker /rails/bin/docker-entrypoint sleep infinity >/dev/null
  wait_for_nested
  docker save busybox | timeout 120 docker exec -i zimmer-worker docker load >/dev/null
  printf '%s\n' "ZIMMER_WATCHDOG_FS_RECOVER=$1" "ZIMMER_WATCHDOG_FS_RECOVER_AFTER=$AFTER" \
    "ZIMMER_WATCHDOG_PROBE_TIMEOUT=5" | sudo tee /etc/default/zimmer-worker-watchdog >/dev/null
  since=$(date '+%Y-%m-%d %H:%M:%S')
}

wait_for_nested() {
  for _ in $(seq 60); do
    if timeout 10 docker exec zimmer-worker docker info >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  echo "::error::the nested dockerd did not come up"
  docker logs --tail 20 zimmer-worker || true
  docker top zimmer-worker -eo pid,ppid,stat,wchan:30,args || true
  docker exec zimmer-worker tail -20 /var/log/zimmer/dockerd.log || true
  sudo journalctl -u sysbox-fs --no-pager -o cat | grep -v reaper | tail -30 || true
  exit 1
}

hang() {
  if [ "$HANG" = "stopped" ]; then
    sudo kill -STOP "$(fs_pid)"
    return
  fi
  echo "starting containers with stock runc until sysbox-fs deadlocks"
  timeout 20 docker exec -d zimmer-worker sh -c \
    'while :; do seq 200 | xargs -P 8 -I{} docker run --rm busybox true; done >/dev/null 2>&1'
  for i in $(seq 300); do
    if [ "$(blocked)" -gt 0 ]; then
      sleep 20
      # Still the same one twenty seconds later, by the kernel's own account.
      if [ "$(most_waiting)" -gt 0 ] &&
        ! timeout 10 docker exec zimmer-worker cat /proc/sys/net/ipv4/ip_unprivileged_port_start >/dev/null 2>&1; then
        echo "deadlocked after about ${i} looks:"
        blocked_list | head -20
        return
      fi
    fi
    sleep 2
  done
  echo "::error::no deadlock in ten minutes, so there was nothing to recover"
  exit 1
}

# An agent that was live when it happened, blocked like the ones on 2026-12-15.
blocked_agent() { timeout 10 docker exec -d zimmer-worker cat /proc/uptime || true; }

# until_outcome <outcome> <seconds>: check once every ten seconds until a page says so.
until_outcome() {
  local deadline=$((SECONDS + $2))
  while [ "$SECONDS" -lt "$deadline" ]; do
    check
    if [[ "$(outcomes)" == *"$1="* ]]; then return 0; fi
    sleep 10
  done
  return 1
}

show() { journal "$since" | grep -v '^$' | tail -"${1:-40}"; }
finish_load() { for p in "${load_pids[@]}"; do sudo kill "$p" 2>/dev/null || true; done; load_pids=(); }

trap 'finish_load; sudo pkill -CONT -x sysbox-fs || true' EXIT

echo "--- install the watchdog with its own installer"
cat >"$work/ssh" <<'SSH'
#!/usr/bin/env bash
if [[ " $* " == *" -n "* ]]; then exec sudo bash -c "${!#}" </dev/null; fi
exec sudo bash -c "${!#}"
SSH
chmod +x "$work/ssh"
docker pull -q busybox >/dev/null
# The watchdog runs `docker exec <web> bin/rails`, so the stand-in has one, relative to /app.
docker run -d --name zimmer-web -w /app busybox sh -c \
  'mkdir -p /app/bin && printf "#!/bin/sh\ncat >>/tmp/pages\necho >>/tmp/pages\n" >/app/bin/rails && chmod +x /app/bin/rails && exec sleep 100000' >/dev/null
PATH="$work:$PATH" ZIMMER_WATCHDOG_RECOVER=0 ZIMMER_WATCHDOG_FS_RECOVER=1 \
  bash scripts/install-worker-watchdog.sh localhost
expect "the installer declared recovery on" "ZIMMER_WATCHDOG_FS_RECOVER=1" \
  "$(grep '^ZIMMER_WATCHDOG_FS_RECOVER=' /etc/default/zimmer-worker-watchdog)"
# The checks below are started by hand, so that each one's effect can be looked at.
sudo systemctl stop "$UNIT.timer" zimmer-web-watchdog.timer

if [ "$HANG" = "stopped" ]; then
  echo "--- busy: load on a healthy sysbox-fs, armed"
  settle 1
  before=$(started)
  # Threads that never stop asking, and container starts, which make sysbox-fs do the most work.
  for _ in 1 2 3 4 5 6; do
    docker exec zimmer-worker sh -c 'while :; do cat /proc/uptime /proc/sys/kernel/pid_max /proc/sys/net/ipv4/ip_unprivileged_port_start; done' >/dev/null &
    load_pids+=($!)
  done
  docker exec zimmer-worker sh -c 'while :; do seq 20 | xargs -P 4 -I{} docker run --rm busybox true; done' >/dev/null 2>&1 &
  load_pids+=($!)
  most=0
  for _ in $(seq 10); do
    check
    now=$(most_waiting)
    [ "$now" -le "$most" ] || most=$now
    sleep 8
  done
  show 24
  echo "most requests seen waiting at once: ${most}"
  finish_load
  expect "busy: the worker was not restarted" "$before" "$(started)"
  expect "busy: nobody was paged" "" "$(outcomes)"

  echo "--- slow: sysbox-fs answers only every fifteenth second, armed"
  settle 1
  before=$(started) pid=$(fs_pid)
  ( while :; do sudo kill -STOP "$pid"; sleep 15; sudo kill -CONT "$pid"; sleep 0.3; done ) &
  load_pids+=($!)
  docker exec zimmer-worker sh -c 'while :; do cat /proc/uptime /proc/sys/kernel/pid_max; done' >/dev/null &
  load_pids+=($!)
  deadline=$((SECONDS + 4 * AFTER))
  while [ "$SECONDS" -lt "$deadline" ]; do check; sleep 5; done
  finish_load
  sleep 1
  sudo kill -CONT "$pid"
  show 40
  # The control: unless the checks did fail, this says nothing about what stopped a recovery.
  expect "slow: checks did find reads unanswered" yes \
    "$([ "$(journal "$since" | grep -c 'NOT ANSWERING')" -ge 4 ] && echo yes || echo no)"
  expect "slow: the worker was not restarted" "$before" "$(started)"
  expect "slow: sysbox-fs was not restarted" "$pid" "$(fs_pid)"
  expect "slow: no recovery was started" 0 "$(journal "$since" | grep -c 'aborted FUSE' || true)"

  echo "--- disarmed: a hang on a host that has not opted in"
  settle 0
  before=$(started) pid=$(fs_pid)
  hang
  blocked_agent
  deadline=$((SECONDS + 2 * AFTER))
  while [ "$SECONDS" -lt "$deadline" ]; do check; sleep 5; done
  show 12
  expect "disarmed: one page, and it says recovery is off" "disabled=1 " "$(outcomes)"
  expect "disarmed: the worker was not restarted" "$before" "$(started)"
  expect "disarmed: sysbox-fs was not restarted" "$pid" "$(fs_pid)"
  sudo kill -CONT "$pid"
  sleep 5
fi

echo "--- armed: a hang on a host that has opted in (${HANG})"
settle 1
before=$(started) pid=$(fs_pid) idle=$(blocked)
hang
began=$SECONDS
blocked_agent
sleep 1
echo "threads blocked on FUSE: $(blocked)"
until_outcome recovered 300 || true
took=$((SECONDS - began))
show 60
expect "armed: it was announced, then recovered" "pending=1 recovered=1 " "$(outcomes)"
expect "armed: the worker is the same container, restarted" "true yes" \
  "$(docker inspect -f '{{.State.Running}}' zimmer-worker) $([ "$(started)" != "$before" ] && echo yes || echo no)"
expect "armed: the worker's files kept their owners" "0 1000 " \
  "$(docker exec zimmer-worker stat -c %u /var/lib/docker /home/rails | tr '\n' ' ')"
expect "armed: sysbox-fs is a new process" yes "$([ "$(fs_pid)" != "$pid" ] && echo yes || echo no)"
echo "blocked before the hang: ${idle}; after the recovery:"
blocked_list
# The new worker reads and writes these files while it boots, so one look proves nothing.
for _ in $(seq 20); do left=$(blocked); [ "$left" != 0 ] || break; sleep 0.5; done
expect "armed: nothing stays blocked on FUSE" 0 "$left"
expect "armed: a starting process gets its answers" 0 \
  "$(timeout 20 docker exec zimmer-worker cat /proc/uptime /proc/sys/kernel/pid_max >/dev/null 2>&1; echo $?)"
wait_for_nested
if [ "$HANG" = "stopped" ]; then
  expect "armed: nested containers start again" ok \
    "$(timeout 120 docker exec zimmer-worker docker run --rm busybox echo ok)"
fi
since=$(date '+%Y-%m-%d %H:%M:%S')
check
expect "armed: the next check is healthy" 1 "$(journal "$since" | grep -c 'sysbox-fs OK')"
echo "from the hang to a working worker: ${took}s, of which ${AFTER}s is the wait before acting"

if [ "$HANG" = "stopped" ]; then
  echo "--- cut-short: the recovery is killed once the worker is down"
  settle 1
  hang
  deadline=$((SECONDS + 300))
  while [ "$SECONDS" -lt "$deadline" ]; do
    sudo systemctl start --no-block "$UNIT.service"
    sleep 1
    while [ "$(systemctl show -p ActiveState --value "$UNIT.service")" = "activating" ]; do
      if [ "$(docker inspect -f '{{.State.Running}}' zimmer-worker)" = "false" ]; then break 2; fi
      sleep 0.2
    done
    sleep 5
  done
  sudo systemctl kill -s KILL "$UNIT.service" || true
  sleep 2
  sudo systemctl reset-failed "$UNIT.service" || true
  expect "cut-short: the worker is down and the recovery is on record" "false yes" \
    "$(docker inspect -f '{{.State.Running}}' zimmer-worker) $(sudo test -s "$STATE/sysboxfs-recovery" && echo yes || echo no)"
  check
  show 20
  expect "cut-short: the next run brought the worker back" true "$(docker inspect -f '{{.State.Running}}' zimmer-worker)"
  expect "cut-short: and it gets its answers" 0 \
    "$(timeout 20 docker exec zimmer-worker cat /proc/uptime >/dev/null 2>&1; echo $?)"
  expect "cut-short: nothing is left on record" no "$(sudo test -e "$STATE/sysboxfs-recovery" && echo yes || echo no)"
fi

exit "$((failures > 0))"
