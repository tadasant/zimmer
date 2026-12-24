#!/usr/bin/env bash
# Zimmer worker watchdog -- catch the worker container that reports `running` while
# `docker exec` into it is permanently broken.
#
# THE FAILURE THIS EXISTS FOR (issue #502)
# ----------------------------------------
# Under `sysbox-runc`, a cgroup out-of-memory kill can empty the worker container of
# every process while Docker still reports `Status=running, Restarts=0`. The kill
# lands inside the cgroup, which is exactly what `memory: 2g` in
# config/deploy.<dest>.yml is for -- but the container never *exits*, so
# `unless-stopped` never fires and nothing that reads container state notices. The
# worker keeps its slot, passes every container-shaped health check, and runs no jobs
# and no agent sessions. On production that is a silent outage.
#
# So this probe does not read container state. It runs a real `docker exec`, which is
# the operation that actually breaks, and treats "container running + exec fails" as
# the signature. Everything else it collects -- OOMKilled, the cgroup's oom_kill
# counter, the live-process census -- is evidence for the human, not the trigger.
#
# THE SECOND FAILURE: EXEC WORKS, SYSBOX-FS DOES NOT
# --------------------------------------------------
# sysbox-fs is the host daemon that serves /proc/sys, /proc/uptime and parts of /sys to
# the container, over FUSE. When it stops answering, a process that reads one of those
# files blocks for as long as the daemon is silent, and `docker exec ... /bin/true` keeps
# succeeding because it reads none of them. On 2026-12-15 every new agent process hung that
# way for five hours behind a passing exec probe.
#
# Two pieces of evidence, because the daemon can stop answering some requests and not
# others:
#   * a probe process inside the container reads one file from each sysbox-fs mount;
#   * a walk of the container's cgroup looks for processes blocked inside the kernel's
#     FUSE client, whatever file they asked for.
# Neither reads a sysbox-fs file from this script, so nothing here can block on it.
#
# A read stuck in FUSE may ignore SIGKILL, so a probe that hangs cannot be cleaned up.
# The next run looks for the last one first, and while it is still there counts that as
# the failure and starts nothing: at most one stuck probe per container, however long the
# hang lasts. It exits by itself when the read returns. If the daemon answers nothing at
# all, `docker exec` blocks too, in the runc that enters the container. That is recognised
# the same way, reported as this failure rather than as the wedge, and not repeated.
#
# By default this is reported and nothing else. Clearing it restarts the host's sysbox and the
# worker, which ends every live session, so a host has to opt in with
# ZIMMER_WATCHDOG_FS_RECOVER=1. See "RECOVERING A HUNG SYSBOX-FS" below for what it then
# takes to act, and where it stops.
#
# WHY IT RUNS ON THE HOST
# -----------------------
# The wedged container cannot report on itself, and the app cannot report on it
# either: GoodJob cron runs *in the worker*, so a job that watches the worker is a job
# that dies with it. The web container survives, which is why the alert is delivered
# through it (see `alert` below) -- but the detection has to sit outside Docker
# entirely, on the host, in systemd.
#
# WHAT IT DOES ON A CONFIRMED WEDGE
# ---------------------------------
#   1. Writes an incident record to the state dir (forensics, survives everything).
#   2. Logs it to journald at error level.
#   3. Pages through the healthy web container's Rails process, using Zimmer's own
#      obs pipeline -- an ERROR log record plus a GlitchTip event, which is what
#      reaches #alerts. No new secret and no new endpoint.
#   4. Optionally clears the wedge, but ONLY when the container is provably empty.
#
# THE GUARD ON RECOVERY
# ---------------------
# Recovery kills the container's containerd shim, which is destructive if anything is
# still running inside. So it is gated on a census of the container's cgroup: if any
# process other than the `init: true` shim is alive in there, the watchdog alerts and
# does nothing else. Zero live workload means there is nothing left to lose, and
# turning an invisible failure into a visible `exited` container is a strict
# improvement even when the restart afterwards does not take.
#
# Recovery deliberately stops before the last rung of #502's manual ladder (`docker
# rm` plus a redeploy). Removing the container is the one step that cannot be undone
# from here -- nothing on the host can recreate it, so a misfire would replace a
# wedged worker with no worker at all. That rung stays manual, and the alert says so.
#
# INSTALLATION
# ------------
# `scripts/install-worker-watchdog.sh <host>` copies this to
# /usr/local/sbin/zimmer-worker-watchdog and drives it from a systemd timer. Settings
# are overridable in /etc/default/zimmer-worker-watchdog.
#
# Exit status is 0 for "I ran", including when a wedge was found -- systemd should not
# see a unit failure for a condition the script handled and reported. A non-zero exit
# means the watchdog itself could not run.

set -uo pipefail

# Sourced by systemd through EnvironmentFile as well; read here too so the script is
# runnable by hand with the same settings.
if [ -r /etc/default/zimmer-worker-watchdog ]; then
  # shellcheck disable=SC1091
  . /etc/default/zimmer-worker-watchdog
fi

# WHICH container this watches. Kamal labels every container it starts with
# `service` and `role`, and those select the worker exactly -- unlike a name filter,
# which Docker treats as a SUBSTRING. That distinction is the whole point: a substring
# can match somebody else's container and page about it, and it can match two at once
# (a Kamal swap runs old and new together) and then silently pick one.
SERVICE="${ZIMMER_WATCHDOG_SERVICE:-zimmer}"
ROLE="${ZIMMER_WATCHDOG_ROLE:-worker}"

# Fallback only, for a container Kamal did not label -- and the override the tests use.
# When set explicitly it wins, because naming a container by hand is an instruction.
FILTER="${ZIMMER_WATCHDOG_CONTAINER_FILTER:-}"

# The healthy container the Slack alert is delivered through. Same image, same
# credentials, unaffected by the worker's cgroup.
WEB_FILTER="${ZIMMER_WATCHDOG_WEB_FILTER:-zimmer-web}"

# Bound on the liveness probe. A healthy exec answers in well under a second; the
# wedged one fails fast with an OCI runtime error. The timeout is for the third case,
# a probe that hangs, which must not hold the timer's slot open.
PROBE_TIMEOUT="${ZIMMER_WATCHDOG_PROBE_TIMEOUT:-20}"

# Consecutive failed probes before the watchdog acts. At the timer's 60s cadence this
# is ~2 minutes of unbroken failure, which is longer than any container swap Kamal
# performs and longer than a transient exec failure under load. The count is keyed to
# the container id, so a redeploy resets it rather than inheriting a partial streak.
FAILURES_TO_ACT="${ZIMMER_WATCHDOG_FAILURES_TO_ACT:-3}"

# Consecutive checks that must find sysbox-fs silent before it is reported. At the 60s
# cadence the page goes out two to three minutes after the hang starts, or about a minute
# later when only waiting processes show it, since those need a first sighting.
FS_FAILURES_TO_ACT="${ZIMMER_WATCHDOG_FS_FAILURES_TO_ACT:-3}"

# How many processes must be waiting on FUSE, the same ones on every check, to count as a
# failure when the probe itself got its answers. One could be a session's own broken FUSE
# mount. The probe hanging needs no second opinion.
FS_STUCK_TO_ACT="${ZIMMER_WATCHDOG_FS_STUCK_TO_ACT:-2}"

# 1 = attempt the bounded recovery above; 0 = detect and alert only. Detection is the
# floor and works with this off.
RECOVER="${ZIMMER_WATCHDOG_RECOVER:-1}"

# 1 = recover a hung sysbox-fs, which ends every live session on the worker; anything else =
# report it only. Off unless a host opts in, and separate from the switch above, which is on
# by default and only ever touches an empty container.
FS_RECOVER="${ZIMMER_WATCHDOG_FS_RECOVER:-0}"

# Seconds ONE read must have gone unanswered before that recovery starts.
FS_RECOVER_AFTER="${ZIMMER_WATCHDOG_FS_RECOVER_AFTER:-300}"

# Seconds after an attempt before another may start, so that a hang which keeps coming back
# cannot end everyone's sessions over and over.
FS_RECOVER_COOLDOWN="${ZIMMER_WATCHDOG_FS_RECOVER_COOLDOWN:-21600}"

# The last look before acting: this many readings, this many seconds apart.
FS_SAMPLES="${ZIMMER_WATCHDOG_FS_SAMPLES:-15}"
FS_SAMPLE_INTERVAL="${ZIMMER_WATCHDOG_FS_SAMPLE_INTERVAL:-2}"

# How long processes get to unblock once the connection is aborted.
FS_FREED_WAIT="${ZIMMER_WATCHDOG_FS_FREED_WAIT:-60}"

# Pause between tries of a recovery step that can fail for a moment.
FS_RETRY_PAUSE="${ZIMMER_WATCHDOG_FS_RETRY_PAUSE:-10}"

# How long to wait for the container to actually leave `running` after the shim is
# killed, before giving up on recovery.
EXIT_WAIT="${ZIMMER_WATCHDOG_EXIT_WAIT:-30}"

# A wedge that nobody has cleared is still a wedge on the next tick, and the next.
# Without this the watchdog would write an incident file and boot a Rails process
# inside the web container every 60 seconds, on a host that is by definition already
# short of memory. Report once per container per interval instead; the streak keeps
# running underneath, so the condition is never forgotten, only throttled.
REALERT_INTERVAL="${ZIMMER_WATCHDOG_REALERT_INTERVAL:-3600}"

# How soon to try again when the incident was real but the PAGE did not get out (no web
# container, Slack down). Much shorter than the re-alert interval: the throttle exists
# to stop repeating a delivered message, not to sit on an undelivered one.
ALERT_RETRY_INTERVAL="${ZIMMER_WATCHDOG_ALERT_RETRY_INTERVAL:-300}"

# Bound on every `docker inspect`/`ps`/`start`. A hung dockerd would otherwise park
# the unit until systemd's TimeoutStartSec, which is a long time to be blind.
DOCKER_TIMEOUT="${ZIMMER_WATCHDOG_DOCKER_TIMEOUT:-30}"

STATE_DIR="${ZIMMER_WATCHDOG_STATE_DIR:-/var/lib/zimmer-worker-watchdog}"
STATE_FILE="${STATE_DIR}/state"
FS_STATE_FILE="${STATE_DIR}/sysboxfs-state"
FS_STUCK_FILE="${STATE_DIR}/sysboxfs-stuck"
# The reads that have been unanswered throughout, and since when.
FS_FROZEN_FILE="${STATE_DIR}/sysboxfs-frozen"
# Present once a refusal to recover has been paged for this hang.
FS_REFUSED_FILE="${STATE_DIR}/sysboxfs-refused"
# When a recovery was last started.
FS_ATTEMPT_FILE="${STATE_DIR}/sysboxfs-last-recovery"
# A recovery that has begun and not finished. Kept across a reboot on purpose: the worker may
# be stopped, and `unless-stopped` does not start a container that was stopped by hand.
FS_MARKER_FILE="${STATE_DIR}/sysboxfs-recovery"
# Whether the worker was running, as the last page about this hang had it.
FS_PAGED_FILE="${STATE_DIR}/sysboxfs-paged"
# The report of a finished recovery, until it has been delivered.
FS_UNSENT_FILE="${STATE_DIR}/sysboxfs-unsent"
INCIDENT_DIR="${STATE_DIR}/incidents"

# The probe's process name, which is how the next run finds one that is still stuck.
# The kernel keeps 15 characters.
FS_PROBE_NAME="zimmer-fsprobe"

# Where processes are read from. Tests point these at a directory.
PROC_ROOT="${ZIMMER_WATCHDOG_PROC_ROOT:-/proc}"
CGROUP_ROOT="${ZIMMER_WATCHDOG_CGROUP_ROOT:-/sys/fs/cgroup}"
FUSE_ROOT="${ZIMMER_WATCHDOG_FUSE_ROOT:-/sys/fs/fuse/connections}"
# Where sysbox-runc asks sysbox-fs to add or forget a container.
FS_SOCKET="${ZIMMER_WATCHDOG_FS_SOCKET:-/run/sysbox/sysfs.sock}"

TAG="zimmer-worker-watchdog"

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
err() { log "ERROR: $*" >&2; }

mkdir -p "$STATE_DIR" "$INCIDENT_DIR" 2>/dev/null || {
  err "cannot create state dir ${STATE_DIR}"
  exit 1
}

# The throttle bounds these to ~24 a day per container, but nothing bounds them over
# a year on a host with no disk headroom.
find "$INCIDENT_DIR" -name '*.json' -mtime +30 -delete 2>/dev/null || true

command -v docker >/dev/null 2>&1 || { err "docker not on PATH"; exit 1; }
# Without `timeout` every probe would exit 127, which is indistinguishable from a
# wedge -- the watchdog would page hourly about a perfectly healthy worker.
command -v timeout >/dev/null 2>&1 || { err "timeout not on PATH"; exit 1; }

# The settings above come from a file that exists to be hand-edited, and two of them
# land in JSON *number* positions where a non-numeric value produces malformed JSON --
# which costs the page every structured field it carries. The rest bound `[`
# comparisons, where a non-numeric value is a hard error. So normalise once, at the
# door, and say so rather than limping on.
numeric_or_default() {
  case "${2-}" in
    '' | *[!0-9]*)
      err "${1}='${2-}' is not a non-negative integer; using ${3}"
      printf '%s' "$3"
      ;;
    *) printf '%s' "$2" ;;
  esac
}

PROBE_TIMEOUT=$(numeric_or_default ZIMMER_WATCHDOG_PROBE_TIMEOUT "$PROBE_TIMEOUT" 20)
FAILURES_TO_ACT=$(numeric_or_default ZIMMER_WATCHDOG_FAILURES_TO_ACT "$FAILURES_TO_ACT" 3)
FS_FAILURES_TO_ACT=$(numeric_or_default ZIMMER_WATCHDOG_FS_FAILURES_TO_ACT "$FS_FAILURES_TO_ACT" 3)
FS_STUCK_TO_ACT=$(numeric_or_default ZIMMER_WATCHDOG_FS_STUCK_TO_ACT "$FS_STUCK_TO_ACT" 2)
FS_RECOVER_AFTER=$(numeric_or_default ZIMMER_WATCHDOG_FS_RECOVER_AFTER "$FS_RECOVER_AFTER" 300)
FS_RECOVER_COOLDOWN=$(numeric_or_default ZIMMER_WATCHDOG_FS_RECOVER_COOLDOWN "$FS_RECOVER_COOLDOWN" 21600)
FS_SAMPLES=$(numeric_or_default ZIMMER_WATCHDOG_FS_SAMPLES "$FS_SAMPLES" 15)
FS_SAMPLE_INTERVAL=$(numeric_or_default ZIMMER_WATCHDOG_FS_SAMPLE_INTERVAL "$FS_SAMPLE_INTERVAL" 2)
FS_FREED_WAIT=$(numeric_or_default ZIMMER_WATCHDOG_FS_FREED_WAIT "$FS_FREED_WAIT" 60)
FS_RETRY_PAUSE=$(numeric_or_default ZIMMER_WATCHDOG_FS_RETRY_PAUSE "$FS_RETRY_PAUSE" 10)
EXIT_WAIT=$(numeric_or_default ZIMMER_WATCHDOG_EXIT_WAIT "$EXIT_WAIT" 30)
REALERT_INTERVAL=$(numeric_or_default ZIMMER_WATCHDOG_REALERT_INTERVAL "$REALERT_INTERVAL" 3600)
DOCKER_TIMEOUT=$(numeric_or_default ZIMMER_WATCHDOG_DOCKER_TIMEOUT "$DOCKER_TIMEOUT" 30)
ALERT_RETRY_INTERVAL=$(numeric_or_default ZIMMER_WATCHDOG_ALERT_RETRY_INTERVAL "$ALERT_RETRY_INTERVAL" 300)
# A retry window longer than the window it shortens would stamp the throttle into the
# future and delay the retry instead of hastening it.
[ "$ALERT_RETRY_INTERVAL" -le "$REALERT_INTERVAL" ] || ALERT_RETRY_INTERVAL="$REALERT_INTERVAL"

# Every Docker call except the probe, which carries its own (longer) bound.
dk() { timeout "$DOCKER_TIMEOUT" docker "$@"; }

# ---------------------------------------------------------------------------
# JSON helpers. Deliberately dependency-free: jq is not guaranteed on a droplet,
# and an alert that fails because a formatting tool is missing is worse than a
# crude escape. The Ruby side tolerates a malformed payload rather than dropping
# the alert, so the worst case here is an uglier Slack message.
# ---------------------------------------------------------------------------
json_escape() {
  local s
  # Strip control characters other than the ones escaped below, which have no
  # legal unescaped JSON representation.
  s=$(printf '%s' "${1-}" | tr -d '\000-\010\013\014\016-\037')
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

# ---------------------------------------------------------------------------
# Streak state. One line: "<container-id> <consecutive-failures> <last-report-epoch>".
# Keyed by id so a fresh container after a deploy never inherits the old one's
# failures or its report throttle.
# ---------------------------------------------------------------------------
SAVED_ID=""
STREAK=0
LAST_REPORT=0

# Load whatever is on disk, whichever container it refers to. The numbers are
# validated rather than trusted: `write_state` can be interrupted mid-write on a host
# that is by definition short of memory, and under `set -u` a non-numeric STREAK makes
# the very next arithmetic a FATAL error -- which would leave the watchdog dead in
# exactly the way it exists to detect.
load_state() {
  local saved_id saved_n saved_t
  SAVED_ID=""
  STREAK=0
  LAST_REPORT=0
  [ -r "$STATE_FILE" ] || return
  read -r saved_id saved_n saved_t <"$STATE_FILE" 2>/dev/null || true
  SAVED_ID="${saved_id:-}"
  case "${saved_n:-}" in '' | *[!0-9]*) STREAK=0 ;; *) STREAK="$saved_n" ;; esac
  case "${saved_t:-}" in '' | *[!0-9]*) LAST_REPORT=0 ;; *) LAST_REPORT="$saved_t" ;; esac
}

# The same, narrowed to one container: a fresh container after a deploy must never
# inherit the previous one's streak or its report throttle.
read_state() {
  load_state
  [ "$SAVED_ID" = "$1" ] && return
  STREAK=0
  LAST_REPORT=0
}

# Write through a temp file: a torn line is the input that kills the next run.
write_state() {
  printf '%s %s %s\n' "$1" "$2" "$3" >"${STATE_FILE}.new" && mv "${STATE_FILE}.new" "$STATE_FILE"
}
clear_state() { rm -f "$STATE_FILE" "${STATE_FILE}.new"; }

# Everything known about the current sysbox-fs hang.
forget_sysboxfs() { rm -f "$FS_STATE_FILE" "$FS_FROZEN_FILE" "$FS_REFUSED_FILE" "$FS_PAGED_FILE"; }

# ---------------------------------------------------------------------------
# Find the worker. Labels first, name substring only as a fallback.
#
# `docker ps` lists newest first, so when a deploy swap has two workers up at once the
# newest is the one Kamal just cut traffic to -- the one whose health matters. That is
# a choice rather than an accident, so it is logged when it happens: an OLD container
# left wedged behind a swap is a case this does not watch, and a human reading the
# journal should be able to see that it applied.
# ---------------------------------------------------------------------------
worker_ids() {
  local matches
  if [ -n "$FILTER" ]; then
    dk ps "$@" --filter "name=${FILTER}" --format '{{.ID}}' 2>/dev/null
    return
  fi
  matches=$(dk ps "$@" --filter "label=service=${SERVICE}" --filter "label=role=${ROLE}" \
    --format '{{.ID}}' 2>/dev/null)
  # A host whose containers predate the labels still needs watching.
  if [ -z "$matches" ]; then
    matches=$(dk ps "$@" --filter "name=${SERVICE}-${ROLE}" --format '{{.ID}}' 2>/dev/null)
    [ -n "$matches" ] && log "no labelled ${SERVICE}/${ROLE} container; fell back to the name filter '${SERVICE}-${ROLE}'" >&2
  fi
  printf '%s' "$matches"
}

# Its stdout is the answer, so what it has to say goes to stderr.
find_worker() {
  local matches count
  matches=$(worker_ids)
  count=$(printf '%s\n' "$matches" | grep -c . || true)
  if [ "${count:-0}" -gt 1 ]; then
    log "WARNING: ${count} containers match; probing the newest only. The others are not watched: $(printf '%s' "$matches" | tr '\n' ' ')" >&2
  fi
  printf '%s' "$matches" | head -1
}

# ---------------------------------------------------------------------------
# The probe. `/bin/true` is the cheapest possible exec: it exercises the setns path
# that breaks and nothing else.
# ---------------------------------------------------------------------------
probe() {
  timeout "$PROBE_TIMEOUT" docker exec "$1" /bin/true 2>&1
}

# ---------------------------------------------------------------------------
# Locate the container's cgroup ROOT -- the scope named after the container, not the
# cgroup its PID happens to sit in.
#
# The distinction matters under sysbox and is easy to get backwards. A sysbox
# container's own processes do NOT live in the scope directly; they live in a child,
# `.../docker-<id>.scope/init.scope`, which is exactly what #502's kernel line showed
# (`task_memcg=.../scope/init.scope`). Reading /proc/<pid>/cgroup therefore lands one
# level down, and a census from there could miss whole sibling subtrees. So resolve
# the scope by container id first, and fall back to the PID's cgroup with a trailing
# `/init.scope` trimmed off only when the scope cannot be named directly.
# ---------------------------------------------------------------------------
find_cgroup() {
  local pid="$1" full="$2" rel c
  for c in "${CGROUP_ROOT}/system.slice/docker-${full}.scope" "${CGROUP_ROOT}/docker/${full}"; do
    if [ -d "$c" ]; then
      printf '%s' "$c"
      return
    fi
  done
  if [ -n "$pid" ] && [ "$pid" != "0" ] && [ -r "${PROC_ROOT}/${pid}/cgroup" ]; then
    rel=$(awk -F: '$1 == "0" { print $3 }' "${PROC_ROOT}/${pid}/cgroup" 2>/dev/null)
    rel="${rel%/init.scope}"
    # On a hybrid-cgroup host the v2 line is often bare `/`, which would resolve to
    # /sys/fs/cgroup itself -- the HOST root. A census from there counts every process
    # on the box and reports it as the container's, so refuse the degenerate answer and
    # report "unknown" instead, which is the safe reading.
    case "$rel" in "" | "/") rel="" ;; esac
    if [ -n "$rel" ] && [ -d "${CGROUP_ROOT}${rel}" ]; then
      printf '%s' "${CGROUP_ROOT}${rel}"
      return
    fi
  fi
  printf ''
}

# Census of what is still alive in the cgroup, as "<total> <non-init>". The second
# number is what gates recovery: `docker-init`/`tini` is the `init: true` shim, which
# owns no work, so a container holding only that is empty in every sense that matters.
#
# The walk is RECURSIVE, and that is load-bearing rather than tidy. `cgroup.procs`
# lists only the processes directly in one cgroup, and under nested Docker the
# interesting ones are not there: sysbox roots the container's cgroup namespace at
# this scope, so the inner dockerd and every container it runs sit in CHILD cgroups.
# A non-recursive read would report an empty container while a dev stack was still up
# inside it, and recovery would then kill work it promised not to touch.
# Emits "<total> <non-init> <known>". `known` is 0 when the subtree could not be
# enumerated at all -- a scope that vanished mid-run, an unreadable subtree, a missing
# `find`. That is NOT the same as an empty container, and only the gate can tell the
# difference, so the count alone must never be the thing it reads. It travels in the
# payload as `cgroup.census_known` for the same reason: the alert must not read a
# census that was never taken as proof the worker is idle.
cgroup_census() {
  local dir="$1" total=0 workload=0 known=0 p comm procs files
  if [ -n "$dir" ] && [ -d "$dir" ]; then
    files=$(find "$dir" -name cgroup.procs 2>/dev/null)
    if [ -n "$files" ]; then
      known=1
      procs=$(printf '%s\n' "$files" | xargs -r cat 2>/dev/null | sort -u)
      while read -r p; do
        [ -n "$p" ] || continue
        total=$((total + 1))
        comm=$(cat "/proc/${p}/comm" 2>/dev/null)
        case "$comm" in
          docker-init | tini | "") ;;
          *) workload=$((workload + 1)) ;;
        esac
      done <<<"$procs"
    fi
  fi
  printf '%s %s %s' "$total" "$workload" "$known"
}

# memory.events is "<key> <value>" per line. Prints NOTHING when the file could not be
# read or the key is not in it, and the payload carries that through as JSON `null`: a
# counter nobody read is not a counter that read zero, and the alert draws its "is this
# an OOM?" conclusion from this number.
cgroup_field() {
  local dir="$1" key="$2" v=""
  [ -n "$dir" ] && [ -r "${dir}/memory.events" ] &&
    v=$(awk -v k="$key" '$1 == k { print $2 }' "${dir}/memory.events" 2>/dev/null)
  printf '%s' "$v"
}

# What a recovery, of either kind, did and how it ended.
RECOVERY_STEPS=""
RECOVERY_OUTCOME="skipped"

# ---------------------------------------------------------------------------
# sysbox-fs: is it answering? See "THE SECOND FAILURE" at the top.
# ---------------------------------------------------------------------------

# Every pid in the container's cgroup subtree, one per line.
container_pids() {
  find "$1" -name cgroup.procs -exec cat {} + 2>/dev/null | sort -un
}

# Is a probe from an earlier run still in there? Reads `comm` only, which the kernel
# answers without touching the process's memory or anything it is blocked on.
fs_probe_outstanding() {
  local p comm
  while read -r p; do
    [ -n "$p" ] || continue
    comm=""
    read -r comm 2>/dev/null <"${PROC_ROOT}/${p}/comm" || true
    [ "$comm" = "$FS_PROBE_NAME" ] && return 0
  done <<<"$1"
  return 1
}

# Processes with a thread blocked in the kernel's FUSE client, as "<pid>:<start time>"
# lines, the probe excluded. The start time keeps a recycled pid from reading as the same
# process. `wchan` names the kernel function a thread sleeps in, and two kinds count:
#   request_wait_answer   sent a request, waiting for the daemon's reply
#   fuse_flush and kin    waiting for an inode lock that the first kind is holding, which
#                         is what the 2026-12-15 hang looked like from the kernel
# `fuse_dev_*` is a FUSE daemon's own side, where an idle one waits for work, so it does
# not count. Checked per THREAD because a runtime reads files on a worker thread while its
# main one sits in epoll.
fuse_waiters() {
  local p comm stat waits
  while read -r p; do
    [ -n "$p" ] || continue
    # The exit status is ignored on purpose: a thread that ends during the scan makes grep
    # report an error about its file, and says nothing about the others.
    waits=$(grep -hoE '^(request_wait_answer|_*fuse_[a-z_]+)' "${PROC_ROOT}/${p}"/task/*/wchan 2>/dev/null)
    [ -n "$(grep -vE '^(_*fuse_dev_.*)?$' <<<"$waits")" ] || continue
    comm=""
    read -r comm 2>/dev/null <"${PROC_ROOT}/${p}/comm" || true
    [ "$comm" = "$FS_PROBE_NAME" ] && continue
    stat=""
    read -r stat 2>/dev/null <"${PROC_ROOT}/${p}/stat" || true
    # Fields after the last ")" start at field 3, so start time (22) is the 20th.
    printf '%s:%s\n' "$p" "$(printf '%s' "${stat##*) }" | cut -d' ' -f20)"
  done <<<"$1"
}

# Read files from each place sysbox-fs is mounted. The daemon can hang on one file and
# answer for the rest, so the list names the ones a starting process reads, and
# ip_unprivileged_port_start, which every nested container start touches and which is the
# file named in a related upstream report (https://github.com/nestybox/sysbox/issues/998).
#
# Shell builtins only after the rename, so the process that blocks is the one carrying the
# name. A file this image or kernel does not have is skipped: what is being asked is
# whether an answer comes back.
fs_probe() {
  # shellcheck disable=SC2016  # expanded by the shell inside the container
  timeout -k 5 "$PROBE_TIMEOUT" docker exec "$1" /bin/sh -c '
    printf %s "$0" >/proc/self/comm
    for f in /proc/uptime /proc/swaps /proc/sys/kernel/random/boot_id \
      /proc/sys/kernel/pid_max /proc/sys/vm/overcommit_memory \
      /proc/sys/net/ipv4/ip_unprivileged_port_start \
      /sys/kernel/mm/transparent_hugepage/enabled /sys/devices/virtual/*; do
      [ -f "$f" ] && read -r _ <"$f"
    done 2>/dev/null
    exit 0' "$FS_PROBE_NAME" 2>&1
}

worker_pids() {
  local cg
  cg=$(find_cgroup "$(dk inspect -f '{{.State.Pid}}' "$1" 2>/dev/null)" "$2")
  [ -n "$cg" ] && container_pids "$cg"
}

# What the last check of this container found waiting; empty when there was none.
previous_waiters() {
  grep -sxF "container $1" "$FS_STUCK_FILE" >/dev/null && cat "$FS_STUCK_FILE"
}

# Is a `runc` process among the "<pid>:<start>" lines given? `docker exec` enters the
# container through one, and it reads sysbox-fs files before it runs anything. If the
# daemon answers nothing at all, that is where an exec stops, under runc's name.
runc_among() {
  local entry comm
  while read -r entry; do
    [ -n "$entry" ] || continue
    comm=""
    read -r comm 2>/dev/null <"${PROC_ROOT}/${entry%%:*}/comm" || true
    case "$comm" in runc*) return 0 ;; esac
  done <<<"$1"
  return 1
}

# Would another `docker exec` only add a process that cannot be killed? Yes while an
# earlier probe, or a runc that was already waiting on the last check, is still blocked.
exec_would_pile_up() {
  local pids seen waiting
  pids=$(worker_pids "$1" "$2")
  [ -n "$pids" ] || return 1
  fs_probe_outstanding "$pids" && return 0
  seen=$(previous_waiters "$2")
  [ -n "$seen" ] || return 1
  waiting=$(fuse_waiters "$pids" | grep -xF "$seen")
  runc_among "$waiting"
}

# The fourth argument says what is already known about `docker exec`:
#   ok       it works, so the probe can be started
#   blocked  it is blocked on sysbox-fs itself, or would be, so nothing is started
check_sysboxfs() {
  local cid="$1" full="$2" name="$3" exec_state="$4"
  local pids evidence="" detail="" now waiting stuck persistent=0 seen out rc hung_probe=false force=false

  pids=$(worker_pids "$cid" "$full")
  if [ -z "$pids" ]; then
    # Without the cgroup a stuck probe could not be found again, and starting another
    # every minute is the pile-up this must not cause.
    log "${name}: sysbox-fs not checked -- could not list the container's processes"
    return
  fi

  if fs_probe_outstanding "$pids"; then
    hung_probe=true
    detail="a probe from an earlier check is still blocked reading"
  elif [ "$exec_state" = "blocked" ]; then
    evidence="exec"
    detail="runc, which docker exec enters the container through, is blocked on a FUSE read"
  else
    out=$(fs_probe "$cid")
    rc=$?
    case "$rc" in
      0) ;;
      124 | 137)
        hung_probe=true
        detail="no answer within ${PROBE_TIMEOUT}s"
        ;;
      *) log "${name}: sysbox-fs probe could not run (rc=${rc}): ${out}" ;;
    esac
    # Listed again, so a runc the probe left stuck before it could take its name is
    # remembered and the next check starts nothing on top of it.
    pids=$(worker_pids "$cid" "$full")
  fi

  # Processes waiting now that were also waiting on the last check of this container.
  waiting=$(fuse_waiters "$pids")
  stuck="$waiting"
  seen=$(previous_waiters "$full")
  if [ -n "$stuck" ] && [ -n "$seen" ]; then
    stuck=$(printf '%s\n' "$stuck" | grep -xF "$seen" || true)
    persistent=$(printf '%s' "$stuck" | grep -c . || true)
  fi
  { printf 'container %s\n%s\n' "$full" "$waiting"; } >"${FS_STUCK_FILE}.new" &&
    mv "${FS_STUCK_FILE}.new" "$FS_STUCK_FILE"

  if [ "$hung_probe" = "true" ]; then
    evidence="probe"
  elif [ -z "$evidence" ] && [ "$persistent" -ge "$FS_STUCK_TO_ACT" ]; then
    evidence="waiting_processes"
    detail="the probe was answered, but the same processes are still waiting on FUSE reads"
  fi

  STATE_FILE="$FS_STATE_FILE"
  if [ -z "$evidence" ]; then
    forget_sysboxfs
    log "${name}: sysbox-fs OK"
    return
  fi

  read_state "$full"
  now=$(date -u +%s)
  STREAK=$((STREAK + 1))
  write_state "$full" "$STREAK" "$LAST_REPORT"
  log "${name}: sysbox-fs NOT ANSWERING (${STREAK}/${FS_FAILURES_TO_ACT}): ${detail}; ${persistent} other process(es) waiting on FUSE since the last check"
  # Waiting processes alone leave new reads answered, so agents can still start, and that is
  # not worth ending every live session for.
  if [ "$evidence" = "waiting_processes" ]; then
    rm -f "$FS_FROZEN_FILE"
  else
    track_frozen "$full" "$pids"
  fi
  [ "$STREAK" -ge "$FS_FAILURES_TO_ACT" ] || return

  if [ "$FS_RECOVER" != "1" ]; then
    RECOVERY_OUTCOME="disabled"
  elif [ "$evidence" = "waiting_processes" ] || [ "$FROZEN_FOR" -lt "$FS_RECOVER_AFTER" ]; then
    RECOVERY_OUTCOME="pending"
  else
    recover_sysboxfs "$cid" "$full" "$name"
    case "$RECOVERY_OUTCOME" in
      refused) [ -e "$FS_REFUSED_FILE" ] || force=true ;;
      *) force=true ;;
    esac
  fi

  if [ "$RECOVERY_OUTCOME" = "recovered" ]; then
    forget_sysboxfs
    report_sysboxfs "$cid" "$name" "$evidence" "$detail" "$persistent"
    return
  fi
  if [ "$force" = "false" ] && [ "$LAST_REPORT" -gt 0 ] && [ $((now - LAST_REPORT)) -lt "$REALERT_INTERVAL" ]; then
    log "${name}: already reported $((now - LAST_REPORT))s ago -- suppressed"
    return
  fi
  now=$(date -u +%s)
  write_state "$full" "$STREAK" "$now"
  [ "$RECOVERY_OUTCOME" != "refused" ] || : >"$FS_REFUSED_FILE"
  report_sysboxfs "$cid" "$name" "$evidence" "$detail" "$persistent" ||
    write_state "$full" "$STREAK" "$((now - REALERT_INTERVAL + ALERT_RETRY_INTERVAL))"
}

# Record, log and page the state of a sysbox-fs hang. Fails when the page did not get out.
report_sysboxfs() {
  local cid="$1" name="$2" evidence="$3" detail="$4" persistent="$5" attempted=false running payload retrying=false
  [ ! -e "$FS_MARKER_FILE" ] || retrying=true
  case "$RECOVERY_OUTCOME" in recovered | stopped | superseded) attempted=true ;; esac
  running=$(dk inspect -f '{{.State.Running}}' "$cid" 2>/dev/null)
  case "$running" in true | false) ;; *) running=null ;; esac
  payload=$(
    cat <<JSON
{
  "schema": 1,
  "kind": "sysboxfs_hung",
  "host": "$(json_escape "$(hostname)")",
  "detected_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "container": {
    "id": "$(json_escape "$cid")",
    "name": "$(json_escape "$name")",
    "running": ${running}
  },
  "sysboxfs": {
    "evidence": "${evidence}",
    "detail": "$(json_escape "$detail")",
    "consecutive_failures": ${STREAK},
    "waiting_processes": ${persistent}
  },
  "recovery": {
    "attempted": ${attempted},
    "outcome": "${RECOVERY_OUTCOME}",
    "after_seconds": ${FS_RECOVER_AFTER},
    "retrying": ${retrying},
    "steps": "$(json_escape "$RECOVERY_STEPS")"
  }
}
JSON
  )
  if [ "$RECOVERY_OUTCOME" = "recovered" ]; then
    log "${name}: sysbox-fs was hung and has been recovered"
  else
    err "${name} (${cid}): sysbox-fs is not answering; new agent processes will hang (recovery: ${RECOVERY_OUTCOME})"
  fi
  printf '%s\n' "$payload" >"${INCIDENT_DIR}/$(date -u +%Y-%m-%dT%H-%M-%SZ)-${cid}-sysboxfs.json"
  command -v logger >/dev/null 2>&1 &&
    logger -t "$TAG" -p daemon.err "worker ${name}: sysbox-fs hang (${detail}); ${persistent} other processes waiting; recovery=${RECOVERY_OUTCOME}"
  if [ "$RECOVERY_OUTCOME" != "recovered" ]; then
    printf '%s' "$running" >"$FS_PAGED_FILE"
    alert "$payload"
    return
  fi
  # A finished recovery leaves no hang to report again. So its page is on disk before the marker
  # goes, and stays there until it gets out, whatever happens to this process in between.
  printf '%s\n' "$payload" >"$FS_UNSENT_FILE"
  rm -f "$FS_MARKER_FILE"
  alert "$payload" && rm -f "$FS_UNSENT_FILE"
}

send_unsent_report() {
  local at
  [ -s "$FS_UNSENT_FILE" ] || return 0
  at=$(stat -c %Y "$FS_UNSENT_FILE" 2>/dev/null) || return 0
  [ $(($(date -u +%s) - at)) -ge "$ALERT_RETRY_INTERVAL" ] || return 0
  if alert "$(cat "$FS_UNSENT_FILE")"; then rm -f "$FS_UNSENT_FILE"; else touch "$FS_UNSENT_FILE"; fi
}

# ---------------------------------------------------------------------------
# RECOVERING A HUNG SYSBOX-FS
#
# Only with ZIMMER_WATCHDOG_FS_RECOVER=1. It ends every live session on the worker, so the
# question it has to answer first is whether sysbox-fs is stuck or merely busy:
#
#   * new reads are not answered. The probe, or the runc of a `docker exec`, is blocked;
#   * ONE read has been blocked for FS_RECOVER_AFTER seconds. A thread that sleeps through
#     the whole time keeps the same context-switch counts, and one that is making slow
#     progress through many reads does not, though both look blocked whenever you look;
#   * the worker's own sysbox-fs connection has unanswered requests on every one of
#     FS_SAMPLES readings, and no other FUSE connection on the host does;
#   * last of all, a NEW read of what a starting agent reads gets no answer either. The daemon
#     can be stuck on one file, or on one nested container's start, and answer everyone else.
#
# Then, in this order, which is what makes it safe:
#
#   1. abort the connection. Every read blocked on it fails and its process is released;
#   2. stop the worker, whose /proc files are dead from here on. sysbox-mgr gives its files
#      their owners back as it stops, so this has to come before sysbox restarts: skipped, the
#      next start shifts them twice and the worker comes up with owners it cannot map;
#   3. restart sysbox;
#   4. start the worker, and check that it gets answers.
#
# Restarting sysbox-fs while something is still blocked in it orphans that process until the
# host reboots, so step 3 waits until nothing is SEEN to be blocked, and never runs otherwise.
#
# Each step either completes or stops there and says so. The marker file is written before
# step 1 and removed at the end, and while it exists every run of the watchdog starts by
# carrying on, whether the last one failed, was killed, or ended in a reboot.
# ---------------------------------------------------------------------------

# Threads blocked in the kernel's FUSE client, as "<pid>:<tid>:<start time>:<voluntary
# switches>:<involuntary switches>". `host` looks at every process there is; otherwise the
# argument is a list of pids. The same wait functions count as in `fuse_waiters`.
blocked_threads() {
  local p f task stat
  local -a files=()
  if [ "$1" = "host" ]; then
    files=("$PROC_ROOT"/[0-9]*/task/*/wchan)
  else
    while read -r p; do
      [ -z "$p" ] || files+=("$PROC_ROOT/$p"/task/*/wchan)
    done <<<"$1"
  fi
  [ "${#files[@]}" -gt 0 ] || return 0
  printf '%s\0' "${files[@]}" |
    xargs -0 grep -sHoE '^(request_wait_answer|_*fuse_[a-z_]+)' |
    grep -vE ':_*fuse_dev_' |
    while IFS= read -r f; do
      task="${f%/wchan:*}"
      p="${task%/task/*}"
      stat=""
      read -r stat 2>/dev/null <"$task/stat" || true
      printf '%s:%s:%s%s\n' "${p##*/}" "${task##*/}" "$(printf '%s' "${stat##*) }" | cut -d' ' -f20)" \
        "$(awk '/ctxt_switches:/ { printf ":%s", $2 }' "$task/status" 2>/dev/null)"
    done
}

# The lines both lists have.
common_lines() { [ -n "$1" ] && [ -n "$2" ] && grep -xF "$1" <<<"$2"; }

# Remember which reads are blocked now, keeping only those that were already blocked on the
# last check if there are any, and set FROZEN_FOR to how long the oldest has been. Timed by
# the host's uptime, which a clock correction does not move.
FROZEN_FOR=0
track_frozen() {
  local id="" since="" current kept="" uptime
  FROZEN_FOR=0
  uptime=$(awk '{ print int($1) }' "${PROC_ROOT}/uptime")
  current=$(blocked_threads "$2")
  if [ -r "$FS_FROZEN_FILE" ]; then
    read -r id since <"$FS_FROZEN_FILE"
    [ "$id" != "$1" ] || kept=$(common_lines "$(tail -n +2 "$FS_FROZEN_FILE")" "$current")
  fi
  case "$since" in '' | *[!0-9]*) kept="" ;; esac
  if [ -n "$kept" ] && [ "$since" -le "$uptime" ]; then
    current="$kept"
    FROZEN_FOR=$((uptime - since))
    log "the same read has been unanswered for ${FROZEN_FOR}s"
  else
    since="$uptime"
  fi
  { printf '%s %s\n%s\n' "$1" "$since" "$current"; } >"${FS_FROZEN_FILE}.new" &&
    mv "${FS_FROZEN_FILE}.new" "$FS_FROZEN_FILE"
}

# The FUSE connections behind a process's sysbox-fs mounts, one number per line. The kernel
# names a connection after the minor device number of its mount. mountinfo is
# "id parent MAJ:MIN root mountpoint options... - fstype source superoptions".
sysboxfs_connections() {
  awk '{ for (i = 7; i < NF; i++) if ($i == "-") break
         if ($(i + 1) ~ /^fuse/ && $(i + 2) == "sysboxfs") { split($3, d, ":"); print d[2] } }' \
    "${PROC_ROOT}/$1/mountinfo" 2>/dev/null | sort -un
}

# Requests a connection has not answered. A connection that is gone has none.
waiting_on() {
  local w=""
  read -r w 2>/dev/null <"${FUSE_ROOT}/$1/waiting" || true
  case "$w" in '' | *[!0-9]*) echo 0 ;; *) echo "$w" ;; esac
}

# Names the running sysbox containers other than the given one. Restarting sysbox breaks every
# one of them. Fails when that could not be found out.
other_sysbox_containers() {
  local ids id runtime
  ids=$(dk ps --no-trunc --format '{{.ID}}' 2>/dev/null) || return 1
  for id in $ids; do
    [ "$id" != "$1" ] || continue
    if ! runtime=$(dk inspect -f '{{.HostConfig.Runtime}}' "$id" 2>/dev/null); then
      # One that ended between the two calls is no obstacle.
      dk ps --no-trunc --format '{{.ID}}' 2>/dev/null | grep -qxF "$id" && return 1
      continue
    fi
    [ "$runtime" != "sysbox-runc" ] || printf '%s ' "${id:0:12}"
  done
}

# Is the worker's sysbox-fs answering? Unlike `fs_probe`, a read that fails counts as a
# failure, because that is what an aborted connection gives. `cat` and not `read`: the shell
# reads one byte at a time, and a healthy sysbox-fs answers that with an error for some files.
# The shell waiting for `cat` carries the name the next run looks for.
fs_answers() {
  # shellcheck disable=SC2016  # expanded by the shell inside the container
  timeout -k 5 "$PROBE_TIMEOUT" docker exec "$1" /bin/sh -c '
    printf %s "$0" >/proc/self/comm
    for f in /proc/uptime /proc/sys/kernel/pid_max /proc/sys/net/ipv4/ip_unprivileged_port_start; do
      cat "$f" >/dev/null || exit 1
    done' "$FS_PROBE_NAME" >/dev/null 2>&1
}

# Would an agent that started now get the files it reads? 124 when no answer came. The same
# files as `fs_probe`, without the one only a nested container start needs.
agent_reads_answered() {
  # shellcheck disable=SC2016  # expanded by the shell inside the container
  timeout -k 5 "$PROBE_TIMEOUT" docker exec "$1" /bin/sh -c '
    printf %s "$0" >/proc/self/comm
    for f in /proc/swaps /proc/sys/kernel/random/boot_id /proc/sys/kernel/pid_max \
      /proc/sys/vm/overcommit_memory /sys/kernel/mm/transparent_hugepage/enabled /sys/devices/virtual/*; do
      [ -f "$f" ] && cat "$f"
    done >/dev/null 2>&1
    cat /proc/uptime >/dev/null' "$FS_PROBE_NAME" agent >/dev/null 2>&1
}

# Is a worker other than this one running? That is a deploy that has replaced it.
replaced_by_another() { worker_ids --no-trunc | grep -qvxF "$1"; }

refuse() {
  step "not attempted: $*"
  RECOVERY_OUTCOME="refused"
}

stopped_at() {
  step "stopped: $*"
  RECOVERY_OUTCOME="stopped"
  return 1
}

recover_sysboxfs() {
  local cid="$1" full="$2" name="$3"
  local now last="" workers runtime others pid conns started i n w undrained="" frozen stuck="" foreign=""
  now=$(date -u +%s)

  for n in systemctl flock awk xargs pkill; do
    command -v "$n" >/dev/null 2>&1 || { refuse "${n} is not on this host"; return; }
  done
  [ ! -r "$FS_ATTEMPT_FILE" ] || read -r last <"$FS_ATTEMPT_FILE"
  case "$last" in
    '' | *[!0-9]*) ;;
    *)
      if [ $((now - last)) -lt "$FS_RECOVER_COOLDOWN" ]; then
        refuse "a recovery already ran $((now - last))s ago, and only one is allowed every ${FS_RECOVER_COOLDOWN}s"
        return
      fi
      ;;
  esac
  workers=$(worker_ids --no-trunc)
  if [ "$workers" != "$full" ]; then
    refuse "this is not the only worker container running, which is what a deploy looks like partway"
    return
  fi
  runtime=$(dk inspect -f '{{.HostConfig.Runtime}}' "$cid" 2>/dev/null)
  [ "$runtime" = "sysbox-runc" ] || { refuse "the worker runs under '${runtime}', so sysbox-fs does not serve it"; return; }
  others=$(other_sysbox_containers "$full") || { refuse "could not tell whether other sysbox containers are running"; return; }
  [ -z "$others" ] || { refuse "restarting sysbox would also break the running container(s) ${others}"; return; }

  started=$(dk inspect -f '{{.State.StartedAt}}' "$cid" 2>/dev/null)
  pid=$(dk inspect -f '{{.State.Pid}}' "$cid" 2>/dev/null)
  conns=$(sysboxfs_connections "${pid:-0}")
  if [ -z "$started" ] || [ -z "$conns" ]; then
    refuse "could not find the worker's sysbox-fs mount, so its FUSE connection is unknown"
    return
  fi
  for n in $conns; do
    [ -w "${FUSE_ROOT}/${n}/abort" ] || { refuse "FUSE connection ${n} is not under ${FUSE_ROOT}"; return; }
  done

  # `undrained` holds the connections that have had requests waiting on every reading so far.
  frozen=$(tail -n +2 "$FS_FROZEN_FILE")
  for ((i = 0; i < FS_SAMPLES; i++)); do
    [ "$i" -eq 0 ] || sleep "$FS_SAMPLE_INTERVAL"
    if [ "$i" -eq 0 ]; then
      undrained=$(for n in "$FUSE_ROOT"/*/; do n=${n%/}; echo "${n##*/}"; done)
    fi
    undrained=$(for n in $undrained; do
      w=$(waiting_on "$n")
      [ "$w" -eq 0 ] || echo "$n"
    done)
    frozen=$(common_lines "$frozen" "$(blocked_threads "$(worker_pids "$cid" "$full")")")
  done
  for n in $undrained; do
    if grep -qxF "$n" <<<"$conns"; then stuck="${stuck}${n} "; else foreign="${foreign}${n} "; fi
  done
  if [ -z "$frozen" ] || [ -z "$stuck" ]; then
    refuse "sysbox-fs is still answering some requests, so it is slow rather than stuck"
    return
  fi
  if [ -n "$foreign" ]; then
    refuse "FUSE connection(s) ${foreign}also have requests that never clear and are not the worker's sysbox-fs, so what is blocked on which cannot be told"
    return
  fi
  if [ "$(dk inspect -f '{{.State.Running}} {{.State.StartedAt}}' "$cid" 2>/dev/null)" != "true ${started}" ]; then
    refuse "the worker stopped or restarted while it was being looked at"
    return
  fi
  # Last, because an unanswered one leaves one more process that cannot be killed.
  agent_reads_answered "$cid"
  case "$?" in
    124 | 137) ;;
    0) refuse "a new read of the files an agent starts with was answered, so agents can still start"; return ;;
    *) refuse "a new read from inside the worker failed instead of hanging"; return ;;
  esac

  exec 9>"${STATE_DIR}/sysboxfs-lock"
  flock -n 9 || { refuse "another run of this watchdog is recovering it"; return; }
  # A streak that carries no report time, so that whatever happens from here is reported.
  if ! { printf '%s\n' "$now" >"$FS_ATTEMPT_FILE" && write_state "$full" "$STREAK" 0 &&
    printf '%s %s %s %s\n' "$full" "$started" "$(tr '\n' ',' <<<"$conns")" "$name" >"${FS_MARKER_FILE}.new" &&
    mv "${FS_MARKER_FILE}.new" "$FS_MARKER_FILE"; }; then
    rm -f "$FS_MARKER_FILE"
    refuse "could not record progress in ${STATE_DIR}"
    return
  fi
  step "sysbox-fs connection ${stuck}has not answered one read for over ${FS_RECOVER_AFTER}s"
  finish_sysboxfs_recovery "$full" "$started" "$conns"
}

# `docker stop`, and wait for Docker to agree. Sets `state` for the caller.
stop_worker() {
  local try
  timeout 120 docker stop "$1" >/dev/null 2>&1
  for ((try = 0; try < 10; try++)); do
    state=$(dk inspect -f '{{.State.Running}} {{.State.StartedAt}}' "$1" 2>/dev/null)
    case "$state" in false*) return 0 ;; esac
    sleep 2
  done
  return 1
}

# Steps 1 to 4. Safe to run again from the top at any point.
finish_sysboxfs_recovery() {
  local full="$1" started="$2" conns="$3" state try others before after unit up out n mounted
  state=$(dk inspect -f '{{.State.Running}} {{.State.StartedAt}}' "$full" 2>/dev/null)

  if [ "$state" = "true ${started}" ]; then
    # Looked up again, because the kernel gives a connection's number away once it is gone.
    mounted=$(sysboxfs_connections "$(dk inspect -f '{{.State.Pid}}' "$full" 2>/dev/null)")
    for n in $(common_lines "$conns" "$mounted"); do
      [ -e "${FUSE_ROOT}/${n}/abort" ] || continue
      if ! { echo 1 >"${FUSE_ROOT}/${n}/abort"; } 2>/dev/null; then
        stopped_at "could not abort FUSE connection ${n}; the worker is still running"
        return
      fi
      step "aborted FUSE connection ${n}"
    done
    wait_until_freed "The worker is still running, but its /proc files are dead" || return
    # Before the worker goes down rather than after, while there is still something to lose.
    others=$(other_sysbox_containers "$full") || others="that could not be listed "
    [ -z "$others" ] || { stopped_at "container(s) ${others}started meanwhile, and restarting sysbox would break them"; return; }
    # Stopping a container makes sysbox ask sysbox-fs to forget it, and a daemon that answers
    # nothing does not answer that either. Without its socket the question fails at once and the
    # stop goes on. The daemon is about to be replaced, and the new one makes its own socket.
    rm -f "$FS_SOCKET"
    # Each `docker exec` that was hanging, the probes included, is a sysbox-runc on the host that
    # had already connected and waits for its answer. While there is one, containerd never sees
    # the container exit. They wait on a socket and not on FUSE, so they can be killed.
    pkill -9 -f "sysbox-runc .* exec .*${full}" 2>/dev/null
    if ! stop_worker "$full"; then
      stopped_at "the worker did not stop; its /proc files are dead until it does"
      return
    fi
    step "stopped the worker"
  fi

  case "$state" in
    false*)
      if replaced_by_another "$full"; then
        # The hung sysbox-fs is still the one running, and it now serves that worker. The
        # ordinary check watches it from here, and has to be free to act on it.
        step "a deploy has started another worker, so sysbox was not restarted"
        rm -f "$FS_MARKER_FILE" "$FS_ATTEMPT_FILE"
        RECOVERY_OUTCOME="superseded"
        return 1
      fi
      wait_until_freed "The worker is stopped" || return
      others=$(other_sysbox_containers "$full") || others="that could not be listed "
      [ -z "$others" ] || { stopped_at "container(s) ${others}run under sysbox, so restarting it would break them"; return; }
      up=false
      for try in 1 2; do
        [ "$try" -eq 1 ] || sleep "$FS_RETRY_PAUSE"
        before=$(timeout "$DOCKER_TIMEOUT" systemctl show -p MainPID --value sysbox-fs.service 2>/dev/null)
        timeout "$DOCKER_TIMEOUT" systemctl reset-failed sysbox sysbox-mgr sysbox-fs 2>/dev/null
        timeout 240 systemctl restart sysbox.service 2>/dev/null
        after=$(timeout "$DOCKER_TIMEOUT" systemctl show -p MainPID --value sysbox-fs.service 2>/dev/null)
        up=true
        for unit in sysbox sysbox-mgr sysbox-fs; do
          timeout "$DOCKER_TIMEOUT" systemctl is-active --quiet "${unit}.service" || up=false
        done
        # The same pid is the old daemon, still stuck.
        [ "${after:-0}" != "0" ] && [ "$after" != "$before" ] || up=false
        [ "$up" = "false" ] || break
      done
      [ "$up" = "true" ] || { stopped_at "sysbox did not come back"; return; }
      step "restarted sysbox"

      # A sysbox-fs that had to be killed leaves its dead mount for this container on the host,
      # and the new one cannot register the container over it. The container is not running, so
      # no mount of its own can be in use.
      awk -v id="$full" '{ for (i = 7; i < NF; i++) if ($i == "-") break
           if ($(i + 2) == "sysboxfs" && index($5, id)) print $5 }' "${PROC_ROOT}/1/mountinfo" 2>/dev/null |
        while IFS= read -r n; do
          timeout "$DOCKER_TIMEOUT" umount -l "$n" 2>/dev/null && log "recovery: removed the dead sysbox-fs mount ${n}"
        done

      for try in 1 2 3; do
        [ "$try" -eq 1 ] || sleep "$FS_RETRY_PAUSE"
        # Two workers would run the same jobs with different code.
        if replaced_by_another "$full"; then
          step "a deploy has started another worker, so the old one was left stopped"
          RECOVERY_OUTCOME="recovered"
          return 0
        fi
        out=$(timeout 90 docker start "$full" 2>&1)
        state=$(dk inspect -f '{{.State.Running}}' "$full" 2>/dev/null)
        [ "$state" != "true" ] || break
      done
      [ "$state" = "true" ] || { stopped_at "sysbox is back but the worker will not start: ${out}"; return; }
      step "started the worker"
      ;;
    true*) step "the worker has been started again since" ;;
    *) stopped_at "Docker did not say what state the worker is in"; return ;;
  esac

  for try in 1 2 3 4 5 6; do
    [ "$try" -eq 1 ] || sleep "$FS_RETRY_PAUSE"
    fs_answers "$full"
    case "$?" in
      0)
        step "sysbox-fs answers inside the worker"
        RECOVERY_OUTCOME="recovered"
        return 0
        ;;
      # One that got no answer cannot be cleaned up, so do not add another.
      124 | 137) break ;;
    esac
  done
  # Nothing is left to carry on with. The worker is up on a fresh connection, and the ordinary
  # check looks at that one from here.
  rm -f "$FS_MARKER_FILE"
  stopped_at "the worker is running again but sysbox-fs still does not answer in it"
}

# Wait until nothing is left for a sysbox restart to orphan, anywhere on the host. The
# connection's own count is not enough: a thread in fuse_flush waits for a lock, not a reply.
wait_until_freed() {
  local n left deadline=$((SECONDS + FS_FREED_WAIT))
  while :; do
    left=$(blocked_threads host | grep -c .)
    for n in $conns; do left=$((left + $(waiting_on "$n"))); done
    [ "$left" -gt 0 ] || return 0
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 1
  done
  stopped_at "${left} thread(s) or request(s) are still blocked on FUSE ${FS_FREED_WAIT}s after the abort, and restarting sysbox now would orphan them until the host reboots. ${1}. If this does not clear, reboot the host"
}

# Carry on with a recovery that began and did not finish. Fails when there is none, and the
# ordinary checks go ahead.
resume_sysboxfs_recovery() {
  local full started conns name known state now running
  [ -r "$FS_MARKER_FILE" ] || return 1
  exec 9>"${STATE_DIR}/sysboxfs-lock"
  flock -n 9 || { log "a sysbox-fs recovery is running"; return 0; }
  read -r full started conns name <"$FS_MARKER_FILE"
  conns=$(tr ',' '\n' <<<"$conns" | grep -E '^[0-9]+$')
  if ! known=$(dk ps -a --no-trunc --format '{{.ID}}' 2>/dev/null); then
    err "a sysbox-fs recovery is unfinished and docker does not answer -- trying again on the next run"
    return 0
  fi

  state=$(dk inspect -f '{{.State.Running}} {{.State.StartedAt}}' "$full" 2>/dev/null)
  if ! grep -qxF "$full" <<<"$known" || { [ "${state%% *}" = "false" ] && [ -n "$(worker_ids --no-trunc)" ]; }; then
    log "the worker whose sysbox-fs recovery was unfinished (${full:0:12}) has been replaced or removed -- nothing left to finish"
    rm -f "$FS_MARKER_FILE" "$FS_ATTEMPT_FILE"
    forget_sysboxfs
    exec 9>&-
    return 1
  fi
  # If the last run ended before the abort, the hang may have cleared by itself since.
  if [ "$state" = "true ${started}" ] && ! fs_probe_outstanding "$(worker_pids "$full" "$full")" && fs_answers "$full"; then
    log "${name}: sysbox-fs answers and nothing had been changed -- dropping the unfinished recovery"
    rm -f "$FS_MARKER_FILE" "$FS_ATTEMPT_FILE"
    forget_sysboxfs
    exec 9>&-
    return 1
  fi

  STATE_FILE="$FS_STATE_FILE"
  read_state "$full"
  step "carrying on with an unfinished recovery"
  finish_sysboxfs_recovery "$full" "$started" "$conns"
  now=$(date -u +%s)
  if [ "$RECOVERY_OUTCOME" = "recovered" ]; then
    forget_sysboxfs
    report_sysboxfs "${full:0:12}" "$name" unfinished "" 0
  elif [ "$LAST_REPORT" -gt 0 ] && [ $((now - LAST_REPORT)) -lt "$REALERT_INTERVAL" ] &&
    { running=$(dk inspect -f '{{.State.Running}}' "$full" 2>/dev/null); [ "${running:-null}" = "$(cat "$FS_PAGED_FILE" 2>/dev/null)" ]; }; then
    # Unless the worker has gone down, or come up, since that page said otherwise.
    log "${name}: already reported $((now - LAST_REPORT))s ago -- suppressed"
  else
    write_state "$full" "$STREAK" "$now"
    report_sysboxfs "${full:0:12}" "$name" unfinished "" 0 ||
      write_state "$full" "$STREAK" "$((now - REALERT_INTERVAL + ALERT_RETRY_INTERVAL))"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Deliver the alert through the web container's Rails process. Web is on the same
# host, shares the image and the credentials, and is untouched by the worker's
# cgroup -- so it is the one process that can page while the worker cannot.
# Failure here is logged, never fatal: the incident file and journald entry stand on
# their own.
# ---------------------------------------------------------------------------
alert() {
  local payload="$1" web out
  web=$(dk ps --filter "name=${WEB_FILTER}" --format '{{.ID}}' 2>/dev/null | head -1)
  if [ -z "$web" ]; then
    err "no running container matching '${WEB_FILTER}' -- alert not delivered to Slack"
    return 1
  fi
  if out=$(printf '%s' "$payload" |
    timeout 240 docker exec -i "$web" bin/rails zimmer:worker_wedge_alert 2>&1); then
    log "alert delivered via ${WEB_FILTER}: ${out}"
    return 0
  fi
  err "alert delivery via ${WEB_FILTER} failed: ${out}"
  return 1
}

# ---------------------------------------------------------------------------
# Bounded recovery. Called only when the cgroup census proved the container empty.
# Appends human-readable steps to RECOVERY_STEPS and sets RECOVERY_OUTCOME.
# ---------------------------------------------------------------------------
step() {
  log "recovery: $*"
  if [ -z "$RECOVERY_STEPS" ]; then
    RECOVERY_STEPS="$*"
  else
    RECOVERY_STEPS="${RECOVERY_STEPS}; $*"
  fi
}

recover() {
  local cid="$1" full="$2" cg="$3" shims pid waited state start_err

  # The shim is the process Docker talks to about this container. Killing it is what
  # finally moves a wedged container to `exited` -- `docker kill`, `restart` and
  # `rm -f` all fail first ("tried to kill container, but did not receive an exit
  # event"), which is rung 2 of #502's ladder.
  shims=$(pgrep -f "containerd-shim.*${full}" 2>/dev/null | tr '\n' ' ')
  if [ -z "$shims" ]; then
    step "no containerd shim found for ${full}"
    RECOVERY_OUTCOME="failed"
    return 1
  fi
  step "killing containerd shim(s) ${shims}"
  # shellcheck disable=SC2086
  kill -9 $shims 2>/dev/null

  waited=0
  while [ "$waited" -lt "$EXIT_WAIT" ]; do
    state=$(dk inspect -f '{{.State.Running}}' "$cid" 2>/dev/null)
    [ "$state" = "true" ] || break
    sleep 2
    waited=$((waited + 2))
  done

  state=$(dk inspect -f '{{.State.Running}}' "$cid" 2>/dev/null)
  if [ "$state" = "true" ]; then
    # Still running after the shim died: exec may have come back (Docker's own
    # restart policy can win the race), or the container is wedged harder than #502
    # describes. Distinguish the two rather than reporting a guess.
    if probe "$cid" >/dev/null 2>&1; then
      step "container is running and exec answers again"
      RECOVERY_OUTCOME="restarted"
      return 0
    fi
    step "container still reports running ${EXIT_WAIT}s after the shim was killed, and exec still fails"
    RECOVERY_OUTCOME="failed"
    return 1
  fi
  step "container left the running state"

  # RE-ASSERT before the second destructive step, because the world moved while we
  # waited. The container id survives a restart, so `docker-<id>.scope` and the task
  # dir below are the SAME paths a restarted container uses -- and Docker's own restart
  # policy can bring the worker back inside the poll interval. Killing "leftovers" then
  # means killing a live worker's PID 1 and its Ruby processes, and reporting success.
  # The census at the top of the run is stale by now; take a fresh one.
  state=$(dk inspect -f '{{.State.Running}}{{.State.Restarting}}' "$cid" 2>/dev/null)
  if [ "$state" != "falsefalse" ]; then
    step "container came back on its own (${state:-unknown}) -- leaving it alone"
    if probe "$cid" >/dev/null 2>&1; then
      RECOVERY_OUTCOME="restarted"
      return 0
    fi
    RECOVERY_OUTCOME="failed"
    return 1
  fi
  read -r _ live_now known_now <<<"$(cgroup_census "$cg")"
  if [ "$known_now" != "1" ] || [ "${live_now:-1}" -gt 0 ]; then
    step "workload reappeared in the cgroup (${live_now:-unknown}) -- aborting before touching anything else"
    RECOVERY_OUTCOME="skipped"
    return 1
  fi

  # The `init: true` shim is reparented to PID 1 rather than reaped, and holds the
  # cgroup open. Rung 3 of the ladder.
  if [ -n "$cg" ] && [ -d "$cg" ]; then
    # Recursive for the same reason the census is: anything left is in this subtree,
    # not necessarily in its root. The census already established that nothing here
    # owns work.
    while read -r pid; do
      [ -n "$pid" ] || continue
      step "killing orphaned in-cgroup pid ${pid} ($(cat "/proc/${pid}/comm" 2>/dev/null))"
      kill -9 "$pid" 2>/dev/null
    done < <(find "$cg" -name cgroup.procs -exec cat {} + 2>/dev/null | sort -u)
  fi

  if start_err=$(dk start "$cid" 2>&1); then
    step "docker start succeeded"
  else
    step "docker start failed: ${start_err}"
    # Rung 4/5: containerd leaves the task directory behind, and `start` refuses
    # while it exists. Only ever remove it while the container is genuinely down --
    # containerd is actively using that directory for a container that is starting.
    state=$(dk inspect -f '{{.State.Running}}{{.State.Restarting}}' "$cid" 2>/dev/null)
    if [ "$state" != "falsefalse" ]; then
      step "container is ${state:-unknown} -- not removing a task dir containerd may be using"
      RECOVERY_OUTCOME="failed"
      return 1
    fi
    if [ -d "/run/containerd/io.containerd.runtime.v2.task/moby/${full}" ]; then
      step "removing stale containerd task dir"
      rm -rf "/run/containerd/io.containerd.runtime.v2.task/moby/${full}"
      if start_err=$(dk start "$cid" 2>&1); then
        step "docker start succeeded after clearing the stale task dir"
      else
        step "docker start failed again: ${start_err}"
        RECOVERY_OUTCOME="exited"
        return 1
      fi
    else
      RECOVERY_OUTCOME="exited"
      return 1
    fi
  fi

  # Started is not the same as usable. Ask the question that started all this.
  if probe "$cid" >/dev/null 2>&1; then
    step "exec answers again"
    RECOVERY_OUTCOME="restarted"
    return 0
  fi
  step "container started but exec still fails"
  RECOVERY_OUTCOME="failed"
  return 1
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
resume_sysboxfs_recovery && exit 0
send_unsent_report

cid=$(find_worker)
if [ -z "$cid" ]; then
  load_state
  now_epoch=$(date -u +%s)

  # A worker that is merely absent is not this watchdog's problem: an exited container
  # between deploys is already visible to Docker and to the deploy. But a worker that
  # is absent AFTER we reported it wedged is a different thing entirely -- `docker ps`
  # stops listing it, so the probe would go quiet forever and the single page we
  # already sent becomes the only signal a permanently dead worker ever produces.
  # Nothing else in Zimmer notices: every cron job runs in the worker. So keep saying
  # it, on the same throttle, until a healthy worker turns up and clears the state.
  if [ -n "$SAVED_ID" ] && [ "$LAST_REPORT" -gt 0 ]; then
    if [ $((now_epoch - LAST_REPORT)) -lt "$REALERT_INTERVAL" ]; then
      log "the worker reported wedged (${SAVED_ID}) is still absent -- reported $((now_epoch - LAST_REPORT))s ago, suppressed"
      exit 0
    fi

    err "the worker reported wedged (${SAVED_ID}) is GONE: no container matches '${FILTER}', so nothing is running Zimmer's jobs"
    gone_payload=$(
      cat <<JSON
{
  "schema": 1,
  "kind": "absent",
  "host": "$(json_escape "$(hostname)")",
  "detected_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "container": {
    "id": "$(json_escape "$SAVED_ID")",
    "running": false
  },
  "probe": {
    "consecutive_failures": ${STREAK},
    "last_error": "no container matches '$(json_escape "$FILTER")' -- it is not running at all"
  },
  "recovery": {
    "attempted": false,
    "outcome": "exited",
    "steps": ""
  }
}
JSON
    )
    printf '%s\n' "$gone_payload" >"${INCIDENT_DIR}/$(date -u +%Y-%m-%dT%H-%M-%SZ)-${SAVED_ID}-absent.json"
    command -v logger >/dev/null 2>&1 &&
      logger -t "$TAG" -p daemon.err "worker ${SAVED_ID} reported wedged is now absent; no worker is running"
    if alert "$gone_payload"; then
      write_state "$SAVED_ID" "$STREAK" "$now_epoch"
    else
      # Do not let a failed delivery buy an hour of silence -- retry sooner.
      write_state "$SAVED_ID" "$STREAK" "$((now_epoch - REALERT_INTERVAL + ALERT_RETRY_INTERVAL))"
    fi
    exit 0
  fi

  clear_state
  log "no running container matching '${FILTER}' -- nothing to probe"
  exit 0
fi

full=$(dk inspect -f '{{.Id}}' "$cid" 2>/dev/null)
name=$(dk inspect -f '{{.Name}}' "$cid" 2>/dev/null | sed 's|^/||')
[ -n "$full" ] || { err "could not inspect container ${cid}"; exit 1; }

# A PAUSED container is not this failure, and saying it is would be a false claim.
# `docker pause` freezes the cgroup, so every `docker exec` fails with an error that
# reads exactly like the wedge -- but the cause is known, benign and reversible, the
# processes are all still there, and `docker unpause` fixes it. Deciding this BEFORE
# the probe is deliberate: it is the difference between an alarm that reports what it
# saw and one that reports what it assumed.
#
# It is still worth a page on a worker, because a paused worker runs nothing. It just
# has to be paged as what it is.
paused=$(dk inspect -f '{{.State.Paused}}' "$cid" 2>/dev/null)
if [ "$paused" = "true" ]; then
  forget_sysboxfs
  read_state "$full"
  now_epoch=$(date -u +%s)
  if [ "$LAST_REPORT" -gt 0 ] && [ $((now_epoch - LAST_REPORT)) -lt "$REALERT_INTERVAL" ]; then
    log "${name}: paused (reported $((now_epoch - LAST_REPORT))s ago, suppressed)"
    exit 0
  fi
  err "${name} (${cid}) is PAUSED: every exec into it fails and it is running no jobs, but this is not the #502 wedge -- 'docker unpause' clears it"
  paused_payload=$(
    cat <<JSON
{
  "schema": 1,
  "kind": "paused",
  "host": "$(json_escape "$(hostname)")",
  "detected_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "container": {
    "id": "$(json_escape "$cid")",
    "name": "$(json_escape "$name")",
    "running": true
  },
  "recovery": {
    "attempted": false,
    "outcome": "skipped",
    "steps": "a paused container is never recovered automatically -- unpausing is a decision for whoever paused it"
  }
}
JSON
  )
  printf '%s\n' "$paused_payload" >"${INCIDENT_DIR}/$(date -u +%Y-%m-%dT%H-%M-%SZ)-${cid}-paused.json"
  command -v logger >/dev/null 2>&1 &&
    logger -t "$TAG" -p daemon.err "worker ${name} is paused; it is running no jobs"
  if alert "$paused_payload"; then
    write_state "$full" "0" "$now_epoch"
  else
    write_state "$full" "0" "$((now_epoch - REALERT_INTERVAL + ALERT_RETRY_INTERVAL))"
  fi
  exit 0
fi

read_state "$full"

if exec_would_pile_up "$cid" "$full"; then
  log "${name}: not running the exec probe -- an earlier one is still blocked on sysbox-fs"
  check_sysboxfs "$cid" "$full" "$name" blocked
  exit 0
fi

probe_err=$(probe "$cid")
probe_rc=$?

if [ "$probe_rc" -eq 0 ]; then
  clear_state
  log "${name}: exec probe OK"
  check_sysboxfs "$cid" "$full" "$name" ok
  exit 0
fi

# An exec that timed out and left its runc blocked on a FUSE read is sysbox-fs not
# answering, not the #502 wedge, whose exec fails fast. The wedge's page and runbook would
# both be wrong for it.
if [ "$probe_rc" -eq 124 ] && runc_among "$(fuse_waiters "$(worker_pids "$cid" "$full")")"; then
  log "${name}: exec probe timed out, blocked on a FUSE read"
  check_sysboxfs "$cid" "$full" "$name" blocked
  exit 0
fi

# Any other failure says nothing about sysbox-fs, so its checks are not consecutive.
forget_sysboxfs

streak=$((STREAK + 1))
now_epoch=$(date -u +%s)
write_state "$full" "$streak" "$LAST_REPORT"

if [ "$streak" -lt "$FAILURES_TO_ACT" ]; then
  log "${name}: exec probe FAILED (rc=${probe_rc}, ${streak}/${FAILURES_TO_ACT}): ${probe_err}"
  exit 0
fi

# Re-read state before declaring a wedge: a container that has since exited is a
# normal failure Docker is already handling, not the silent one.
running=$(dk inspect -f '{{.State.Running}}' "$cid" 2>/dev/null)
if [ "$running" != "true" ]; then
  clear_state
  log "${name}: exec fails but the container is no longer running -- normal exit path, leaving it to Docker"
  exit 0
fi

# Already reported and still broken: keep counting, stay quiet. Re-reporting every
# tick would boot a Rails process a minute on a memory-starved host and bury the
# original alert.
if [ "$LAST_REPORT" -gt 0 ] && [ $((now_epoch - LAST_REPORT)) -lt "$REALERT_INTERVAL" ]; then
  log "${name}: still wedged (${streak} consecutive failures), last reported $((now_epoch - LAST_REPORT))s ago -- suppressed until ${REALERT_INTERVAL}s have passed"
  exit 0
fi
write_state "$full" "$streak" "$now_epoch"

oom=$(dk inspect -f '{{.State.OOMKilled}}' "$cid" 2>/dev/null)
restarts=$(dk inspect -f '{{.RestartCount}}' "$cid" 2>/dev/null)
runtime=$(dk inspect -f '{{.HostConfig.Runtime}}' "$cid" 2>/dev/null)
mem_limit=$(dk inspect -f '{{.HostConfig.Memory}}' "$cid" 2>/dev/null)
started_at=$(dk inspect -f '{{.State.StartedAt}}' "$cid" 2>/dev/null)
pid=$(dk inspect -f '{{.State.Pid}}' "$cid" 2>/dev/null)

cg=$(find_cgroup "$pid" "$full")
read -r cg_total cg_workload cg_known <<<"$(cgroup_census "$cg")"
oom_kill=$(cgroup_field "$cg" oom_kill)
oom_events=$(cgroup_field "$cg" oom)

err "${name} (${cid}) is WEDGED: running=true, ${streak} consecutive exec failures, ${cg_workload} live workload processes in its cgroup"
log "last exec error: ${probe_err}"

# Recovery is gated on the census, and on having *been able* to take one: an
# unreadable cgroup means unknown, and unknown is not a licence to kill.
recovery_attempted=false
if [ "$RECOVER" != "1" ]; then
  RECOVERY_OUTCOME="disabled"
  log "recovery disabled (ZIMMER_WATCHDOG_RECOVER=${RECOVER}) -- detecting and alerting only"
elif [ -z "$cg" ] || [ "$cg_known" != "1" ]; then
  RECOVERY_OUTCOME="skipped"
  log "recovery skipped: could not enumerate the container's cgroup, so 'is anything still running in there?' is unanswered"
elif [ "$cg_workload" -gt 0 ]; then
  RECOVERY_OUTCOME="skipped"
  log "recovery skipped: ${cg_workload} process(es) other than the init shim are still alive in the cgroup"
else
  recovery_attempted=true
  recover "$cid" "$full" "$cg"
fi

now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
payload=$(
  cat <<JSON
{
  "schema": 1,
  "host": "$(json_escape "$(hostname)")",
  "detected_at": "${now}",
  "container": {
    "id": "$(json_escape "$cid")",
    "name": "$(json_escape "$name")",
    "runtime": "$(json_escape "$runtime")",
    "running": ${running},
    "oom_killed": ${oom:-false},
    "restart_count": ${restarts:-0},
    "memory_limit_bytes": ${mem_limit:-0},
    "started_at": "$(json_escape "$started_at")"
  },
  "probe": {
    "consecutive_failures": ${streak},
    "timeout_seconds": ${PROBE_TIMEOUT},
    "last_error": "$(json_escape "$probe_err")"
  },
  "cgroup": {
    "path": "$(json_escape "$cg")",
    "census_known": $([ "${cg_known:-0}" = "1" ] && printf true || printf false),
    "process_count": ${cg_total:-0},
    "workload_process_count": ${cg_workload:-0},
    "oom_events": ${oom_events:-null},
    "oom_kills": ${oom_kill:-null}
  },
  "recovery": {
    "attempted": ${recovery_attempted},
    "outcome": "$(json_escape "$RECOVERY_OUTCOME")",
    "steps": "$(json_escape "$RECOVERY_STEPS")"
  }
}
JSON
)

incident_file="${INCIDENT_DIR}/${now//:/-}-${cid}.json"
printf '%s\n' "$payload" >"$incident_file"
log "incident written to ${incident_file}"

# journald carries it even if Slack does not.
command -v logger >/dev/null 2>&1 &&
  logger -t "$TAG" -p daemon.err \
    "worker ${name} wedged (running=true, exec fails, ${cg_workload} workload procs, oom_kills=${oom_kill:-unread}); recovery=${RECOVERY_OUTCOME}"

# The incident file and the journald line stand on their own, but the PAGE is the only
# part a human sees -- so a failed delivery must not buy the full silence window.
if ! alert "$payload"; then
  write_state "$full" "$streak" "$((now_epoch - REALERT_INTERVAL + ALERT_RETRY_INTERVAL))"
  log "alert delivery failed -- will retry in ~${ALERT_RETRY_INTERVAL}s rather than waiting out the full re-alert interval"
fi

# A recovered container starts clean, so the next real failure is judged on its own
# streak rather than inheriting this one's.
if [ "$RECOVERY_OUTCOME" = "restarted" ]; then
  clear_state
  log "recovery restored exec on ${name}"
fi

exit 0
