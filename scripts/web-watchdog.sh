#!/usr/bin/env bash
# Zimmer web watchdog -- restart a web container whose process is alive but has stopped
# answering, and keep a thread dump of it first.
#
# THE FAILURE THIS EXISTS FOR (issue #1818)
# -----------------------------------------
# On 2026-12-21 production's web process froze: it held its memory and its sockets, wrote
# nothing, and answered no request, /up included. Docker's restart policy acts on a
# container that exits, and kamal-proxy does not restart an unhealthy one, so nothing
# recovered it until an unrelated deploy replaced the container six minutes later.
#
# WHAT IT DOES
# ------------
# A systemd timer runs it every 30s on the host. It asks the newest web container for /up,
# straight over the container network. After FAILURES_TO_ACT failures in a row it:
#   1. writes down what each thread is doing, from outside the process: a frozen Ruby may
#      never run its own signal handlers. /proc gives the kernel's view, gdb the native
#      stacks, and gdb then has the process print its Ruby stacks to the container's log;
#   2. restarts the container and waits for /up;
#   3. pages at ERROR and ships the evidence, through a container's Rails process, because
#      the obs credentials live in the app's environment and not on the host. The worker
#      goes first: it is not the thing that just broke.
#
# WHAT IT MUST NOT DO
# -------------------
#   * Act on a slow boot or a deploy cutover. A container counts only once it has answered
#     /up since it last started, or has been up for BOOT_GRACE without doing so. Only the
#     newest container is watched, so one being drained is never touched.
#   * Act on one slow request. It takes a run of failures, and any answer resets the run.
#   * Restart in a loop. MAX_RESTARTS in RESTART_WINDOW, counted for the host and not per
#     container. Beyond that it collects evidence and pages, and leaves the container alone.
#
# Exit status is 0 for "I ran", including when a freeze was found. Installed by
# scripts/install-web-watchdog.sh.

set -uo pipefail

SERVICE="${ZIMMER_WEB_WATCHDOG_SERVICE:-zimmer}"

# 1 = restart a frozen container; 0 = evidence and page only.
RESTART="${ZIMMER_WEB_WATCHDOG_RESTART:-1}"

# A healthy /up answers in milliseconds. This also outlasts a request that holds a Puma
# thread for a few seconds.
PROBE_TIMEOUT="${ZIMMER_WEB_WATCHDOG_PROBE_TIMEOUT:-10}"

# At the timer's 30s cadence, about two to three minutes without a single answer.
FAILURES_TO_ACT="${ZIMMER_WEB_WATCHDOG_FAILURES_TO_ACT:-5}"

# How long a container may take to answer for the first time. A boot runs migrations.
BOOT_GRACE="${ZIMMER_WEB_WATCHDOG_BOOT_GRACE:-900}"

MAX_RESTARTS="${ZIMMER_WEB_WATCHDOG_MAX_RESTARTS:-3}"
RESTART_WINDOW="${ZIMMER_WEB_WATCHDOG_RESTART_WINDOW:-21600}"

# How often to repeat the page about a container it is not going to restart.
REALERT_INTERVAL="${ZIMMER_WEB_WATCHDOG_REALERT_INTERVAL:-3600}"

# How long to wait for /up after the restart before calling it failed.
RECOVERY_WAIT="${ZIMMER_WEB_WATCHDOG_RECOVERY_WAIT:-120}"

GDB_TIMEOUT="${ZIMMER_WEB_WATCHDOG_GDB_TIMEOUT:-60}"
# For the native half of the evidence and for the Ruby half, so that neither crowds out the other.
MAX_EVIDENCE_BYTES=150000

STATE_DIR="${ZIMMER_WEB_WATCHDOG_STATE_DIR:-/var/lib/zimmer-web-watchdog}"
PROC_ROOT="${ZIMMER_WEB_WATCHDOG_PROC_ROOT:-/proc}"
CGROUP_ROOT="${ZIMMER_WEB_WATCHDOG_CGROUP_ROOT:-/sys/fs/cgroup}"
STATE_FILE="${STATE_DIR}/streak"      # <container>@<start time> <failures> <last page>
ARMED_FILE="${STATE_DIR}/armed"       # <container>@<start time> that has answered /up
RESTARTS_FILE="${STATE_DIR}/restarts" # one epoch per restart
INCIDENT_DIR="${STATE_DIR}/incidents"
PENDING_DIR="${STATE_DIR}/pending"    # reports that have not been delivered yet
RECOVERED_FILE="${STATE_DIR}/recovered" # when it last paged about a process that woke up by itself

log() { printf '%s\n' "$*"; }
# The prefix is how journald files a line at error priority.
err() { printf '<3>ERROR: %s\n' "$*"; }
dk() { timeout 30 docker "$@"; }

mkdir -p "$INCIDENT_DIR" "$PENDING_DIR" || { err "cannot create ${STATE_DIR}"; exit 1; }
for tool in docker curl timeout; do
  command -v "$tool" >/dev/null 2>&1 || { err "${tool} is not on PATH"; exit 1; }
done
find "$INCIDENT_DIR" "$PENDING_DIR" -type f -mtime +30 -delete 2>/dev/null

newest_container() {
  dk ps --filter "label=service=${SERVICE}" --filter "label=role=$1" --format '{{.ID}}' 2>/dev/null | head -1
}

# Sets PROBE_RESULT. Any answer from Rails counts, a 500 included: a restart does not fix
# an app that is answering. 502-504 is Thruster saying that Puma did not.
probe() {
  local code rc
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time "$PROBE_TIMEOUT" "http://${1}/up")
  rc=$?
  if [ "$rc" -ne 0 ]; then
    PROBE_RESULT="no answer (curl exit ${rc})"
    return 1
  fi
  PROBE_RESULT="HTTP ${code}"
  case "$code" in 502 | 503 | 504) return 1 ;; esac
}

container_ip() {
  dk inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$1" 2>/dev/null | awk '{ print $1 }'
}

write_state() { printf '%s %s %s\n' "$1" "$2" "$3" >"${STATE_FILE}.new" && mv "${STATE_FILE}.new" "$STATE_FILE"; }

number() { case "${1:-}" in '' | *[!0-9]*) printf 0 ;; *) printf '%s' "$1" ;; esac; }

# ---------------------------------------------------------------------------
# Evidence
# ---------------------------------------------------------------------------
container_pids() {
  local dir
  for dir in "${CGROUP_ROOT}/system.slice/docker-${1}.scope" "${CGROUP_ROOT}/docker/${1}"; do
    [ -d "$dir" ] && find "$dir" -name cgroup.procs -exec cat {} + 2>/dev/null | sort -un
  done
}

# The server is the Ruby process holding the most memory. One-off Rails commands run in the
# same container.
ruby_pid() {
  local p rss best="" best_rss=0
  while read -r p; do
    [ -n "$p" ] || continue
    grep -qs 'libruby' "${PROC_ROOT}/${p}/maps" || continue
    rss=$(number "$(awk '$1 == "VmRSS:" { print $2 }' "${PROC_ROOT}/${p}/status" 2>/dev/null)")
    if [ "$rss" -gt "$best_rss" ]; then best="$p"; best_rss="$rss"; fi
  done <<<"$1"
  printf '%s' "$best"
}

# One line per thread: state, CPU ticks used, syscall number and the kernel function it is
# waiting in. Process names only, no command lines: those can carry secrets, and this is
# shipped to the log store.
thread_table() {
  local p t name state rest wchan call
  while read -r p; do
    [ -n "$p" ] || continue
    for t in "${PROC_ROOT}/${p}"/task/*; do
      name=$(cat "${t}/comm" 2>/dev/null) || continue
      rest=$(cat "${t}/stat" 2>/dev/null)
      state=$(awk '{ print $1 " cpu=" $12 + $13 }' <<<"${rest##*) }")
      wchan=$(cat "${t}/wchan" 2>/dev/null)
      call=$(cut -d' ' -f1 "${t}/syscall" 2>/dev/null)
      printf 'pid=%s tid=%s %s state=%s syscall=%s wchan=%s\n' "$p" "${t##*/}" "$name" "$state" "$call" "$wchan"
    done
  done <<<"$1"
}

# The binaries and their symbols are in the container's filesystem, which /proc/<pid>/root
# leads to. Those files belong to the container, so gdb must not run any script it finds
# there. Arguments are left out of the frames because they can hold request data.
run_gdb() {
  local pid="$1"
  shift
  timeout -k 5 "$GDB_TIMEOUT" gdb -nx -q -batch \
    -iex 'set auto-load off' -iex 'set debuginfod enabled off' \
    -iex "set sysroot ${PROC_ROOT}/${pid}/root" \
    -ex 'set pagination off' -ex 'set print frame-arguments none' -ex 'set backtrace limit 80' \
    "${PROC_ROOT}/${pid}/exe" -p "$pid" "$@" 2>&1 </dev/null | grep -vE '^(\[New LWP|Reading symbols|$)'
}

native_evidence() {
  local cid="$1" full="$2" pids pid
  pids=$(container_pids "$full")
  pid=$(ruby_pid "$pids")
  echo "== container"
  dk stats --no-stream --format 'cpu={{.CPUPerc}} memory={{.MemUsage}} pids={{.PIDs}}' "$cid"
  echo "load $(cat "${PROC_ROOT}/loadavg")"
  echo "== threads"
  thread_table "$pids"
  [ -n "$pid" ] || { echo "no Ruby process found in the container"; return; }
  echo "== kernel stacks of pid ${pid}"
  local t
  for t in "${PROC_ROOT}/${pid}"/task/*; do
    echo "tid ${t##*/}: $(awk '{ print $2 }' "${t}/stack" 2>/dev/null | tr '\n' ' ')"
  done
  echo "== sockets of pid ${pid}, by state"
  timeout 10 nsenter -t "$pid" -n ss -tanH 2>&1 | awk '{ print $1 " recv_q=" ($2 > 0 ? ">0" : "0") }' | sort | uniq -c
  echo "== threads, two seconds later"
  sleep 2
  thread_table "$pid"
  echo "== native stacks of pid ${pid}"
  if command -v gdb >/dev/null 2>&1; then
    run_gdb "$pid" -ex 'thread apply all bt'
  else
    echo "gdb is not installed on this host"
  fi
}

# Makes the process print its own Ruby stacks, with the function Ruby uses when it crashes.
# It takes no interpreter lock, but it runs inside the process, so it can hang on the same
# thing the process is stuck on. gdb is bounded, and the restart follows either way.
ruby_evidence() {
  local cid="$1" full="$2" pid since
  pid=$(ruby_pid "$(container_pids "$full")")
  [ -n "$pid" ] && command -v gdb >/dev/null 2>&1 || return
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  echo "== ruby stacks of pid ${pid}"
  # A signal already waiting for the process would otherwise cut the call short.
  run_gdb "$pid" -ex 'handle SIGSTOP SIGTERM SIGHUP SIGUSR1 SIGUSR2 nostop noprint nopass' \
    -ex 'set scheduler-locking on' -ex 'thread 1' \
    -ex 'call (void)rb_vmdebug_stack_dump_all_threads()' | grep -iE 'error|no symbol|not |signal'
  # Only the dump's own lines. Whatever else the container logs meanwhile, Thruster's request
  # log for one, can hold request data.
  dk logs --since "$since" "$cid" 2>&1 | grep -E '^(th: 0x|-- Control frame|c:[0-9]+ p:)'
}

capped() {
  head -c "$MAX_EVIDENCE_BYTES"
  [ "$(wc -c)" -eq 0 ] || printf '\n(cut at %s bytes)\n' "$MAX_EVIDENCE_BYTES"
}

# ---------------------------------------------------------------------------
# Delivery. A report is a title, a summary, a marker line and the evidence; see
# app/services/web_freeze_report.rb.
# ---------------------------------------------------------------------------
deliver() {
  local role cid out
  for role in worker web; do
    cid=$(newest_container "$role")
    [ -n "$cid" ] || continue
    if out=$(timeout 180 docker exec -i -u 1000:1000 -e HOME=/home/rails "$cid" \
      bin/rails zimmer:web_freeze_report <"$1" 2>&1); then
      log "report delivered through the ${role} container"
      mv "$1" "$INCIDENT_DIR/"
      return 0
    fi
    err "report not delivered through the ${role} container: $(tail -n 3 <<<"$out")"
  done
  return 1
}

# A report that did not get out is tried again every five minutes. Called once a run has done
# its checking, because a delivery can take minutes.
retry_pending() {
  local waiting
  waiting=$(find "$PENDING_DIR" -type f -name '*.txt' -mmin +5 2>/dev/null | head -1)
  [ -n "$waiting" ] || return 0
  touch "$waiting"
  deliver "$waiting" || true
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
cid=$(newest_container web)
[ -n "$cid" ] || { log "no running web container"; retry_pending; exit 0; }
IFS='|' read -r full name started paused < <(dk inspect -f '{{.Id}}|{{.Name}}|{{.State.StartedAt}}|{{.State.Paused}}' "$cid" 2>/dev/null)
name="${name#/}"
ip=$(container_ip "$cid")
if [ -z "$full" ] || [ -z "$ip" ]; then
  log "${cid}: could not inspect it, so not probed"
  exit 0
fi
[ "$paused" != "true" ] || { log "${name}: paused, so not probed"; exit 0; }
key="${full}@${started}"
now=$(date +%s)

saved_key="" streak=0 last_page=0
[ -r "$STATE_FILE" ] && read -r saved_key streak last_page <"$STATE_FILE"
streak=$(number "$streak")
last_page=$(number "$last_page")
[ "$saved_key" = "$key" ] || { streak=0; last_page=0; }

if probe "$ip"; then
  [ "$streak" -eq 0 ] || log "${name}: answering again after ${streak} failed checks"
  printf '%s\n' "$key" >"$ARMED_FILE"
  rm -f "$STATE_FILE"
  log "${name}: /up answered (${PROBE_RESULT})"
  retry_pending
  exit 0
fi

if ! grep -qsxF "$key" "$ARMED_FILE"; then
  age=$((now - $(number "$(date -d "$started" +%s 2>/dev/null)")))
  if [ "$age" -lt "$BOOT_GRACE" ]; then
    log "${name}: ${PROBE_RESULT}, but it started ${age}s ago and has not answered yet: still booting"
    retry_pending
    exit 0
  fi
fi

streak=$((streak + 1))
write_state "$key" "$streak" "$last_page"
log "${name}: /up FAILED (${streak}/${FAILURES_TO_ACT}): ${PROBE_RESULT}"
[ "$streak" -ge "$FAILURES_TO_ACT" ] || exit 0

recent=$(awk -v since="$((now - RESTART_WINDOW))" '$1 > since' "$RESTARTS_FILE" 2>/dev/null | grep -c .)
if [ "$RESTART" != "1" ]; then
  refusal="restarts are switched off on this host (ZIMMER_WEB_WATCHDOG_RESTART=${RESTART})"
elif [ "$recent" -ge "$MAX_RESTARTS" ]; then
  refusal="it has already restarted web ${recent} times in the last $((RESTART_WINDOW / 3600)) hours"
else
  refusal=""
fi
if [ -n "$refusal" ] && [ "$last_page" -gt 0 ] && [ $((now - last_page)) -lt "$REALERT_INTERVAL" ]; then
  log "${name}: still not answering; paged $((now - last_page))s ago, and not restarting because ${refusal}"
  retry_pending
  exit 0
fi

failure="$PROBE_RESULT"
err "${name} (${cid}): web is not answering /up; collecting evidence"
stamp=$(date -u +%Y-%m-%dT%H-%M-%SZ)
evidence=$(mktemp "${STATE_DIR}/evidence.XXXXXX")
trap 'rm -f "$evidence"' EXIT
native_evidence "$cid" "$full" 2>&1 | capped >"$evidence"

report="${PENDING_DIR}/${stamp}-${cid}.txt"
write_report() {
  {
    echo "$title"
    echo "Report: ${stamp}-${cid} (the same report twice is one incident)"
    echo "Host: $(hostname)"
    echo "Container: ${name} (${cid}), started ${started}"
    echo "Detected: ${stamp}, after ${streak} failed checks of /up in a row, the last with ${failure}"
    echo "Outcome: ${outcome}"
    echo "Restarts in the last $((RESTART_WINDOW / 3600)) hours before this one: ${recent} (limit ${MAX_RESTARTS})"
    echo "--- evidence ---"
    cat "$evidence"
  } >"${report}.new" && mv "${report}.new" "$report"
}
page=1

outcome=""
if probe "$ip"; then
  # gdb stops and resumes every thread, which can be enough to wake one that missed a
  # signal. That is a finding, and there is nothing left to restart.
  outcome="It started answering again while the evidence was collected, so it was not restarted."
  title="Web process stopped answering, then recovered while it was being examined"
  rm -f "$STATE_FILE"
  # A process that keeps doing this would otherwise page every few minutes.
  if [ $((now - $(number "$(cat "$RECOVERED_FILE" 2>/dev/null)"))) -lt "$REALERT_INTERVAL" ]; then
    page=0
  else
    printf '%s\n' "$now" >"$RECOVERED_FILE"
  fi
elif [ -n "$refusal" ]; then
  outcome="Not restarted: ${refusal}. Web is still down."
  title="Web process is not answering and was NOT restarted"
  write_state "$key" "$streak" "$now"
else
  ruby_evidence "$cid" "$full" 2>&1 | capped >>"$evidence"
  # The evidence took a while. In the meantime a deploy may have replaced the container, and
  # restarting one that Kamal has stopped would bring it back. Or somebody else restarted it,
  # and it is booting.
  if [ "$(newest_container web)" != "$cid" ] ||
    [ "$(dk inspect -f '{{.State.StartedAt}}' "$cid" 2>/dev/null)" != "$started" ]; then
    outcome="Not restarted: while the evidence was collected it was stopped or restarted, or a newer web container started."
    title="Web process stopped answering, and its container was stopped, restarted or replaced"
  else
    printf '%s\n' "$now" >>"$RESTARTS_FILE"
    # Written before the restart, so that a run cut short here still pages, on a later tick.
    title="Web process was frozen; restarting it, and the outcome is unknown"
    outcome="The watchdog was interrupted during the restart."
    write_report
    err "${name} (${cid}): restarting it"
    restart_out=$(timeout 90 docker restart -t 10 "$cid" 2>&1) || err "docker restart: ${restart_out}"
    deadline=$(($(date +%s) + RECOVERY_WAIT))
    title="Web process was frozen; restarted, but it is still NOT answering"
    outcome="docker restart ran (${restart_out}), and /up had not answered ${RECOVERY_WAIT}s later."
    while [ "$(date +%s)" -lt "$deadline" ]; do
      ip=$(container_ip "$cid")
      if [ -n "$ip" ] && probe "$ip"; then
        title="Web process was frozen; restarted and answering again"
        outcome="Restarted. /up answered again $(($(date +%s) - now))s after the last failed check."
        # It has answered, so a second freeze must not be taken for a slow boot.
        printf '%s@%s\n' "$full" "$(dk inspect -f '{{.State.StartedAt}}' "$cid" 2>/dev/null)" >"$ARMED_FILE"
        break
      fi
      sleep 2
    done
  fi
fi

write_report
err "${title}. ${outcome}"
sed 's/^/evidence: /' "$evidence"
if [ "$page" = 1 ]; then
  deliver "$report" || err "the report is kept and will be tried again"
else
  mv "$report" "$INCIDENT_DIR/"
  log "already paged about this in the last $((REALERT_INTERVAL / 60)) minutes, so not paged again"
fi
exit 0
