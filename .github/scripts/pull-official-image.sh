#!/usr/bin/env bash
# Puts a Docker official image on this machine under its short name, and fails if no registry
# will serve it.
#
#   usage: pull-official-image.sh <name:tag>      e.g. ruby:3.4.13-slim
#
# Hosted runners pull from Docker Hub anonymously, and that limit is counted per IP address,
# which strangers' jobs share. A refusal says nothing about the commit. So when Docker Hub
# does not serve the image, the same image comes from a public mirror of the official images:
# Amazon's, which Docker publishes to, then Google's cache of Docker Hub. None needs a login.
#
# Any failure moves on to the next registry, whatever its message. When all of them have
# failed it waits and goes round again, and after the last round it exits 1: a job without
# its image has tested nothing and must not pass.
set -uo pipefail

image="${1:?usage: pull-official-image.sh <name:tag>}"
case "$image" in
  */* | *@*) echo "::error::${image} is not an official image's name:tag."; exit 2 ;;
  ?*:?*) ;;
  *) echo "::error::${image} has no tag."; exit 2 ;;
esac

# The waits between rounds, in seconds. The test sets its own.
read -r -a waits <<<"${PULL_WAITS:-20 60}"
registries=(docker.io/library public.ecr.aws/docker/library mirror.gcr.io/library)

for wait in "${waits[@]}" last; do
  for registry in "${registries[@]}"; do
    # The time limit is for a registry that accepts the connection and then stalls.
    if timeout "${PULL_TIMEOUT:-90}" docker pull "${registry}/${image}" &&
      docker tag "${registry}/${image}" "$image"; then
      echo "Image ${image} came from ${registry}"
      exit 0
    fi
    echo "::warning::${registry} did not serve ${image}."
  done
  [ "$wait" = last ] || { echo "No registry served ${image}. Trying again in ${wait}s."; sleep "$wait"; }
done

echo "::error::No registry served ${image}: ${registries[*]}. Nothing that needs it was tested."
exit 1
