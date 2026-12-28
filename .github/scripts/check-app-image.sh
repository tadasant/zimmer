#!/usr/bin/env bash
# Runs inside a freshly built app image, as the app's user and without a network, and
# fails unless what sessions depend on is there and starts.
#
#   docker run --rm -i --network none --entrypoint bash IMAGE -s < .github/scripts/check-app-image.sh
set -euo pipefail
cd /rails

[ "$(id -u)" = 1000 ] || { echo "runs as uid $(id -u), not as the app's user" >&2; exit 1; }

# The build ran this as root. Here it is what a session's own user can see.
scripts/assert-path-closed.sh --tree "$BUNDLE_PATH" --tree /rails/bin

for command in claude codex pi uv uvx deno fly gh node npx git docker; do
  printf '%-8s' "$command"
  case "$command" in
    fly) timeout 60 "$command" version ;;
    *) timeout 60 "$command" --version ;;
  esac </dev/null | sed -n 1p
done
bundle exec ruby -e 'require "rails"; puts "rails   #{Rails.version}"'
