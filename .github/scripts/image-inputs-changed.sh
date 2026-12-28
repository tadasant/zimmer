#!/usr/bin/env bash
# Read changed file names on stdin and print `true` if any of them decides whether the
# base image or the app image builds, `false` otherwise.
#
# The app image copies the whole repository, so strictly every file is an input. Listed here
# are the Dockerfiles, everything Dockerfile.base copies, and what Dockerfile runs besides
# the app. test/config/image_build_check_test.rb keeps the list in step with both.
set -euo pipefail

inputs=(
  Dockerfile
  Dockerfile.base
  .dockerignore
  # Copied into the base image.
  Gemfile
  Gemfile.lock
  mcp.json
  bin/preinstall-mcp-packages
  bin/release-cutoff
  bin/install-deno
  bin/install-claude-code
  config/claude_code/
  config/pi-extensions/
  # Run by the app image's build.
  bin/migration-version-guard
  test/support/migration_version_guard.rb
  bin/zimmer-gh
  scripts/assert-docs-excluded.sh
  scripts/assert-extensions-shipped.sh
  scripts/assert-path-closed.sh
  # The check itself.
  .github/workflows/ci.yml
  .github/scripts/image-inputs-changed.sh
  .github/scripts/check-app-image.sh
)

changed=false
while IFS= read -r file; do
  for input in "${inputs[@]}"; do
    case "$input" in
      */) [[ "$file" == "$input"* ]] && changed=true ;;
      *) [[ "$file" == "$input" ]] && changed=true ;;
    esac
  done
done
echo "$changed"
