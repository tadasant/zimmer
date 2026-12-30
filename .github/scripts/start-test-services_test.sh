#!/usr/bin/env bash
# Drives start-test-services.sh against a stub `docker`. A database that did not start must
# fail the step and leave $GITHUB_ENV empty: without a port the app falls back to 5432.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir "$tmp/bin"
cat >"$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
[ "$1" != "$BREAKS" ] || exit 1
case "$1" in
  inspect) [ "$BREAKS" = health ] && echo unhealthy || echo healthy ;;
  port) [ "$BREAKS" = publish ] || echo "127.0.0.1:4${3%/tcp}" ;;
esac
STUB
printf '#!/bin/sh\n' >"$tmp/bin/sleep"
chmod +x "$tmp/bin/docker" "$tmp/bin/sleep"

failures=0
# check <description> <what breaks> <exit status> <expected $GITHUB_ENV>
check() {
  local output status
  : >"$tmp/env"
  output="$(BREAKS="$2" GITHUB_ENV="$tmp/env" PULL_WAITS=0 PATH="$tmp/bin:$PATH" \
    "$here/start-test-services.sh" postgres redis 2>&1)"
  status=$?
  if [ "$status" = "$3" ] && [ "$(cat "$tmp/env")" = "$4" ]; then
    echo "ok: $1"
  else
    echo "FAIL: $1 (exit $status)"
    echo "$output"
    cat "$tmp/env"
    failures=$((failures + 1))
  fi
}

check "both ports are written" nothing 0 $'DATABASE_PORT=45432\nREDIS_URL=redis://localhost:46379'
check "an image no registry serves" pull 1 ""
check "a container that does not start" run 1 ""
check "a database that never becomes healthy" health 1 ""
check "a port that was not published" publish 1 ""

[ "$failures" = 0 ] || exit 1
echo "PASS"
