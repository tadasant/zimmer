#!/usr/bin/env bash
# Proves, under a real sysbox, that memory used by nested containers and image builds cannot
# take the worker down (tadasant/zimmer#1899).
#
# It boots the real bin/docker-entrypoint in a scaled-down worker, with a stand-in for the
# Rails worker that is the biggest single process in the container, as GoodJob is. Then it
# runs what broke production on 2026-12-23: a multi-stage build whose stages run at once, made
# of many processes that are each smaller than the worker.
#
#   container 1536 MB   pool 768 MB   nested Docker 384 MB   worker 300 MB
#
# The control is the same build with the cgroup setup made impossible. It must lose the
# worker, or surviving in the other half proves nothing. It is also the check that a worker
# whose limit cannot be set up still boots and says so.
#
# Runs on a disposable runner (.github/workflows/nested-docker-sysbox.yml) and needs an image
# tagged `worker`, built from .github/nested-docker/Dockerfile.
set -euo pipefail

IMAGE=busybox
POSTGRES=postgres:17-alpine
REDIS=redis:7-alpine
CGROUPS=/sys/fs/cgroup
SHARED=$CGROUPS/zimmer.sessions/sessions/shared
NESTED=$SHARED/nested-docker
failures=0

expect() { # <what> <wanted> <got>
  if [ "$2" = "$3" ]; then
    echo "ok: $1 ($3)"
  else
    echo "::error::$1: wanted '$2', got '$3'"
    failures=$((failures + 1))
  fi
}
expect_more() { # <what> <before> <after>
  if [ "$3" -gt "$2" ]; then
    echo "ok: $1 ($2 -> $3)"
  else
    echo "::error::$1: wanted more than $2, got $3"
    failures=$((failures + 1))
  fi
}

# 300 MB, touched. USR1 makes it take 200 MB more, to show the memory is really there.
WORKER='held = ["x" * (300 << 20)]
trap("USR1") { held << ("y" * (200 << 20)); File.write("/tmp/grown", "") }
File.write("/tmp/ready", Process.pid.to_s)
loop { sleep 1 }'

# boot <name> [docker run options...]
boot() {
  local name="$1"
  shift
  docker run -d --init --name "$name" --runtime=sysbox-runc --user 0:0 \
    --memory 1536m --memory-swap 1536m \
    -e ZIMMER_NESTED_DOCKER=1 \
    -e ZIMMER_SESSIONS_MEMORY_MAX_MB=768 \
    -e ZIMMER_NESTED_DOCKER_MEMORY_MAX_MB=384 \
    "$@" worker /rails/bin/docker-entrypoint ruby -e "$WORKER" >/dev/null
  for _ in $(seq 90); do
    if inside "$name" test -f /tmp/ready 2>/dev/null && nested "$name" info >/dev/null 2>&1; then
      docker save "$IMAGE" | nested "$name" load >/dev/null
      return 0
    fi
    sleep 1
  done
  echo "::error::'$name' did not come up"
  docker logs "$name" | tail -40
  exit 1
}

inside() { local outer="$1"; shift; timeout 60 docker exec "$outer" "$@"; }
nested() { local outer="$1"; shift; timeout 180 docker exec -i "$outer" docker "$@"; }
# shellcheck disable=SC2016 # the $1 and $2 in single quotes are awk's
event() { inside "$1" awk -v key="$3" '$1 == key { print $2 }' "$2/${4:-memory.events}"; }
status() { "$@" >/tmp/last-output 2>&1 && echo 0 || echo $?; }
failed() { [ "$(status "$@")" != 0 ] && echo yes || echo no; }

# hog <MB> <seconds>: a shell command in which one process holds that much memory.
hog() { echo "(head -c ${1}m /dev/zero; sleep $2) | tail -c ${1}m >/dev/null"; }

# Four stages at once, ten 60 MB processes each. 2.4 GB, and no process bigger than the worker.
parallel_build() {
  local stage
  for stage in 1 2 3 4; do
    echo "FROM $IMAGE AS s$stage"
    echo "RUN pids=; for i in \$(seq 10); do { $(hog 60 20); } & pids=\"\$pids \$!\"; done; for p in \$pids; do wait \$p || exit 1; done; touch /done$stage"
  done
  echo "FROM $IMAGE"
  for stage in 1 2 3 4; do echo "COPY --from=s$stage /done$stage /"; done
}

for image in "$IMAGE" "$POSTGRES" "$REDIS"; do docker pull -q "$image" >/dev/null; done

# The kernel's record of the kills since <time>: which limit ran out, and whose process died.
# Container ids are shortened to <id>, so each path is counted once.
kernel_kills() {
  sudo journalctl -k --since "$1" --no-pager | grep -o 'oom_memcg=.*,task=[^,]*' |
    sed -E 's/[0-9a-f]{64}/<id>/g; s#buildkit/[a-z0-9]+#buildkit/<id>#g' | sort | uniq -c
}

echo "--- control: the limit cannot be set up"
kernel_from="$(date '+%Y-%m-%d %H:%M:%S')"
boot control -e ZIMMER_SESSION_CGROUP_ROOT=/nonexistent/zimmer.sessions
expect "the worker boots without the limit, and says so" 1 \
  "$(docker logs control 2>&1 | grep -c 'nested Docker has NO memory bound')"
parallel_build | nested control build --no-cache - >/tmp/control-build 2>&1 || true
sleep 2
expect "without the limit, the build takes the worker down" false \
  "$(docker inspect -f '{{.State.Running}}' control)"
control_kills="$(kernel_kills "$kernel_from")"
echo "$control_kills"
expect_more "the kernel records the worker as a victim of the container's own cap" 0 \
  "$(grep -c 'oom_memcg=/system.slice/docker-<id>.scope,.*task=ruby' <<<"$control_kills" || true)"
docker rm -f control >/dev/null
sleep 1
kernel_from="$(date '+%Y-%m-%d %H:%M:%S')"

echo "--- the limit in place"
boot bounded
docker logs bounded 2>&1 | grep -E 'memory (cap|bound)'
worker_pid="$(inside bounded cat /tmp/ready)"
dockerd_pid="$(inside bounded sh -c 'grep -lx dockerd /proc/[0-9]*/comm | cut -d/ -f3')"

expect "the worker is outside the pool" "0::/zimmer.sessions/app" "$(inside bounded cat "/proc/$worker_pid/cgroup")"
echo "dockerd's cgroup: $(inside bounded cat "/proc/$dockerd_pid/cgroup")"
expect "dockerd is outside the pool" 0 \
  "$(inside bounded cat "/proc/$dockerd_pid/cgroup" | grep -c zimmer.sessions || true)"
expect "nested Docker's cap" $((384 << 20)) "$(inside bounded cat "$NESTED/memory.max")"

survived() { # <after what>
  expect "the worker is alive after $1" "$worker_pid" \
    "$(inside bounded sh -c "kill -0 $worker_pid && cat /tmp/ready")"
  expect "dockerd is alive after $1" dockerd "$(inside bounded cat "/proc/$dockerd_pid/comm")"
}

# contained <what> <docker arguments...>: it fails, killed under nested Docker's own cap.
contained() {
  local what="$1" before
  shift
  before="$(event bounded "$NESTED" oom_kill)"
  expect "$what fails" yes "$(failed nested bounded "$@")"
  expect_more "$what is killed under nested Docker's cap" "$before" "$(event bounded "$NESTED" oom_kill)"
  survived "$what"
}

contained "docker run over the limit" run --rm "$IMAGE" sh -c "$(hog 600 5)"
contained "docker run --cgroup-parent /elsewhere over the limit" \
  run --rm --cgroup-parent /elsewhere "$IMAGE" sh -c "$(hog 600 5)"
contained "docker run with a relative --cgroup-parent over the limit" \
  run --rm --cgroup-parent elsewhere "$IMAGE" sh -c "$(hog 600 5)"

parallel_build >/tmp/parallel.Dockerfile
contained "the parallel docker build" build --no-cache - </tmp/parallel.Dockerfile
printf 'FROM %s\nRUN %s\n' "$IMAGE" "$(hog 600 5)" >/tmp/single.Dockerfile
contained "docker build --cgroup-parent /elsewhere" \
  build --no-cache --cgroup-parent /elsewhere - </tmp/single.Dockerfile

echo "--- ordinary use"
for image in "$POSTGRES" "$REDIS"; do docker save "$image" | nested bounded load >/dev/null; done
nested bounded run -d --name pg -e POSTGRES_PASSWORD=x "$POSTGRES" >/dev/null
nested bounded run -d --name redis --cgroup-parent /elsewhere "$REDIS" >/dev/null
for _ in $(seq 40); do
  postgres="$(status nested bounded exec pg psql -h 127.0.0.1 -U postgres -c 'select 1')"
  [ "$postgres" != 0 ] || break
  sleep 1
done
expect "Postgres answers" 0 "$postgres"
redis_pid="$(nested bounded inspect -f '{{.State.Pid}}' redis)"
expect "Redis asked for another cgroup and is under the cap" "0::${NESTED#"$CGROUPS"}/$(nested bounded inspect -f '{{.Id}}' redis)" \
  "$(inside bounded cat "/proc/$redis_pid/cgroup")"
expect "no cgroup a session asked for exists" "" "$(inside bounded find "$CGROUPS" -name elsewhere)"
expect "Redis answers" PONG "$(nested bounded exec redis redis-cli ping)"
expect "docker stats works for a container that was moved" 0 "$(status nested bounded stats --no-stream redis)"
expect "docker update works for a container that was moved" 0 \
  "$(status nested bounded update --memory 200m --memory-swap 200m redis)"
expect "a build that fits succeeds" 0 \
  "$(printf 'FROM %s\nRUN %s\n' "$IMAGE" "$(hog 50 1)" | status nested bounded build --no-cache -)"

echo "--- what the app needs from the shared tier"
nested bounded rm -f pg redis >/dev/null
as_app() { timeout 60 docker exec -u 1000:1000 bounded sh -c "$1"; }
expect "the app can create and cap a session's cgroup" 0 \
  "$(status as_app "mkdir $SHARED/session-1 && echo $((512 << 20)) > $SHARED/session-1/memory.max")"
expect "the app cannot change nested Docker's cap" yes "$(failed as_app "echo max > $NESTED/memory.max")"

# A session that holds a boost leaves everyone else, nested Docker included, "pool minus
# boost" on the shared tier (SessionMemoryBoost).
as_app "echo $((300 << 20)) > $SHARED/memory.max"
before="$(event bounded "$SHARED" oom memory.events.local)"
expect "a container over what a boost leaves is killed" yes "$(failed nested bounded run --rm "$IMAGE" sh -c "$(hog 340 5)")"
expect_more "it is killed under the shared tier's cap" "$before" "$(event bounded "$SHARED" oom memory.events.local)"
as_app "echo max > $SHARED/memory.max"
survived "the shared tier's cap"

echo "--- sessions and nested Docker both at their limits"
POOL=$CGROUPS/zimmer.sessions/sessions
before="$(event bounded "$POOL" oom memory.events.local)"
docker exec -d bounded sh -c "echo \$\$ > $SHARED/session-1/cgroup.procs; $(hog 480 25)"
nested bounded run --rm "$IMAGE" sh -c "$(hog 340 15)" >/dev/null 2>&1 || true
expect_more "the pool's cap fired" "$before" "$(event bounded "$POOL" oom memory.events.local)"
survived "a full pool"
inside bounded sh -c "kill -USR1 $worker_pid"
sleep 5
expect "the worker can still take 200 MB more" 0 "$(status inside bounded test -f /tmp/grown)"
survived "growing"

expect "the container's own cap never fired" 0 "$(event bounded "$CGROUPS" oom memory.events.local)"
expect "nothing in the worker's cgroup was killed" 0 "$(event bounded "$CGROUPS/zimmer.sessions/app" oom_kill)"
expect "the runc wrapper logged no fallback" 0 \
  "$(inside bounded sh -c 'cat /run/zimmer-nested-runc.log 2>/dev/null | wc -l')"

echo "--- the kernel's own lines for these kills"
bounded_kills="$(kernel_kills "$kernel_from")"
echo "$bounded_kills"
nested_cap="oom_memcg=/system.slice/docker-<id>.scope/zimmer.sessions/sessions/shared/nested-docker,"
expect_more "a container's kill names nested Docker's cgroup" 0 \
  "$(grep -cE "${nested_cap}task_memcg=.*/nested-docker/<id>," <<<"$bounded_kills" || true)"
expect_more "a build step's kill names nested Docker's cgroup" 0 \
  "$(grep -cE "${nested_cap}task_memcg=.*/nested-docker/buildkit/" <<<"$bounded_kills" || true)"
expect "the worker is never a victim" 0 "$(grep -c 'task=ruby' <<<"$bounded_kills" || true)"
echo "--- controllers"
for dir in zimmer.sessions zimmer.sessions/sessions zimmer.sessions/sessions/shared; do
  echo "$dir: $(inside bounded cat "$CGROUPS/$dir/cgroup.subtree_control")"
done

docker rm -f bounded >/dev/null
exit "$((failures > 0))"
