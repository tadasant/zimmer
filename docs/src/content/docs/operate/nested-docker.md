---
title: Nested Docker for agent sessions
description: How the worker runs its own Docker daemon under sysbox instead of reaching the host's, what it costs, and the workaround it currently depends on.
---

Agent sessions run inside the worker container and want `docker compose` for a per-session
dev stack. The obvious way to give them that — mount the host's Docker socket and add the
container to the host's `docker` group — hands every session **root-equivalent access to
the host**: anything that can talk to that daemon can start a container mounting `/` as
root.

This page describes what Zimmer does instead: the worker runs its **own** Docker daemon,
inside its own user namespace, under the [sysbox](https://github.com/nestybox/sysbox)
runtime.

:::caution[On in staging, off in production]
**Staging deploys with this armed by default** — `config/deploy.staging.yml` resolves
`ZIMMER_NESTED_DOCKER` to `1` unless the deploy environment says otherwise, and the
`Deploy staging` workflow exposes a `nested_docker` checkbox (default on) to turn it off.

**Production still defaults to off**: unset, the worker runs under `runc` as uid 1000
exactly as before. Production is where agent sessions actually run, so it gets the switch
only once staging has carried it — see [Extending it to production](#extending-it-to-production).

In neither case is the host's Docker socket mounted into the worker.
:::

## Why a nested daemon confines and a socket mount does not

Under sysbox the container gets its own user namespace. Container root maps to an
unprivileged host uid:

```
# worker image under sysbox-runc
/proc/self/uid_map:  0  100000  65536     <- container root -> host uid 100000
# the same image under plain runc
/proc/self/uid_map:  0       0  4294967295 <- container root IS host root
```

That mapping is the whole fence. Measured on staging, from a `--privileged` container
started *inside* the nested daemon, bind-mounting `/`:

| attempt | result |
| --- | --- |
| read a host-only sentinel file | `No such file or directory` |
| inspect what `/` resolves to | the worker container's root, not the host's |
| reach `/var/run/docker.sock` on the host | not present |
| read `/proc/1/comm` | the worker's PID 1, not the host's `systemd` |
| `mount /dev/vda1` | device not visible; `mount: permission denied` |
| `modprobe` a kernel module | fails |
| write `/sys/kernel/profiling` | `Permission denied` |

A privileged container inside the nested daemon cannot reach the host. A container started
through a mounted host socket trivially can.

There is a second, quieter benefit: the nested daemon resolves bind-mount sources **inside
the worker**, so `.agent-containers/`'s `..:/app` resolves against the clone as the worker
sees it, and the host accumulates nothing. No `zimmer-dev-*` stacks pile up on the host,
which is most of what `DockerCleanupJob` exists to sweep.

`DockerCleanupJob` itself runs in the worker (GoodJob's `execution_mode` is `:external`), so
its `docker ps`, `docker compose … down` and prunes all act on the inner daemon — the one
place a leaked dev stack can be. Zimmer's own deploy images are in the host daemon, which the
job cannot see; `retain_containers` in `config/deploy.yml` bounds those. When the job cannot
reach a daemon at all — the switch off, or the inner `dockerd` not up — discovery logs a
`WARN` with `docker ps`'s exit status and stderr rather than reporting nothing to reap, so
a reaper that is blind reads differently in the logs from one that found nothing.

## How it is wired

Three pieces that only work together, which is why one variable arms all of them.

**The host** (`infra/terraform/cloud-init.yaml.tftpl`) installs sysbox, registers the
`sysbox-runc` runtime in `/etc/docker/daemon.json`, and sets the workaround flag below.

**The image** (`Dockerfile.base`) carries `docker-ce`, `containerd.io`, `iptables` and
`uidmap` alongside the CLI and compose plugin. That is about **+340 MB**, and it lands on
the single image Kamal ships to *both* roles — `web` carries a daemon it never starts.

**The role** (`config/deploy.*.yml`) runs the worker under the runtime and starts it as
container-root. Both destination files are written the same way: the switch is resolved
once, at the top, into an ERB local, and all three settings read that local — so they
cannot drift apart. The **default** is the only thing that differs, and it is the one
value in the line below:

```erb
<%# top of the file; staging's default is "1", production's is "0" %>
<% nested_docker = ENV.fetch("ZIMMER_NESTED_DOCKER", "1") == "1" %>

<%# under servers.worker.options %>
runtime: <%= nested_docker ? "sysbox-runc" : "runc" %>
user: "<%= nested_docker ? "0:0" : "1000:1000" %>"

<%# further down, under env.clear -- destination-wide, so it reaches web too %>
ZIMMER_NESTED_DOCKER: "<%= nested_docker ? "1" : "0" %>"
```

The three are not adjacent in the file; they are grouped here because they are one
decision. `web` receives the env var (`env.clear` is destination-wide) and ignores it —
the entrypoint's dockerd block sits inside its `id -u = 0` branch, and `web` runs as 1000.

Only `"1"` arms it. Every other value — `"0"`, `""`, a typo — leaves all three disarmed,
and the env var the container receives is normalized to `"0"` rather than passed through,
so it cannot describe a state the runtime is not in.

`test/config/nested_docker_switch_test.rb` renders both destinations at all three switch
states (unset, `0`, `1`) and asserts the three settings are armed together or not at all —
the interesting failure being a config that arms two of them. It reads the **merged**
config (`config/deploy.yml` folded together with the destination file), because that is
what the container actually gets; see
[Where a mount is declared](/operate/deploying/#where-a-mount-is-declared-and-why-that-matters).

`dockerd` needs root *inside* the container, and the image normally runs as uid 1000. So
`bin/docker-entrypoint` starts as container-root, brings up `dockerd --group 1000` (the
group makes the socket usable after the drop), then re-execs itself as 1000 via `setpriv`.
The app never keeps running as root — the clones volume is shared with `web`, which runs as
1000, and root-owned files written there would be unwritable.

The entrypoint **refuses to start** if `ZIMMER_NESTED_DOCKER=1` but the container is not
user-namespaced, rather than silently handing a session real host root:

```
ZIMMER_NESTED_DOCKER=1 but this container is not user-namespaced.
Its root IS host root, so starting dockerd here would hand every agent
session root on the host.
```

**The metadata block.** Because the worker starts as the namespaced root, the entrypoint can also
program its own network namespace. Before it starts `dockerd`, it runs `bin/block-metadata-service`,
which adds a `REJECT` for the droplet's metadata service (`169.254.169.254`) to `OUTPUT`, for the
worker and every session it spawns, and to `DOCKER-USER`, for the nested daemon's containers. Docker
evaluates `DOCKER-USER` before its own forwarding rules and does not flush it, so the rule survives
`dockerd`'s setup. A failure prints a warning to the container log and the worker boots anyway. What
the block does not stop, and the host-side rule that does stop it, are in
[the limitation](/limitations/#agents-run-unsandboxed-on-the-app-host).

### Sysbox is also what makes per-session memory bounds possible

A second thing rides on the container having its own cgroup namespace: `/sys/fs/cgroup` is
**writable** inside it. Under plain runc it is read-only, so the same container cannot create
a cgroup at all.

The entrypoint uses that window, while it is still root, to delegate a subtree to uid 1000 —
`/sys/fs/cgroup/zimmer.sessions`, with the memory controller enabled, the app moved into a
`zimmer.sessions/app` sibling, and a `zimmer.sessions/sessions` pool carrying an aggregate
`memory.max` over every session at once. The app then gives each agent session its own cgroup
inside that pool and its own `memory.max`, so a runaway command exhausts its own budget instead
of the worker container's ([#815](https://github.com/tadasant/zimmer/issues/815)) and a pile-up
of in-budget sessions exhausts the pool rather than the container — which is what put the Rails
worker in the OOM victim pool on 2026-09-05
([#981](https://github.com/tadasant/zimmer/issues/981)). It is the same nesting bargain as
`dockerd`: possible only because the container's root is not the host's.

Like the dockerd block, it is contained in the `id -u = 0` branch, so `web` never runs it — and
unlike the dockerd block it never refuses to start. Every step tolerates failure, because a
guardrail that blocks the boot is a worse outage than the one it prevents. The mechanism is in
[Each session gets its own memory bound](/sessions/spawning/#each-session-gets-its-own-memory-bound).
A worker without nested Docker has no such cgroups; there
[sessions are killed before the worker](/sessions/spawning/#without-session-cgroups-sessions-are-killed-before-the-worker)
instead.

### Nested Docker's memory is capped inside the sessions pool

On 2026-12-23 one session's `docker build`, with several stages running at once, put about 7.6 GB into
the production worker in four minutes. Containers and build steps were charged to the worker
container's own 10 GiB cap, and when that filled the kernel killed the Rails worker, which ended every
running turn ([#1899](https://github.com/tadasant/zimmer/issues/1899)).

They now sit in a cgroup inside the pool that all sessions share:

```
/sys/fs/cgroup
|-- init.scope                      dockerd, containerd
`-- zimmer.sessions
    |-- app                         the Rails worker
    `-- sessions                    memory.max 6g
        |-- boosted
        `-- shared                  max; pool − boost while a boost is held
            |-- session-12398       memory.max 4g
            `-- nested-docker       memory.max 3g, owned by root
                |-- <container id>
                `-- buildkit/<id>   one `docker build` step
```

- **Being in the pool protects the worker.** Sessions, containers and builds together cannot use more
  than 6 GiB, so the worker's 4 GiB margin does not depend on two caps adding up correctly.
- **The cap on `nested-docker` protects the other sessions.** `ZIMMER_NESTED_DOCKER_MEMORY_MAX_MB`,
  3072 in production and 768 on staging. A runaway build is killed there, by itself. An
  `.agent-containers` stack is about 700 MB, so four fit in production. On staging one fits, with little
  room for a test suite or an asset build inside it.
- **It is in `shared`** because a [memory boost](/sessions/spawning/#a-one-off-memory-boost) works by
  capping that tier. Anywhere else in the pool, containers could spend what the boost had reserved.

The entrypoint creates the cgroup before it starts `dockerd`, and passes it as `--cgroup-parent`, which
BuildKit uses for its build steps as well. That option is only a default: `docker run --cgroup-parent`
or a compose file's `cgroup_parent` overrides it. So the `runc` that `dockerd` runs
([`bin/nested-docker/runc`](#what-zimmer-does-about-it)) moves such a container back under the cap,
and logs to `/run/zimmer-nested-runc.log` if it cannot.

**When it fires**, the step or container dies with exit code 137, and the kernel logs a line whose
`oom_memcg` ends in `/zimmer.sessions/sessions/shared/nested-docker`. If the pool fills instead, it ends
in `/zimmer.sessions/sessions`, and the victim can be a session or a container.

**If the cgroup cannot be set up**, the worker boots anyway and its log says `nested Docker has NO
memory bound`.

**CPU follows the same tree.** `runc` turns on every cgroup controller on the way down to a container,
CPU included. From the first nested container on, when the CPUs are full, the Rails worker gets as
large a share as all sessions and containers together, and all nested containers together get the
share of one session.

What it does not cover is in
[Limitations](/limitations/#nested-dockers-memory-cap-is-shared-and-does-not-cover-dockerd-itself).
`.github/scripts/nested-docker-memory.sh` checks all of this under a real sysbox, with the incident's
build as its control.

### The environment has to be dropped too, not just the credentials

`setpriv` changes credentials and nothing else, so whatever `HOME` the container started
with survives the drop untouched. Left to the runtime, `user: "0:0"` would make that `/root`
— mode `0700` and owned by root, which uid 1000 cannot even traverse — and the app would run
as uid 1000 pointed at it. (The image pins `HOME` so it never comes to that; the two layers
are reconciled in [the subsection below](#the-entrypoint-only-covers-what-the-entrypoint-runs).)

That is not cosmetic, and it is not a tidiness problem. It took production down for ten
hours on 2026-08-13:

- **libpq** probes `$HOME/.postgresql/postgresql.crt` on every TLS connection and tolerates
  only `ENOENT`/`ENOTDIR`. `EACCES` is fatal. With `HOME=/root` the worker opened **no
  database connection at all** — no `LISTEN`, no poll, no claim, and no failure recorded
  anywhere, because recording one needs the database too.
- `~/.claude`, `~/.config/gh` and `~/.local` are Kamal volumes mounted under `/home/rails`.
  Pointed at `/root` they are simply not there, so agent sessions lose their CLI auth and
  their persisted Claude install.

So `bin/docker-entrypoint` reads the app user's home directory and name out of
`/etc/passwd` — exporting them as `HOME` and `USER`, with `LOGNAME` following `USER` — and
then **proves the result as the user that will have to live with it**, refusing outright if
uid 1000 cannot traverse and write that directory:

```
Refusing to start: HOME=/home/rails is not writable by uid 1000, which this
entrypoint is about to become.
```

#### The entrypoint only covers what the entrypoint runs

That fixup reaches the app process and its children, and nothing else. Two things in the
container never pass through it:

- **PID 1.** Every role sets `init: true`, so PID 1 is `docker-init`, which *forks* the
  entrypoint rather than exec'ing it. Its environment is the one Docker built from
  `--user`, untouched.
- **Every `docker exec`.** Docker builds an exec's environment from the container's
  config, not from PID 1's descendants. `docker exec -u 1000:1000 <worker> …` — the shape
  an operator debugging a session reaches for — therefore lands on `HOME=/root` at a uid
  that cannot traverse it.

So the image pins it too, with `ENV HOME=/home/rails` in the `Dockerfile`. That makes
`HOME` a property of the app user rather than of the uid the container happens to be
started as, and the two layers cover different halves: the image ENV makes the *container's*
environment right for everything that never runs the entrypoint, and the entrypoint proves
the directory is actually usable and refuses to boot when it is not — which no `ENV` can
check. Losing either reopens a real path to `/root`.

#### `kamal app exec --reuse` runs as root, and skips the entrypoint

`--reuse` is a bare `docker exec` into the running container
(`kamal/commands/app/execution.rb`), so it does **not** run the ENTRYPOINT and it inherits
the container's configured user — which under nested Docker is `user: "0:0"`. Your command
therefore runs as **root**, with none of the entrypoint's normalization applied.

The image `ENV` means it at least gets a working `HOME`, so DB-touching commands no longer
die on `could not open certificate file "/root/.postgresql/postgresql.crt": Permission
denied`. What it does not do is make the command run as uid 1000. Anything that writes under
`~` — `~/.zimmer/clones`, `~/.claude`, `~/.config/gh` — writes **root-owned files into
volumes that `web` and the app read at uid 1000**, and at mode 0600 those are not merely
unwritable, they are unreadable.

So on the worker, prefer plain `kamal app exec` (no `--reuse`): that is a `docker run`
against the image, which runs the entrypoint and drops to uid 1000 properly. It is not free
— `execute_in_new_container` passes the role's option and env args too, so on the worker it
starts a throwaway container under sysbox that boots its own disposable inner `dockerd`
before your command runs. Expect the latency.

Reach for `--reuse` only for read-only inspection, and pass `docker exec -u 1000:1000`
directly if you need the app's identity inside the existing container.

A container that refuses to start is a failed deploy. One that starts and quietly claims
nothing is ten hours of silence — which is exactly what happened, because every check that
existed asked whether the container was *shaped* right, not whether the worker was
*working*. `test/config/docker_entrypoint_privilege_drop_test.rb` runs the real script with
`id`, `getent` and `setpriv` stubbed and asserts on the environment it hands over; it fails
against the entrypoint as it shipped that morning.

#### The entrypoint reclaims what root leaves behind

Advice is not a mechanism, and `docker exec` is not the only root writer: a
`.agent-containers` dev stack runs its `app` service as root and bind-mounts `${HOME}/.claude`
and the clone straight into itself, so it writes root-owned files into the same volumes
without anyone typing `--reuse` at all. That is what actually filled
`~/.claude/projects/-app/` on staging with mode-0600 `root:root` session transcripts —
precisely what transcript polling reads as uid 1000 — and what left 4,442 root-owned
`tmp/cache/bootsnap/` files in a clone that uid 1000 then could not delete.

No process can make *another* root process write as uid 1000. So the entrypoint reclaims the
result instead. While it is still root, before it drops, it sweeps the five volume roots and
hands anything not owned by uid 1000 back to it:

```bash
# in outline -- the real thing batches through a list file and swallows errors
find -H ~/.claude ~/.codex ~/.config/gh ~/.local ~/.zimmer -xdev ! -uid 1000 -print0 \
  | xargs -0r chown -h 1000:1000
```

It fails quietly by design, so the line to grep for in `docker logs` is
`Reclaimed N path(s) not owned by uid 1000`; nothing is logged when a sweep finds nothing.

Once synchronously, so the app never starts on a volume it cannot read, and then every `ZIMMER_RECLAIM_INTERVAL` seconds from a process forked before the privilege drop — which is what lets it keep the root credentials `chown` needs. A one-shot repair would only be undone by the next exec.

The interval defaults to 60 and is read from the container's environment; `0` drops the repeat and keeps the boot sweep, and anything else that is not a positive integer does the same and says so on stderr. No destination passes it today, so changing it means adding it to that destination's `env: clear:` in `config/deploy.*.yml`, the way `ZIMMER_NESTED_DOCKER` is wired.

It is eventually consistent, and the window is real: a file root writes is unreadable to the
app for up to one interval. That is tolerable for what this protects, because the transcripts
Zimmer itself polls are written by the app at uid 1000 and were never the problem — the
damage is done by *other* root writers, whose files nothing is waiting on. It is also cheap:
one sweep of 88,285 inodes on staging is 0.77s wall and 0.58s CPU, about 1% of one core at
the default interval.

The sweep keys on the container's *starting* uid, not on `ZIMMER_NESTED_DOCKER` — so it runs on a worker armed for nested Docker (`user: "0:0"`), and not on `web`, dev, test, CI, or a worker running with nested Docker off, all of which start as uid 1000 and skip the whole block. A rolled-back worker therefore stops healing its volumes, which is worth remembering when reading them.

## The workaround this depends on

`/etc/docker/daemon.json` carries:

```json
{ "features": { "time-namespaces": false } }
```

Docker puts a `time` namespace in every container's OCI spec, and sysbox rejects it —
`OCI runtime create failed: namespace {"time" ""} does not exist`. Without this flag **no
sysbox container starts at all**, including `docker run alpine echo hi`.

Be clear about what it costs while it is in place:

- **It is global.** Every container on the host loses its own time namespace, not just
  sysbox ones. A normal `runc` container shares the host's — verified identical.
- **It is invisible.** Not surfaced in `docker info`. Nothing short of reading
  `daemon.json` reveals it.
- **It is load-bearing.** Remove it and every sysbox container stops starting.

It is inert for Zimmer — nothing here wants per-container clocks — and staging ran hours
with it and zero restarts. It is a workaround for [nestybox/sysbox#1011](https://github.com/nestybox/sysbox/issues/1011),
and removing it is tracked in
[#421](https://github.com/tadasant/zimmer/issues/421).

## Turning it on

For a **new** droplet, cloud-init does the host half. Staging then deploys armed with no
further action; production needs `ZIMMER_NESTED_DOCKER=1` in the deploy environment.

### Staging installs or repairs sysbox on every deploy

cloud-init's sysbox install is best-effort: a failure there does not stop the boot, and it
still writes the `sysbox-runc` runtime into `/etc/docker/daemon.json`. So a droplet can come
up with Docker listing the runtime and `/usr/bin/sysbox-runc` missing, and every sysbox
container then dies with `fork/exec /usr/bin/sysbox-runc: no such file or directory`. That
happened on 2026-12-12: the `downloads.nestybox.com` URL cloud-init fetched had started
redirecting to a release asset name that does not exist, and staging, re-created after an idle
teardown, booted without sysbox.

`Deploy staging` therefore runs `scripts/converge-sysbox.sh` before its preflight, whenever
`nested_docker` is on. It waits for cloud-init to finish, and on a healthy host it changes
nothing. Otherwise it downloads the pinned `.deb` from the GitHub release, verifies its
sha256 before installing anything, installs it, merges the runtime and the `time-namespaces`
flag into `daemon.json`, enables `sysbox.service`, and restarts Docker. The package refuses to
install while containers exist unless `daemon.json` already carries its `bip` and
`default-address-pools` keys, so the script writes those first, with the values the package
itself would write. If either subnet is already routed on the host, it stops before changing
anything. Docker is restarted only when the package was installed or `daemon.json` changed; a
`sysbox.service` that was merely stopped is just started. A checksum mismatch fails the step,
and with it the deploy.

The version, URL and checksum live in both `cloud-init.yaml.tftpl` and the script, and
`test/scripts/converge_sysbox_test.rb` fails if they drift apart. Bump them together.

### What the staging deploy checks for you

`Deploy staging` refuses to deploy onto a droplet that cannot carry it, rather than letting
it present as an app bug. **Before** the cutover it starts a throwaway sysbox container and
reads its `uid_map` — one command that settles all three host requirements at once, since a
non-identity map (`0 100000 65536`) can only happen if the runtime resolved, the
`time-namespaces` flag is in place, and the user namespace is real:

```bash
docker run --rm --runtime=sysbox-runc alpine head -1 /proc/self/uid_map
```

It reads the host uid only from a line shaped like a `uid_map` entry, and refuses the deploy if
there is none. Before 2026-12-12 it took the first line of output, which was ssh's
`Warning: Permanently added ...`, so the check read "Permanently" as the uid and passed on every
deploy. The worker check after the cutover was still real.

**After** the cutover it asserts the properties an agent session actually depends on: the
container's runtime is `sysbox-runc`, its `uid_map` is non-identity, the host socket is
**not** among its mounts, the inner daemon answers `docker version` **as uid 1000** (not
merely as root — uid 1000 is what a session runs as after the privilege drop), and the
container's `HOME` is `/home/rails` and is traversable and writable at uid 1000.

That last one is not padding, and it is worth being precise about what it reads. It takes
`HOME` off PID 1, which is `docker-init` — so it sees the environment Docker derived from
`--user`, *not* the one `bin/docker-entrypoint` exports. That is deliberate: the entrypoint's
own guard already covers the app process and refuses to boot without it, so the useful thing
left to assert is the half nothing else checks — the environment every `docker exec` into the
worker inherits. It fails when the image stops pinning `ENV HOME=/home/rails` and Docker falls
back to deriving `/root` from `user: "0:0"`.

`HOME=/root` reaching the app is how the 2026-08-13 freeze presented, and every
container-shaped check stayed green throughout it.

### The host must not restart sysbox on its own

`apt-daily-upgrade` runs on every droplet. When it upgrades a library `sysbox-fs` or
`sysbox-mgr` links against, `needrestart` decides those units are outdated and runs
`systemctl restart sysbox.service` — and the daemons come back with an **empty container
registry**. Every sysbox container that was already running is orphaned permanently: its
own processes keep running, but `docker exec` into it fails forever with `unsafe procfs
detected`. Recovering one costs a container *recreation*, which an unattended upgrade is in
no position to do. That is the 2026-09-02 double wedge
([#774](https://github.com/tadasant/zimmer/issues/774)) — one host-level event, both hosts,
twelve minutes apart.

The prevention is one `needrestart` snippet that deselects the sysbox units from the
automatic restart set. The upgrade still lands; only the restart is declined.

```perl
# /etc/needrestart/conf.d/99-sysbox.conf
$nrconf{override_rc} = { %{$nrconf{override_rc} // {}}, qr(^sysbox) => 0 };
```

Two details in that one line. It **merges** rather than assigns — a bare assignment parses
fine, still deselects sysbox, and silently drops the 43 stock entries `needrestart.conf`
already put there. Among them is `qr(^docker) => 0`, so the regression is not cosmetic: it
would hand `unattended-upgrades` permission to restart Docker out from under every container
on the host. And the file is `99-` so no later `conf.d` snippet can reassign over it — the
merge sees the stock hash because `needrestart.conf` assigns it ~150 lines before it evals
`conf.d`, not because of the prefix.

Where it comes from depends on the host. Production's sysbox provisioning lives in the
private companion repo and converges the same override on every production deploy. Nothing
in *this* repo provisions sysbox — the staging deploy only preflights it — so staging gets
its own convergence point, `Keep needrestart from restarting sysbox (converge)`, which runs
`scripts/install-needrestart-sysbox-dropin.sh` before the preflight and before the cutover
([#775](https://github.com/tadasant/zimmer/issues/775)). It stages the snippet under a name
that is not `*.conf`, **asserts against the staged copy, and only then moves it into place** —
needrestart `die`s on a file it cannot parse and it is `unattended-upgrades` that carries the
error, so a bad snippet aborts every upgrade run on the box until someone removes it. That is
strictly worse than the exposure it was meant to close, which is why it must never be
published in the first place. Three things get asserted: that the file compiles; that it
deselects a real sysbox unit name while leaving a pre-existing entry intact (a seeded
stand-in, not the host's own `needrestart.conf`, which the assertion never reads); and that
`needrestart.conf` still evals `conf.d` at all — the last one because a needrestart upgrade
that dropped the snippet mechanism would leave the file inert with nothing to say so.

`test/scripts/install_needrestart_sysbox_dropin_test.rb` drives the whole thing against a
stubbed `ssh` and a throwaway root, including all three sabotage cases. That test is the only
coverage the remote half has: `shellcheck` and `bash -n` do not descend into a heredoc body.

The step is a **converge**, not a one-off, for the same reason the watchdog is: cloud-init
runs only at first boot and Terraform provisions the droplet with
`ignore_changes = [user_data]`, so nothing written there reaches a host that already exists.
It is also unconditional rather than gated on `nested_docker` — the host has sysbox either
way, and a deploy that disarms the runtime should not also strip the box's protection from
the next unattended upgrade.

### Extending it to production

The mechanism is identical and already written — production's config resolves the same
switch, and its role, image and entrypoint are the same ones staging uses.

One prerequisite is **already in place**: production's worker carries `memory: 10g`, so
cgroup OOM is the containment path before the runtime is ever armed. That ordering is not
cosmetic. Arming sysbox without a cap makes a runaway allocation a *global* OOM that takes
sshd and Caddy with it; adding a cap makes the kill land in one cgroup instead. The
detection and bounded recovery for a worker wedged by that kill landed separately
([#513](https://github.com/tadasant/zimmer/pull/513)).

What production still needs:

1. **The host half.** `infra/terraform/cloud-init.yaml.tftpl` covers a *new* droplet. A
   live production droplet predates it, so sysbox has to be applied out of band by the
   by-hand route below — and `ignore_changes = [user_data]` means editing the template will
   not touch a running box.
2. **The switch.** `ZIMMER_NESTED_DOCKER=1` in production's deploy environment, plus the
   preflight and post-deploy assertions that `Deploy staging` carries, ported to
   production's deploy workflow.
3. **A bound on how many sessions may hold a dev stack at once.** This is load-bearing
   because the droplet is not being resized. Measured on staging: one `.agent-containers`
   stack sits around 700 MB anon and fits; a *second* concurrent stack produced a cgroup
   OOM kill at `anon-rss:1244540kB`. Production runs eight `agents` scheduler threads
   (`GOOD_JOB_AGENTS_THREADS`). More sessions remain durable queued jobs and start as one
   of those eight slots becomes free.

   That number was 12 from 2026-09-05 to 2026-09-20. Since
   [#981](https://github.com/tadasant/zimmer/issues/981) the session cgroups sit in a
   `sessions` pool with its own `memory.max` and the Rails worker sits in an `app` sibling
   *outside* it, so the pool decides *who* the kernel kills when the sum is reached — one
   session, not the worker that runs all of them. That is what let the number move up on the
   memory side; what moved it back is CPU — twelve Claude Code processes on eight vCPUs ran the
   droplet at 2.9× its cores and starved every other lane
   ([#329](https://github.com/tadasant/zimmer/issues/329)).

   The dev stacks are in that pool too, under a cap of their own: see
   [Nested Docker's memory is capped inside the sessions pool](#nested-dockers-memory-is-capped-inside-the-sessions-pool).
   So eight sessions that each hold a stack compete for 3 GiB, and past that a container is killed
   rather than the worker. The staging measurement above — one stack ≈ 700 MB, a second concurrent
   stack OOM-killing — was taken against staging's 2g cap, before this one existed.

Do it as its own change, after staging has run on it. The blast radius is not comparable:
production is where agent sessions actually execute, and the failure mode of arming the
runtime without a working user namespace is that every session gets root on the host.

### Installing sysbox on an existing droplet

On **staging** you do not need this: the deploy's converge step (above) installs or repairs
sysbox itself. The by-hand route below is for any other host.

For an **existing** droplet, cloud-init will not help: `main.tf` sets
`ignore_changes = [user_data]`, so the template renders once at first boot and editing it
never touches a running box. The install has to be applied out of band — and the package's
installer refuses to run while any container exists and `daemon.json` lacks its network keys, demanding
`docker rm $(docker ps -a -q) -f`, which on a live host means a full teardown.

The by-hand route avoids that. It registers the runtime without the postinst's network
step, and needs only a daemon restart, which running containers survive:

```bash
apt-get install -y jq fuse3 rsync                 # fuse3 is required and NOT pulled in
curl -fsSL -o /tmp/sysbox.deb \
  https://github.com/nestybox/sysbox/releases/download/v0.7.2/sysbox-ce_0.7.2.linux_amd64.deb
echo "50cde0e1124c2f028792ca66ab6b3949730ec38768dca1ef93d669802275ddd9  /tmp/sysbox.deb" | sha256sum -c -
dpkg --unpack /tmp/sysbox.deb                     # unpack only; skip the postinst
useradd -s /bin/false sysbox 2>/dev/null || true
jq --indent 4 '.runtimes |= (. // {}) + {"sysbox-runc":{"path":"/usr/bin/sysbox-runc"}}
            | .features |= (. // {}) + {"time-namespaces": false}' \
  /etc/docker/daemon.json > /tmp/dj && install -m0644 /tmp/dj /etc/docker/daemon.json
systemctl daemon-reload && systemctl enable --now sysbox.service
systemctl restart docker                          # containers restart per their policy
```

**Enable `sysbox.service`, not `sysbox-mgr` and `sysbox-fs`.** The two daemon units are
`WantedBy=sysbox.service`, so enabling them only symlinks them under
`sysbox.service.wants/`, which nothing at boot reads; the umbrella unit is the one carrying
`WantedBy=multi-user.target` and `Before=docker.service`, and it `BindsTo` the other two, so
enabling it starts all three in the order `--restart` policies need. Enable only the daemons
and the runtime works now but is gone after the next reboot, with the worker still asking for
`runtime: sysbox-runc`.

Verify before deploying anything onto it:

```bash
systemctl is-enabled sysbox.service                                 # expect: enabled
docker info --format '{{range $k,$v := .Runtimes}}{{$k}} {{end}}'   # expect sysbox-runc
docker run --rm --runtime=sysbox-runc alpine echo ok                # expect: ok
```

`is-enabled` is the check that survives a reboot: `active` on the daemons proves only that
someone started them by hand. If that last command fails with the `time` namespace error,
the flag did not land.

### Upgrading sysbox on a running host

Installing a newer `.deb` over an older one restarts `sysbox-mgr` and `sysbox-fs`, and the installer
does not stop you doing it under a running worker. The new daemons do not know the containers that were
already running, so the worker is left up and broken. Stop the sysbox containers first; stopping the
worker interrupts every agent turn on it.

The installer also refuses to run while `docker ps -a` lists any container, stopped ones included,
unless `daemon.json` already has `bip` and `default-address-pools`. A host set up by the by-hand route
above does not have them. Check before stopping anything, and add them the way
`scripts/converge-sysbox.sh` does, with `jq --indent 4`, if either is missing:

```bash
jq '.bip, ."default-address-pools"' /etc/docker/daemon.json   # neither may be null
docker stop <worker>                              # and any other sysbox container
apt-get install -y /tmp/sysbox.deb                # the pinned release, checksum verified as above
systemctl is-active sysbox sysbox-mgr sysbox-fs   # expect: active, three times
docker start <worker>
```

If `sysbox-fs` is not active, run `systemctl restart sysbox`: it can time out on its first start
([nestybox/sysbox#1047](https://github.com/nestybox/sysbox/issues/1047)), and `apt-get` still reports
success.

### Then check the worker *works*, not that it exists

Those checks say the host can start a sysbox container. They say nothing about whether the
worker inside one is doing its job, and that distinction is the whole lesson of 2026-08-13:
the deploy went green on four assertions about the container's shape while the queue sat
frozen for ten hours. Before trusting a nested-Docker deploy, watch a job go all the way
through:

```bash
# from the worker container -- run it there specifically, because the point is to ask the
# question from the process whose database access is in doubt
bin/rails runner 'GoodJob::Job.where("created_at > ?", 5.minutes.ago).where.not(finished_at: nil).count'
```

Read both outcomes as failures. **Zero** finished jobs against a non-empty queue means the
worker is up and not working. And the command **raising** — `ActiveRecord::ConnectionNotEstablished`
is what it did during this outage — is not a broken check, it *is* the symptom: the worker
container cannot reach the database, so nothing it hosts can either.

The same reading applies to an empty `good_job_processes` table. A worker that cannot reach
the database cannot register itself, which is why "no tracked processes" and "everything
looks healthy" showed up together for ten hours.

## A container start can hang sysbox-fs

One `sysbox-fs` process on the host serves the emulated parts of `/proc` and `/sys` to **every**
sysbox container: the worker, its agent processes, and the nested containers they start. If it
deadlocks, all of them wait in the kernel, unkillable. New `docker` commands hang, and so does
every new agent turn, because an agent process reads those files as it starts. Nothing fails, so
nothing retries.

Docker sets `net.ipv4.ip_unprivileged_port_start=0` on each container that gets its own network
namespace, and current `runc` writes it with `openat2(2)`. sysbox intercepts that call: `sysbox-fs`
has a helper open the file, receives the descriptor, and passes it on. For that moment it holds an
open file on the filesystem it is itself serving. If it starts another helper in the same moment, the
new process inherits that file, and closing it waits for an answer from `sysbox-fs`, which can be
waiting for the new process. Containers starting at the same time make the overlap likely.

Upstream has two reports of it. [#998](https://github.com/nestybox/sysbox/issues/998) is the closer
match for the hang the soak below reproduced, and is fixed in 0.7.1.
[#1018](https://github.com/nestybox/sysbox/issues/1018) has been reported on 0.7.1 too, and its fix, [sysbox-fs#144](https://github.com/nestybox/sysbox-fs/pull/144), is not
merged.

A soak on disposable runners (kernel 6.8, 40 minutes each, three runners per row) showed what each half
of the fix does:

| sysbox | nested `runc` | Result |
| --- | --- | --- |
| 0.7.0 | stock | hung on all three, within 60 starts |
| 0.7.0 | wrapper | no hang in about 44,000 starts |
| 0.7.2 | stock | no hang in about 37,000 starts |
| 0.7.2 | wrapper | no hang in about 30,000 starts |

### What Zimmer does about it

**The worker's nested `dockerd` runs `bin/nested-docker/runc` instead of `runc`.** The entrypoint puts
that directory first on `dockerd`'s `PATH`, so everything `dockerd` starts goes through it. It moves a container's `net.*` sysctls out of the OCI config and into a `createRuntime` hook, which
writes them with a plain `open(2)` that sysbox does not intercept. The container gets the same values,
and `sysbox-fs` never holds the descriptor. If the config cannot be rewritten, the wrapper
appends the reason to `/run/zimmer-nested-runc.log` in the worker and runs `runc` unchanged. A hook that
fails to write a value fails that container's start, as `runc` would.

This ships in the image, so it protects a host whose sysbox has not been upgraded yet. On an upgraded
host it is there for #1018, which starts from the same step. Once a release has that fix, the wrapper
can go.

**The sysbox pin is 0.7.2.** That brings the fixes for #998 and
[#1002](https://github.com/nestybox/sysbox/issues/1002), another deadlock the wrapper does not address;
stops one stuck mount from stalling every other container; and carries security fixes. It also fixes
[#1046](https://github.com/nestybox/sysbox/issues/1046): on 0.7.0, busy container starts can make
`sysbox-fs` drop its listener, after which `mount` and `chown` fail with `function not implemented`
across the worker until it is recreated. The wrapper does not prevent that one.

The pin reaches a droplet when it is built. `scripts/converge-sysbox.sh` warns when an existing host
runs a different version and does not upgrade it; see
[Upgrading sysbox on a running host](#upgrading-sysbox-on-a-running-host).

`.github/workflows/nested-docker-sysbox.yml` checks the wrapper under the pinned sysbox on a
disposable runner. It counts the opens `sysbox-fs` intercepts: at least one for a container started
with stock `runc`, none with the wrapper. It then starts 200 containers through the wrapper, eight at a
time, and checks that they all finish and leave no request stuck in `sysbox-fs`. The same workflow checks
[the memory cap](#nested-dockers-memory-is-capped-inside-the-sessions-pool). It runs when these files change, and weekly, because a Docker
or runc release can change the behaviour too.

### What it does not cover

The worker and its nested containers still share one `sysbox-fs`, so any other fault in it still
reaches both. These still go through the interception:

- a sysctl outside `net.*`, or one spelled with slashes (`net/ipv4/…`);
- a container runtime *inside* a nested container, such as kind or Docker-in-Docker, which runs its
  own `runc`;
- any other program that opens a file under `/proc/sys` with `openat2`.

Taking the shared fault away altogether means nested Docker on a different kernel from the agents, a
second VM for example. See [What was ruled out](#what-was-ruled-out) for why a second container is not
enough.

### Recovering a hung sysbox-fs

Every way of clearing this ends every live session on the worker. `zimmer-worker-watchdog`
[reports it](#when-sysbox-fs-stops-answering) on any host, and clears it only on a host that opted in.

#### Letting the watchdog do it

Off by default, on every host. Turn it on where the watchdog is installed, by declaring both settings:

```bash
ZIMMER_WATCHDOG_RECOVER=0 ZIMMER_WATCHDOG_FS_RECOVER=1 \
  bash scripts/install-worker-watchdog.sh <host>
```

`ZIMMER_WATCHDOG_RECOVER` is the separate switch for [a wedged worker](#when-the-worker-wedges). The
installer wants both because it then manages the whole settings file. A deploy that declares only that
one sets this to `0`, so an edit made on the host does not survive.

The trade is a hang of usually six to ten minutes that ends every live session, against one that lasts
until somebody with root on the host turns up. During the hang no new turn can start anyway. Turns
already running can carry on, and those are what a recovery costs. An interrupted turn resumes the way
it does after a deploy.

**When it acts.** A busy `sysbox-fs` also has blocked threads and waiting requests whenever you look, so
all of these have to hold:

| Check | What it rules out |
| --- | --- |
| The probe, or the `runc` of a `docker exec`, has been blocked on three checks in a row | A moment of slowness |
| One thread has been blocked on the *same* read for `ZIMMER_WATCHDOG_FS_RECOVER_AFTER` (300s). Its context-switch counts have not moved, so it has not run in between | A slow `sysbox-fs`, where each look finds a thread blocked, but on a different read |
| The worker's own `sysbox-fs` connection has requests waiting on each of 15 readings over half a minute | A connection that drains |
| No other FUSE connection on the host is stuck the same way | A session's own broken FUSE mount |
| A *new* read of the files an agent starts with gets no answer either | One stuck file, or one nested container stuck while starting. Agents can still start, so this is paged and left alone |
| The worker is the only one running, and the only container under sysbox | A deploy partway through; breaking somebody else's container |
| No recovery started in the last `ZIMMER_WATCHDOG_FS_RECOVER_COOLDOWN` (6 hours) | A hang that keeps coming back ending everyone's sessions over and over |

If any fails, nothing is changed. The first refusal for a hang is paged with its reason, and the checks
run again every minute.

**What it does.** The order is the safety property. Restarting `sysbox-fs` while a process is still
blocked in it leaves that process blocked until the host reboots. Restarting sysbox while the worker is
still up breaks the owners of the files in its writable layer, because sysbox gives those back as a
container stops.

| Step | If it fails, it stops with |
| --- | --- |
| 1. Abort the worker's FUSE connection, then wait up to a minute until nothing on the host is blocked on FUSE | the worker running with dead `/proc` files. Sysbox is not restarted. This is the case that needs a reboot |
| 2. `docker stop` the worker, and look again for anything blocked | the worker running with dead `/proc` files. `sysbox-fs`'s socket is removed and hung `docker exec`s are killed first, because a daemon that answers nothing would hold up the stop too |
| 3. `systemctl restart sysbox`, and check that `sysbox-fs` is a new process | the worker stopped |
| 4. `docker start` the worker, and read from `sysbox-fs` inside it | the worker stopped, or running and still not answered |

A marker in `/var/lib/zimmer-worker-watchdog` is written before step 1. While it exists, each run of the
watchdog carries on from where the last one stopped, including after a reboot. Switching recovery off
does not abandon one that has begun, because it may have left the worker stopped. If a deploy has
replaced the worker meanwhile, the old one is left stopped and the new one is watched instead.

You get a page when the hang is confirmed, saying a recovery is coming, and another when it finishes or
stops. The second lists the steps. If the worker is down, its title says so.

#### Doing it by hand

This needs root on the host. The host's kernel log has `blocked for more than 122 seconds` for
`sysbox-fs` and `runc` in `fuse_flush`; `docker exec` into the worker may still work. Find the worker's
connection. It is the number after `0:` on the `sysboxfs` lines, and its `waiting` count stays above zero:

```bash
grep sysboxfs /proc/$(docker inspect -f '{{.State.Pid}}' <worker>)/mountinfo
grep -H . /sys/fs/fuse/connections/*/waiting
```

Then, in this order:

```bash
echo 1 > /sys/fs/fuse/connections/<id>/abort   # 1. fails the stuck requests; the processes are released
rm -f /run/sysbox/sysfs.sock                   #    or a silent daemon holds up the next step,
pkill -9 -f "[s]ysbox-runc .* exec .*<full id>" #   and so does each docker exec that hung
docker stop <worker>                           # 2. its emulated /proc files are dead from here on

# The worker must be stopped, and this must print nothing. Otherwise do not go on: reboot the host.
grep -sHE '^(request_wait_answer|_*fuse_)' /proc/[0-9]*/task/*/wchan | grep -v fuse_dev_

systemctl restart sysbox                       # 3.
docker start <worker>                          # 4.
```

## When the worker wedges

A `memory:` cap makes cgroup OOM the *designed* containment path: a runaway allocation is
killed inside the worker's cgroup instead of becoming a global out-of-memory event that
takes sshd and the proxy with it. Under plain `runc` that path terminates cleanly — the
container exits and `unless-stopped` restarts it.

Under `sysbox-runc` it can end somewhere else
([#502](https://github.com/tadasant/zimmer/issues/502)). The kill empties the container of
every process, but the container never *exits*, so:

```
Status=running   Running=true   Restarts=0   OOMKilled=true
```

`docker ps` says `Up`. The restart policy never fires. Every check that reads container
state passes. And every `docker exec` into it fails:

```
OCI runtime exec failed: exec failed: container_linux.go:439:
starting container process caused: process_linux.go:119:
executing setns process caused: exit status 1
```

That combination is the whole problem: the worker keeps its slot, reports healthy, and
runs no jobs and no agent sessions. Nothing about its shape says so.

The combination is also *shared*. A container that reports `running` while `docker exec`
fails is the signature the watchdog triggers on, and more than one thing produces it — the
OOM above, a `docker pause`, and at least one condition that is neither. On 2026-09-02 both
hosts wedged twelve minutes apart with `OOMKilled=false`, `oom_kill=0`, five live processes
in the cgroup, and an identical `unsafe procfs detected: openat2 … operation not permitted`
from exec, on hosts whose memory limits differ 5x
([#774](https://github.com/tadasant/zimmer/issues/774)). So the signature says the worker is
unreachable by `exec`. It does not say why, and it does not say what that cost.

That particular cause — `needrestart` restarting the sysbox daemons out from under running
containers after a library upgrade — is prevented rather than recovered from; see
[The host must not restart sysbox on its own](#the-host-must-not-restart-sysbox-on-its-own).

### What watches for it

`zimmer-worker-watchdog`, a systemd timer on the host. It does not read container state —
it runs a real `docker exec` every 60 seconds, because exec is the operation that actually
breaks. Three consecutive failures against a container Docker still reports as `running`
is the signature.

It lives on the host, not in the app, because the app cannot watch this: Zimmer's cron runs
on GoodJob **in the worker**, so a job that watches the worker is a job that dies with it.
The alert is delivered the other way round, through the *web* container
(`bin/rails zimmer:worker_wedge_alert`, see `app/services/worker_wedge_alert.rb`), which
shares the image and the Slack credentials and is untouched by the worker's cgroup. So
detection needs no Rails and delivery needs no secret on the host.

| Where | What |
| --- | --- |
| `scripts/worker-watchdog.sh` | the probe, installed as `/usr/local/sbin/zimmer-worker-watchdog` |
| `scripts/install-worker-watchdog.sh <host>` | the converge installer (unit + timer), run by `Deploy staging` |
| `/etc/default/zimmer-worker-watchdog` | per-host settings; `ZIMMER_WATCHDOG_RECOVER=0` turns this recovery off, and `ZIMMER_WATCHDOG_FS_RECOVER=1` turns on [the one for a hung sysbox-fs](#letting-the-watchdog-do-it) |
| `/var/lib/zimmer-worker-watchdog/incidents/` | one JSON record per incident, for forensics |
| `journalctl -u zimmer-worker-watchdog` | every probe, healthy or not |

Production's deploy lives in the private companion repo and reaches its droplet differently.
The installer takes what that path needs — `ZIMMER_WATCHDOG_SSH_EXTRA="-F <config>"` to reach
the host, and `ZIMMER_WATCHDOG_RECOVER` to declare whether recovery is armed — so it converges
the same script rather than reimplementing it, on every production deploy. A change to the script
reaches production with the next one. Both variables are inert when unset. See
[Calling it from a deploy that is not this one](/operate/deploying/#calling-it-from-a-deploy-that-is-not-this-one).

### What the page may claim

The alert is written from the payload's evidence, not from the shape that triggered it. Three
sentences branch — the cause, the impact, and the "this one is not over" trailer, which takes
its wording from the census rather than from the recovery outcome — and each says "unknown"
rather than guessing when its evidence is missing or unread:

| Sentence | Read from | Says |
| --- | --- | --- |
| The cause | the cgroup's `oom_kill` counter, `State.OOMKilled` | "the cgroup-OOM wedge from #502" when either records a kill; "not #502, cause unknown" when the counter was read and is 0; "unknown" when it could not be read |
| The impact | `cgroup.workload_process_count`, `cgroup.census_known` | "running no jobs and no agent sessions" only when the census ran and came back empty; with live processes, that N are alive and impact is unverified; "unknown" when the census could not be taken |

Two asymmetries in there are load-bearing. `OOMKilled` is set when the container's *init*
process is the one killed, and #502's kill lands on a child inside the cgroup — so
`OOMKilled=false` on its own rules nothing out, and only the counter can say no OOM happened.
And a count of zero is what both an empty container and a failed walk produce, so calling the
container empty takes `census_known`, the flag the recovery gate reads for the same reason. A
counter or a census that was never read is reported as `unread` / `census unavailable` in the
evidence block rather than as the zero it defaulted to.

`docker exec` failing is why the impact sentence reads the way it does. Exec sets up a *new*
process in the container's namespaces, so its failure is a statement about starting processes,
not about the ones already running. The census is the only thing in the payload that speaks to
impact.

Printing those sentences unconditionally is how two pages in 2026 asserted an OOM that had not
happened and an idle worker whose queue never stalled, and recommended a destructive remedy on
the strength of it.

### What it will and will not do on its own

Recovery is gated on a census of the container's cgroup — **recursively**, because under
nested Docker the inner dockerd and its containers live in child cgroups, and a
non-recursive read would call a busy container empty. If any process other than the
`init: true` shim is alive in there, the watchdog alerts and touches nothing. Zero live
workload means nothing can be lost by killing the container, which is what makes the
automation safe rather than clever.

It re-checks before every destructive step, not just at the start. The container id
survives a restart, so the cgroup and the containerd task directory are the *same* paths a
restarted container uses — and Docker's restart policy can bring the worker back inside the
poll interval. A stale census would then authorise killing a live worker and report success.

When it does act, it walks the first rungs of the ladder below and stops before the last
one. `docker rm` plus a redeploy is deliberately manual: nothing on the host can recreate
the container, so a misfire there would replace a wedged worker with no worker at all.

A worker that ends up gone rather than merely wedged keeps paging. `docker ps` stops listing
an absent container, so the probe would otherwise fall silent and the single page already
sent would be the only signal a permanently dead worker ever produced — and nothing else in
Zimmer notices, because every cron job runs in the worker. Once a wedge has been reported,
the watchdog keeps repeating "no worker is running" on the same throttle until a healthy one
appears.

### The manual ladder

Nothing below the rung that works, works. This is the sequence that recovered staging on
2026-08-16:

```bash
w=$(docker ps --filter name=zimmer-worker --format '{{.ID}}' | head -1)
full=$(docker inspect -f '{{.Id}}' "$w")

# 1. docker restart / kill / rm -f  ->  all fail:
#    "tried to kill container, but did not receive an exit event"

# 2. kill the containerd shim. This is what actually moves it to `exited`.
pkill -9 -f "containerd-shim.*${full}"

# 3. the init: true shim is reparented to PID 1 rather than reaped -- kill it too
#    (find it in the container's cgroup: /sys/fs/cgroup/system.slice/docker-<id>.scope)

# 4. docker start  ->  "mkdir /run/containerd/io.containerd.runtime.v2.task/moby/<id>:
#    file exists"
rm -rf "/run/containerd/io.containerd.runtime.v2.task/moby/${full}"

# 5. docker start  ->  "failed to register with sysbox-mgr: redundant container
#    registration". The container id is burned; only a NEW one gets past this.

# 6. docker rm "$w", then re-run the deploy.
```

**Do not restart `sysbox-fs` to clear a stuck registration.** Any process blocked in it is
*permanently* orphaned: on staging that left 19 processes in `D` state (`runc:[…]` in
`fuse_flush`) which inflate load average and clear only on reboot.

Before reaching for any of it, confirm the shape rather than assuming it. `dmesg -T | grep
oom-kill` names both the scope and the victim, and the two cases read differently: a
`uid=1000` kill in the scope root is a plain-`runc` worker, which recovers on its own; the
sysbox wedge carries the uid-shifted `uid=101000` and `task_memcg=.../init.scope`.

## When sysbox-fs stops answering

sysbox-fs is the host daemon that serves `/proc/sys`, `/proc/uptime`, `/proc/swaps` and parts of
`/sys` to the worker container, over FUSE. If it stops answering, a process that reads one of those
files blocks until it does. An agent CLI reads some of them while starting, so every new agent
process hangs with no output. Nothing about the container looks wrong: it is running, `docker exec`
works, jobs that do not read those files keep finishing, and the worker's heartbeat is fresh. On
2026-12-15 that lasted five hours.
[A container start can hang sysbox-fs](#a-container-start-can-hang-sysbox-fs) has the cause and what
prevents it. One upstream report of it has no released fix, so detecting it matters whatever version is
pinned.

After its `docker exec` check passes, `zimmer-worker-watchdog` asks this second question, from the
host and without reading a sysbox-fs file itself:

| Evidence | How it is gathered |
| --- | --- |
| The probe | `docker exec` starts a shell named `zimmer-fsprobe` that reads files from each sysbox-fs mount. No answer within `ZIMMER_WATCHDOG_PROBE_TIMEOUT` (20s) counts |
| Waiting processes | any process in the worker's cgroup with a thread blocked in the kernel's FUSE client on two checks in a row, waiting either for a reply or for an inode lock another blocked thread holds. Two or more count, even when the probe was answered, because the daemon can hang on one file and answer for the rest |

Three checks in a row with either kind of evidence send a page titled "sysbox-fs is not answering in
the worker", two to three minutes after the hang starts, or about a minute later when only waiting
processes show it. It repeats hourly while the condition lasts.

If the daemon answers nothing at all, `docker exec` itself blocks, in the `runc` that enters the
container. An exec that times out with a `runc` process blocked on FUSE is reported as this, not as the
wedge above, and no further exec is started while that process is still there.

A read blocked in FUSE can ignore SIGKILL, so a hung probe cannot be cleaned up. The watchdog looks
for the previous one before starting another, and while it is still there counts that as the failure.
There is never more than one stuck probe per container, and it exits when its read returns. If the
container's processes cannot be listed, the check is skipped and the journal says so.

By default the watchdog restarts nothing here, whatever `ZIMMER_WATCHDOG_RECOVER` says, and the ladder
above does not apply. The container is not wedged, and ending a session does not release its blocked
processes. Do not restart `sysbox-fs` on its own either: as above, that orphans whatever is blocked in
it until the host reboots. [Recovering a hung sysbox-fs](#recovering-a-hung-sysbox-fs) is what clears
it, by hand or, on a host that opted in, by the watchdog. It ends every live session, so whether a
machine may decide that is the operator's choice.

`scripts/worker-watchdog-fuse_test.py` checks the kernel side of this against a real FUSE mount that
stops answering. It needs root on a throwaway machine, so the `watchdog-fuse-hang` CI job runs it.
Never run it on a worker.
`.github/scripts/sysboxfs-recovery.sh` checks the recovery under a real sysbox, Docker and systemd, in the
`nested-docker-sysbox.yml` workflow. It covers a stopped `sysbox-fs`, a slow one and a busy one, on hosts that did and
did not opt in, and a recovery killed while the worker is down.

## Kernel requirements

Sysbox needs either shiftfs or ID-mapped mounts. DigitalOcean's Ubuntu image ships the
generic kernel with no shiftfs, so ID-mapped mounts are what we rely on. `sysbox-mgr`
reports what it found at startup:

```
Shiftfs-on-overlayfs works properly: no
ID-mapped mounts supported by kernel: yes
Overlayfs on ID-mapped mounts supported by kernel: yes
```

Both `yes` lines are required. Ubuntu 24.04 / kernel 6.8 satisfies them.

## What was ruled out

**A socket proxy.** `docker compose up` *is* `POST /containers/create`, and
`tecnativa/docker-socket-proxy` filters by URL path and method without inspecting request
bodies — so it cannot separate a benign create from one with `Binds: ["/:/host"]` and
`Privileged: true`. Useful for read-mostly access; useless as a fence for this.

**A second sysbox container for the nested daemon.** It would keep a *Docker* failure away from the
agents, and does nothing for a `sysbox-fs` one: that process is per host, so a hang in it stops every
sysbox container, whichever one caused it.

**Moving the agents to plain `runc` and only the daemon to sysbox.** This would take the agents off
`sysbox-fs`. It also takes away the user namespace that makes the worker's root harmless, which
per-session uids and the per-session memory bounds both depend on.

**Starting agents without reading `sysbox-fs` files.** sysbox mounts them over `/proc` and `/sys` for
the whole container and does not let the container unmount them, and the agent CLIs read `/proc`
on their own.

**Only serializing container starts.** A single start can still overlap with other `sysbox-fs` work,
so a lock narrows the window without closing it, though starts made one at a time have not hung in
testing. It also makes every session queue behind the slowest start.

**Rootless DinD as a sidecar.** Measured on this host and it does not run:

```
[rootlesskit:parent] error: failed to start the child:
fork/exec /proc/self/exe: operation not permitted
```

Identical failure with seccomp *and* apparmor unconfined. It needs `--privileged`, which is
host-root-equivalent — so it buys nothing over the socket mount it was meant to replace.
