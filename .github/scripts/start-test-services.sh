#!/usr/bin/env bash
# Starts the databases a CI job tests against, on free local ports, and writes the variables
# the app reads to $GITHUB_ENV.
#
#   usage: start-test-services.sh postgres [redis]
#
# Not a `services:` block, because that can name only one registry per image.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"

# start <name> <image> <port> <health command> [docker run options...]
start() {
  local name="$1" image="$2" port="$3" health="$4"
  shift 4
  "$here/pull-official-image.sh" "$image"
  docker run -d --pull=never --name "ci-$name" -p "127.0.0.1::$port" \
    --health-cmd "$health" --health-interval 2s --health-timeout 5s --health-retries 25 \
    "$@" "$image" >/dev/null
}

# Prints the local port once the service answers.
port_of() {
  local name="ci-$1" port
  for _ in $(seq 60); do
    if [ "$(docker inspect -f '{{.State.Health.Status}}' "$name")" = healthy ]; then
      port="$(docker port "$name" "$2/tcp" | head -n 1)"
      port="${port##*:}"
      [ -n "$port" ] || break
      echo "$port"
      return
    fi
    sleep 1
  done
  echo "::error::$name did not become healthy with a published port." >&2
  docker logs --tail 40 "$name" >&2
  return 1
}

[ "$#" -gt 0 ] || { echo "usage: start-test-services.sh postgres [redis]" >&2; exit 2; }

for service in "$@"; do
  case "$service" in
    postgres)
      start postgres postgres:16 5432 "pg_isready -h 127.0.0.1" \
        -e POSTGRES_USER=postgres -e POSTGRES_PASSWORD=postgres -e POSTGRES_DB=zimmer_test ;;
    redis) start redis redis:7 6379 "redis-cli ping" ;;
    *) echo "::error::unknown service: $service" >&2; exit 2 ;;
  esac
done

for service in "$@"; do
  case "$service" in
    postgres) port="$(port_of postgres 5432)"; echo "DATABASE_PORT=$port" ;;
    redis) port="$(port_of redis 6379)"; echo "REDIS_URL=redis://localhost:$port" ;;
  esac | tee -a "$GITHUB_ENV"
done
