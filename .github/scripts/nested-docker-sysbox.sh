#!/usr/bin/env bash
# Proves, under a real sysbox, what bin/nested-docker/runc is for: a nested container start
# no longer makes sysbox-fs open a file on its own filesystem, and the container still gets
# the sysctls Docker asked for.
#
# It counts sysbox-fs's own log line for that trap, which is the step the hang needs
# (docs/operate/nested-docker.md, "A container start can hang sysbox-fs"). So it can say the
# hang's precondition is gone without provoking a hang.
#
# The stock-runc half is the control. It must see the trap, or the other half proves nothing.
#
# Runs on a disposable runner (.github/workflows/nested-docker-sysbox.yml) and needs an image
# tagged `worker`, built from .github/nested-docker/Dockerfile.
set -euo pipefail

PORT_START=/proc/sys/net/ipv4/ip_unprivileged_port_start
IMAGE=busybox
failures=0

traps() { sudo journalctl -u sysbox-fs --no-pager | grep -c 'path under sysbox-fs mount detected' || true; }

# boot <name> <PATH prefix>: a sysbox container whose dockerd has that prefix on its PATH.
boot() {
  docker run -d --init --name "$1" --runtime=sysbox-runc worker \
    sh -c "PATH=\"$2\$PATH\" exec dockerd >/tmp/dockerd.log 2>&1" >/dev/null
  for _ in $(seq 60); do
    if timeout 10 docker exec "$1" docker info >/dev/null 2>&1; then
      docker save "$IMAGE" | timeout 120 docker exec -i "$1" docker load >/dev/null
      return 0
    fi
    sleep 1
  done
  echo "::error::the nested dockerd in '$1' did not come up"
  docker exec "$1" tail -20 /tmp/dockerd.log || true
  exit 1
}

# Connections with a request nobody has answered for ten seconds running. A read from inside
# the container is not a substitute: some still succeed while sysbox-fs is deadlocked.
stuck_connections() {
  local conn stuck=0
  while read -r conn; do
    for _ in $(seq 10); do
      [ "$(sudo cat "$conn" 2>/dev/null || echo 0)" != 0 ] || continue 2
      sleep 1
    done
    stuck=$((stuck + 1))
  done < <(sudo find /sys/fs/fuse/connections -name waiting)
  echo "$stuck"
}

# nested <outer container> <docker arguments...>
nested() { local outer="$1"; shift; timeout 120 docker exec -i "$outer" docker "$@"; }

expect() { # <what> <wanted> <got>
  if [ "$2" = "$3" ]; then
    echo "ok: $1 ($3)"
  else
    echo "::error::$1: wanted '$2', got '$3'"
    failures=$((failures + 1))
  fi
}

docker pull -q "$IMAGE" >/dev/null

echo "--- control: stock runc"
boot control ""
before=$(traps)
control_value=$(nested control run --rm "$IMAGE" cat "$PORT_START")
trapped=$(($(traps) - before))
echo "sysbox-fs trapped ${trapped} open(s) for one container start"
if [ "$trapped" -lt 1 ]; then
  echo "::error::Stock runc no longer triggers the trap, so this check cannot tell whether the"
  echo "::error::wrapper works. If Docker, runc or sysbox changed, bin/nested-docker may be removable."
  failures=$((failures + 1))
fi
docker rm -f control >/dev/null

echo "--- bin/nested-docker/runc"
boot wrapped "/rails/bin/nested-docker:"
before=$(traps)

expect "Docker's default sysctl is the same as with stock runc" "$control_value" \
  "$(nested wrapped run --rm "$IMAGE" cat "$PORT_START")"
expect "a sysctl the user asks for is applied" 777 \
  "$(nested wrapped run --rm --sysctl net.core.somaxconn=777 "$IMAGE" cat /proc/sys/net/core/somaxconn)"
expect "a container on the host network still starts" ok \
  "$(nested wrapped run --rm --network host "$IMAGE" echo ok)"
expect "the container's exit status comes back" 7 \
  "$(nested wrapped run --rm "$IMAGE" sh -c 'exit 7' >/dev/null 2>&1; echo $?)"
# BuildKit sets no sysctls, so this is only a check that builds work through the wrapper.
expect "docker build still works" 0 \
  "$(printf 'FROM %s\nRUN true\n' "$IMAGE" | nested wrapped build -q - >/dev/null; echo $?)"
expect "opens trapped by sysbox-fs over all of the above" 0 "$(($(traps) - before))"
expect "the wrapper logged no fallback" 0 \
  "$(docker exec wrapped sh -c 'cat /run/zimmer-nested-runc.log 2>/dev/null | wc -l')"

# Many starts at once, which is when the hang was likeliest. Bounded, so a hang is a failure
# and not a stuck job.
echo "--- 200 starts, eight at a time, through the wrapper"
burst=0
timeout 600 docker exec wrapped sh -c \
  "seq 200 | xargs -P 8 -I{} docker run --rm $IMAGE true" || burst=$?
expect "the burst finished with every container exiting 0" 0 "$burst"
expect "opens trapped by sysbox-fs, burst included" 0 "$(($(traps) - before))"
expect "sysbox-fs has no stuck requests" 0 "$(stuck_connections)"

docker rm -f wrapped >/dev/null
exit "$((failures > 0))"
