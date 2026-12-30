#!/usr/bin/env bash
# The web watchdog against a Ruby process that is really frozen: one of its threads takes a
# native lock that is never released, while holding the interpreter lock, so no Ruby code in
# the process can run again. Checks what the stubbed tests in
# test/scripts/web_watchdog_test.rb take as given: that Docker, gdb and Ruby's own stack
# dump work on such a process, and that a restart brings it back.
#
# Needs root, Docker and gdb on a throwaway machine. CI runs it as `web-watchdog-freeze`.
set -euo pipefail

IMAGE="ruby:$(cat "$(dirname "$0")/../.ruby-version" | sed 's/^ruby-//')-slim"
WATCHDOG="$(cd "$(dirname "$0")" && pwd)/web-watchdog.sh"
WORK=$(mktemp -d)
chmod 755 "$WORK"
export ZIMMER_WEB_WATCHDOG_SERVICE="zimmer-freeze-test"
export ZIMMER_WEB_WATCHDOG_STATE_DIR="$WORK/state"
export ZIMMER_WEB_WATCHDOG_PROBE_TIMEOUT=2
export ZIMMER_WEB_WATCHDOG_FAILURES_TO_ACT=2
export ZIMMER_WEB_WATCHDOG_MAX_RESTARTS=1
trap 'docker rm -f freeze-web freeze-worker >/dev/null 2>&1; rm -rf "$WORK"' EXIT

fail() { echo "FAIL: $*"; docker logs --tail 40 freeze-web 2>&1 || true; exit 1; }
expect() { grep -qE "$2" "$1" || { cat "$1"; fail "$3 (no match for: $2)"; }; }

"$(dirname "$0")/../.github/scripts/pull-official-image.sh" "$IMAGE"

cat >"$WORK/server.rb" <<'RUBY'
require "socket"
require "fiddle"

def freeze_the_interpreter
  libc = Fiddle.dlopen(nil)
  lock = Fiddle::Function.new(libc["pthread_mutex_lock"], [ Fiddle::TYPE_VOIDP ], Fiddle::TYPE_INT, need_gvl: true)
  mutex = Fiddle::Pointer.malloc(64)
  mutex[0, 64] = "\0" * 64
  2.times { lock.call(mutex) }
end

def waiting_for_work(queue) = queue.pop

Thread.new { waiting_for_work(Queue.new) }
server = TCPServer.new("0.0.0.0", 80)
loop do
  Thread.new(server.accept) do |socket|
    freeze_the_interpreter if socket.gets.to_s.include?("/freeze")
    socket.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
    socket.close
  end
end
RUBY

mkdir -p "$WORK/app/bin"
# shellcheck disable=SC2016  # expanded by the stub
printf '#!/bin/sh\n[ "$1" = zimmer:web_freeze_report ] && cat >>/app/report\n' >"$WORK/app/bin/rails"
chmod 755 "$WORK/app/bin/rails"
chmod 777 "$WORK/app"

docker run -d --pull=never --name freeze-worker --label "service=$ZIMMER_WEB_WATCHDOG_SERVICE" --label role=worker \
  -v "$WORK/app:/app" -w /app "$IMAGE" sleep 3600 >/dev/null
docker run -d --pull=never --init --name freeze-web --label "service=$ZIMMER_WEB_WATCHDOG_SERVICE" --label role=web \
  -v "$WORK/server.rb:/server.rb:ro" "$IMAGE" ruby /server.rb >/dev/null

url() { echo "http://$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' freeze-web)$1"; }
started() { docker inspect -f '{{.State.StartedAt}}' freeze-web; }
for _ in $(seq 30); do curl -sf --max-time 2 "$(url /up)" >/dev/null && break; sleep 1; done

echo "--- healthy"
"$WATCHDOG" | tee "$WORK/out"
expect "$WORK/out" "/up answered" "a healthy process was not seen as healthy"

echo "--- frozen"
before=$(started)
curl -s --max-time 2 "$(url /freeze)" >/dev/null || true
"$WATCHDOG" | tee "$WORK/out"
[ "$(started)" = "$before" ] || fail "restarted on the first failed check"
"$WATCHDOG" | tee "$WORK/out"
[ "$(started)" != "$before" ] || fail "not restarted"
curl -sf --max-time 2 "$(url /up)" >/dev/null || fail "not answering after the restart"

report="$WORK/app/report"
expect "$report" "^Web process was frozen; restarted and answering again$" "the page does not say what happened"
expect "$report" "in pthread_mutex_lock \(\)" "the native stacks do not show the lock"
expect "$report" "in thread_sched_wait_running_turn " "the native stacks do not show who waits for the interpreter"
line_of() { grep -n "$1" "$WORK/server.rb" | cut -d: -f1; }
expect "$report" "/server.rb:$(line_of 'lock.call(mutex)')$" "the Ruby stacks do not show the line that froze it"
expect "$report" "/server.rb:$(line_of 'queue.pop')$" "the Ruby stacks of the other threads are missing"
[ -z "$(ls "$ZIMMER_WEB_WATCHDOG_STATE_DIR/pending")" ] || fail "a delivered report is still pending"

echo "--- frozen again, over the restart limit"
"$WATCHDOG" >/dev/null
before=$(started)
: >"$report"
curl -s --max-time 2 "$(url /freeze)" >/dev/null || true
for _ in 1 2 3; do "$WATCHDOG" | tee "$WORK/out"; done
[ "$(started)" = "$before" ] || fail "restarted past the limit"
[ "$(grep -c 'was NOT restarted' "$report")" = 1 ] || fail "expected exactly one page about it"
echo "PASS"
