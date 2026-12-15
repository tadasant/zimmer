#!/usr/bin/env bash
# Make sure the sysbox runtime is installed and enabled on a host, and repair it if not.
#
# WHAT IT FIXES. cloud-init installs sysbox when the droplet is created, but it does so
# best-effort: a failed install there must not abort the rest of the boot script (Tailscale,
# SSH, Caddy all come after it), so cloud-init carries on. It still writes the
# `sysbox-runc` runtime into /etc/docker/daemon.json either way. The result is a box where
# Docker lists `sysbox-runc` as a runtime and every container that asks for it dies with
# `fork/exec /usr/bin/sysbox-runc: no such file or directory`. That is how staging failed
# on 2026-12-12: the download URL cloud-init used had started returning 404, staging is
# destroyed and re-created whenever it sits idle, and the next deploy reached the preflight
# on a fresh droplet with no sysbox on it.
#
# So the deploy converges sysbox instead of trusting the box to have it. On a healthy host
# this is a no-op. On a broken one it installs the pinned .deb (checksum verified before
# anything is installed), makes sure daemon.json carries the runtime and the
# time-namespaces workaround, enables sysbox.service, and restarts Docker. The deploy's
# sysbox preflight still runs after this and still fails the deploy if a sysbox container
# cannot start, so this script does not have to prove that itself.
#
# WHY THE PACKAGE INSTALL WORKS ON A HOST WITH CONTAINERS. A droplet whose cloud-init
# install failed still has containers on it (Caddy, at least). The package's debconf `config`
# script REFUSES to install when containers exist AND daemon.json lacks the `bip` and
# `default-address-pools` keys its postinst would add, because adding them needs a Docker
# restart. So this script writes those two keys first, with the exact values the postinst
# uses (172.20.0.1/16 and 172.25.0.0/16 in /24s). The refusal no longer applies, the
# postinst has nothing left to change, and the box ends in the same state a clean cloud-init
# install leaves once this script restarts Docker itself. A repair only happens when sysbox
# was missing, so no sysbox container can be running to lose.
#
# THE PIN. Version, URL and checksum are one fact and move together. cloud-init.yaml.tftpl
# carries the same three values; test/scripts/converge_sysbox_test.rb fails if the two
# drift apart. The URL is the GitHub release asset itself, not the downloads.nestybox.com
# redirect in front of it: that redirect is what started pointing at a file name the release
# does not have.
#
# PRODUCTION IS NOT THIS PATH. Production's sysbox is provisioned from the private
# companion repo. This script takes a host and is wired into the staging deploy only.
#
# Usage: converge-sysbox.sh <tailnet-host-or-ip>
set -euo pipefail

HOST="${1:?usage: converge-sysbox.sh <tailnet-host-or-ip>}"

# Same options, for the same reasons, as the other converge scripts here: a rebuilt
# droplet has a new host key, and the keepalives bound a silent session.
SSH_OPTS=(
  -o BatchMode=yes
  -o StrictHostKeyChecking=accept-new
  -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR
  -o ConnectTimeout=15
  -o ServerAliveInterval=10
  -o ServerAliveCountMax=3
)

echo "Converging sysbox on ${HOST}"

rc=0
ssh "${SSH_OPTS[@]}" "root@${HOST}" 'sh -s' <<'REMOTE' || rc=$?
set -eu

SYSBOX_VERSION=0.7.2
SYSBOX_URL=https://github.com/nestybox/sysbox/releases/download/v0.7.2/sysbox-ce_0.7.2.linux_amd64.deb
SYSBOX_SHA256=50cde0e1124c2f028792ca66ab6b3949730ec38768dca1ef93d669802275ddd9

runc_bin=/usr/bin/sysbox-runc
daemon_json=/etc/docker/daemon.json

# A droplet this deploy just created may still be running cloud-init, which installs
# packages too. Racing it for the dpkg lock, or "repairing" a sysbox it is about to install,
# helps nobody. Bounded, and not fatal: a cloud-init that finished with errors is exactly
# the case this script exists for.
if command -v cloud-init >/dev/null 2>&1; then
  echo "waiting for cloud-init to finish (up to 15 minutes)"
  wait_rc=0
  timeout 900 cloud-init status --wait >/dev/null 2>&1 || wait_rc=$?
  if [ "$wait_rc" = 124 ]; then
    echo "::warning::cloud-init was still running after 15 minutes; converging anyway."
  fi
  echo "cloud-init: $(cloud-init status 2>&1 | tail -1)"
fi

pkg_status=$(dpkg-query -W -f='${Status}' sysbox-ce 2>/dev/null || true)
repaired=0
# Restarting Docker restarts every container on the host, so only a change Docker has to
# re-read earns it: a package install or a daemon.json edit. A unit that was merely
# stopped is started, nothing more.
restart_docker=0

# `install ok installed`, or `hold ok installed` if someone held it.
case "$pkg_status" in
  *" ok installed") pkg_ok=1 ;;
  *) pkg_ok=0 ;;
esac

if [ "$pkg_ok" = 1 ] && [ -x "$runc_bin" ]; then
  echo "sysbox-ce is installed (${pkg_status}) and ${runc_bin} exists"
  # Reported, not changed: upgrading the package restarts the sysbox daemons, which cuts off
  # every running sysbox container. A rebuilt droplet comes up on the pin.
  installed=$(dpkg-query -W -f='${Version}' sysbox-ce 2>/dev/null || true)
  case "$installed" in
    "$SYSBOX_VERSION" | "$SYSBOX_VERSION"[.-]*) ;;
    *) echo "::warning::This host runs sysbox ${installed:-unknown}; the pin is ${SYSBOX_VERSION}. To move it, rebuild the droplet or follow 'Upgrading sysbox on a running host' in docs/operate/nested-docker.md." ;;
  esac
else
  echo "sysbox is missing or broken: package status '${pkg_status:-not installed}', ${runc_bin} $( [ -e "$runc_bin" ] && echo present || echo absent )"
  echo "installing sysbox-ce ${SYSBOX_VERSION} from ${SYSBOX_URL}"

  export DEBIAN_FRONTEND=noninteractive
  # fuse3 is a hard dependency the package does NOT pull in (it asks for `fuse`, which
  # fuse3 provides). jq is a pre-dependency, rsync a dependency.
  apt-get -o DPkg::Lock::Timeout=600 install -y fuse3 jq rsync

  work=$(mktemp -d)
  # mktemp -d is 0700, and apt reads a local .deb as the unprivileged _apt user.
  chmod 755 "$work"
  trap 'rm -rf "$work"' EXIT
  deb="$work/sysbox-ce.deb"
  curl -fsSL --retry 3 -o "$deb" "$SYSBOX_URL"
  # Verified before anything is installed. A mismatch exits here with nothing changed.
  if ! echo "${SYSBOX_SHA256}  ${deb}" | sha256sum -c - >/dev/null 2>&1; then
    echo "::error::The downloaded sysbox .deb does not match the pinned sha256 ${SYSBOX_SHA256}."
    echo "::error::Refusing to install it. If nestybox re-published the asset, check it and bump the"
    echo "::error::pin here and in infra/terraform/cloud-init.yaml.tftpl together."
    exit 5
  fi

  # Pre-seed the network keys the postinst would add, ONLY where absent, so the package's
  # config script does not refuse because containers exist. `--indent 4` matters: the
  # config script detects the keys with a regex that expects indented lines.
  # The postinst skips a subnet that overlaps one already routed on the host; seeding it
  # blind would make the Docker restart below fail or collide with that network. Refuse
  # instead, with nothing changed yet.
  if ip -4 route show 2>/dev/null | grep -E '^172\.(20|25)\.' | grep -vq 'dev docker0'; then
    echo "::error::172.20.0.0/16 or 172.25.0.0/16 is already routed on this host, so the bip /"
    echo "::error::default-address-pools values sysbox's installer uses would overlap it."
    ip -4 route show | grep -E '^172\.(20|25)\.' || true
    exit 7
  fi
  mkdir -p "$(dirname "$daemon_json")"
  [ -s "$daemon_json" ] || echo '{}' > "$daemon_json"
  jq --indent 4 '
      (if ((.bip // "") == "") then .bip = "172.20.0.1/16" else . end)
    | (if (((."default-address-pools") // []) | length) == 0
         then ."default-address-pools" = [{"base": "172.25.0.0/16", "size": 24}] else . end)
    ' "$daemon_json" > "${daemon_json}.new"
  chmod 0644 "${daemon_json}.new"
  mv "${daemon_json}.new" "$daemon_json"

  apt-get -o DPkg::Lock::Timeout=600 install -y "$deb"
  repaired=1
  restart_docker=1
fi

# The runtime entry and the time-namespaces workaround (nestybox/sysbox#1011: without it no
# sysbox container starts at all). Same filter as cloud-init. Merged, so any other key
# already in the file (the postinst's bip and address pools, for one) is kept.
mkdir -p "$(dirname "$daemon_json")"
[ -s "$daemon_json" ] || echo '{}' > "$daemon_json"
# Checked by meaning, not by text: a host whose file is merely formatted differently must
# not get a Docker restart for it.
if ! jq -e '.runtimes["sysbox-runc"].path == "/usr/bin/sysbox-runc" and .features["time-namespaces"] == false' \
     "$daemon_json" >/dev/null 2>&1; then
  jq --indent 4 '.runtimes |= (. // {}) + {"sysbox-runc": {"path": "/usr/bin/sysbox-runc"}} | .features |= (. // {}) + {"time-namespaces": false}' \
    "$daemon_json" > "${daemon_json}.new"
  chmod 0644 "${daemon_json}.new"
  mv "${daemon_json}.new" "$daemon_json"
  echo "updated ${daemon_json}"
  repaired=1
  restart_docker=1
fi

# Enable the umbrella unit, not sysbox-mgr and sysbox-fs: those two are WantedBy
# sysbox.service, so enabling only them does not survive a reboot. See
# docs/operate/nested-docker.md.
if ! systemctl is-enabled --quiet sysbox.service || ! systemctl is-active --quiet sysbox.service; then
  systemctl daemon-reload
  systemctl enable --now sysbox.service
  echo "enabled and started sysbox.service"
  repaired=1
fi

if [ "$restart_docker" = 1 ]; then
  # Picks up the runtime, the time-namespaces flag and any network change the postinst
  # made but declined to apply. Containers come back per their restart policy.
  systemctl restart docker
  echo "restarted docker"
fi

for unit in sysbox sysbox-mgr sysbox-fs; do
  if ! systemctl is-active --quiet "$unit"; then
    echo "::error::${unit} is not active after the converge."
    exit 6
  fi
done

if [ "$repaired" = 1 ]; then
  echo "result: repaired"
else
  echo "result: already converged"
fi
REMOTE

if [ "$rc" -eq 0 ]; then
  echo "✅ sysbox is installed and running on ${HOST}"
  exit 0
fi

if [ "$rc" -eq 255 ]; then
  echo "::error::Could not complete an SSH session with ${HOST}, so sysbox was not converged."
  echo "::error::This is a reachability problem, not a sysbox one -- the preceding steps reach the"
  echo "::error::same host the same way, so check those first."
else
  echo "::error::Reached ${HOST}, but converging sysbox exited ${rc}. The remote output above says"
  echo "::error::which part failed: the package install, the checksum, daemon.json, or the units."
fi
exit 1
