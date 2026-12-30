#!/usr/bin/env bash
# Drives pull-official-image.sh against a stub `docker` whose registries refuse on demand.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Logs each call. A pull is refused while its registry is named in $tmp/refusing; each line
# there is "<registry> <refusals left>", or -1 to refuse for good.
mkdir "$tmp/bin"
cat >"$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_DIR/calls"
[ "$1" = pull ] || exit 0
registry="${2%%/*}"
left="$(sed -n "s/^${registry} //p" "$STUB_DIR/refusing")"
[ "${left:-0}" != 0 ] || exit 0
[ "$left" = -1 ] || sed -i "s/^${registry} .*/${registry} $((left - 1))/" "$STUB_DIR/refusing"
echo "Error response from daemon: toomanyrequests: You have reached your unauthenticated pull rate limit." >&2
exit 1
STUB
chmod +x "$tmp/bin/docker"

failures=0
# check <description> <exit status> <pulls> <last line matches> <image> [refusing line...]
check() {
  local what="$1" want_status="$2" want_pulls="$3" want_last="$4" image="$5" status output pulls
  shift 5
  : >"$tmp/calls"
  printf '%s\n' "$@" >"$tmp/refusing"
  output="$(STUB_DIR="$tmp" PATH="$tmp/bin:$PATH" PULL_WAITS="0 0" "$here/pull-official-image.sh" "$image" 2>&1)"
  status=$?
  pulls="$(grep -c '^pull ' "$tmp/calls")"
  if [ "$status" = "$want_status" ] && [ "$pulls" = "$want_pulls" ] && [[ "${output##*$'\n'}" == *"$want_last"* ]]; then
    echo "ok: $what"
  else
    echo "FAIL: $what (exit $status, $pulls pulls)"
    echo "$output"
    failures=$((failures + 1))
  fi
}

check "Docker Hub serves it, so no mirror is asked" 0 1 "came from docker.io/library" ruby:3
check "a refusal by Docker Hub falls back to a mirror" 0 2 "came from public.ecr.aws/docker/library" ruby:3 "docker.io -1"
grep -qx 'tag public.ecr.aws/docker/library/ruby:3 ruby:3' "$tmp/calls" || { echo "FAIL: the mirror's image was not given its short name"; failures=$((failures + 1)); }
check "the second mirror is used when the first refuses too" 0 3 "came from mirror.gcr.io/library" ruby:3 "docker.io -1" "public.ecr.aws -1"
check "a limit that clears is waited out" 0 4 "came from docker.io/library" ruby:3 "docker.io 1" "public.ecr.aws 1" "mirror.gcr.io 1"
check "every registry refusing is a failure" 1 9 "::error::No registry served ruby:3" ruby:3 "docker.io -1" "public.ecr.aws -1" "mirror.gcr.io -1"
check "an image that is not an official one is refused" 2 0 "not an official image" someone/ruby:3
check "an image with no tag is refused" 2 0 "has no tag" ruby

[ "$failures" = 0 ] || exit 1
echo "PASS"
