---
title: Running tests inside a session
description: The local-verification path for an agent session — where the gems and the database come from, how to run targeted unit and system tests, and what is deliberately out of reach.
---

An agent session that changes behaviour should be able to run the test that covers it,
before it pushes. For a long time it could not: `bin/rails` did not boot at all, so every
form of verification was deferred to CI, and the first CI run was where a session found
out whether the test it had just written even ran
([#592](https://github.com/tadasant/zimmer/issues/592)).

It works now. This page is the whole recipe, and the reasoning for the two pieces of it
that are not obvious.

## The gems are already there

Nothing to install, and nothing to export. A clone of this repo at a commit that has not
touched the `Gemfile` shares the image's `/usr/local/bundle`, and `AgentSessionJob` settles
that *inline* while it sets the clone up — so `.bundle/config` is on disk before the agent
process exists:

```bash
bin/rails --version   # => Rails 8.1.3
```

If that instead prints `Bundler::GemNotFound` listing a hundred gems, the clone needs a
bundle of its own (its `Gemfile` differs from the image's) and `BundleInstallJob` is
installing one in the background. It takes a couple of minutes; the session log says when
it is done. `bin/agent-dev --skip-server` forces the same repair in the foreground.

:::note[Why there is no `export GEM_PATH=…` here]
`CliSpawnEnv` strips every `BUNDLE_*` and `GEM_*` variable from a session's environment,
deliberately, so a clone resolves its own gems rather than inheriting Zimmer's. That makes
`<clone>/.bundle/config` the single thing that decides where a clone's gems come from —
setting `GEM_PATH` in the image would not survive the spawn, and setting it by hand in one
shell does not reach the next one. See
[Giving a clone its gems](/operate/background-jobs/#giving-a-clone-its-gems).
:::

## Point at the dev database

There is no Postgres on `localhost` and no way for a session to start one — no root, no
sudo, no server binaries in the image. What there is, is the shared `devdb` Kamal
accessory on the container network, which is the same database
[`bin/agent-dev`](/sessions/dev-server/) boots against. Borrow its wiring:

```bash
export DATABASE_HOST=zimmer-devdb \
       DATABASE_PORT=5432 \
       DATABASE_USERNAME=zimmerdev \
       DATABASE_PASSWORD=zimmerdev \
       DATABASE_SSLMODE=disable \
       DATABASE_NAME="$(bin/agent-dev --print-database-name)" \
       RAILS_ENV=test
unset DATABASE_URL
```

Three of those lines are load-bearing and none of them is guesswork:

- **`DATABASE_SSLMODE=disable`.** The deployment sets `require` for DigitalOcean Managed
  Postgres; `devdb` speaks plaintext, and libpq's answer to that pairing is a refused
  connection that reads like a broken database.
- **`DATABASE_NAME` from `bin/agent-dev --print-database-name`.** Every session on the
  droplet shares one `devdb`, so the name is derived from the clone directory. Skip it and
  two sessions run each other's migrations.
- **`unset DATABASE_URL`.** It outranks every discrete variable above, and Rails' own
  `each_current_configuration` drops the *test* databases whenever it is set.

Every session on the deployment uses that one login, so any of them can read or drop another's
scratch databases, whether or not sessions run as their own uid. Put test data there and nothing
else.

Then create the schema once per clone:

```bash
bin/rails db:test:prepare      # ~25s
```

## Run the test

```bash
bin/rails test test/jobs/bundle_install_job_test.rb
```

Targeted, by file or by `file:line`. Sessions run with `PARALLEL_WORKERS=2`, which Zimmer
sets, and a session also runs inside a 4 GiB memory cgroup of its own — so a run that dies
with **exit 137** was killed by that bound, and the answer is to run one file at a time
rather than to raise the worker count.

Do not read the per-session bound as protection for anything but this session. Three
sessions each running a parallel suite, *none of them near its own 4 GiB*, once used 8.7 GB
between them and killed the Rails worker; what protects the worker and the other sessions is
the 6 GiB cap on the sessions pool as a whole, not the per-session one. See
[All sessions together get a second bound](/sessions/spawning/#all-sessions-together-get-a-second-bound).

**The full suite is not the point of this path and is not worth attempting** — it is
thousands of tests against a shared database on a busy droplet. CI runs it. Run what your
diff touches, and let CI be the one that runs everything.

### The suite ignores the deployment's settings

A session's environment carries its deployment's switches, `ZIMMER_SESSION_UID=1` among them.
`test/test_helper.rb` clears them before the app loads, so none of them has to be unset by hand. The
list, and why each setting is on it, is under
[Settings the dev app ignores](/sessions/dev-server/#settings-the-dev-app-ignores). A test that
covers one of those settings sets it itself. The helper also sets the umask to 022, because an
isolated session runs with 077 and some tests compare file modes.

## System tests work too

Chrome is in the image. It cannot start its setuid sandbox in this container, and
`test/application_system_test_case.rb` already carries the opt-in for exactly that case —
`CHROME_NO_SANDBOX=true`, which is deliberately *not* spelled `CI=true` (that would also
switch on eager loading).

One extra step first: the layout links a compiled stylesheet, and a fresh clone has none,
so every page render fails with `The asset 'tailwind.css' was not found in the load path.`

```bash
bin/rails tailwindcss:build                                   # once per clone
CHROME_NO_SANDBOX=true bin/rails test test/system/code_block_copy_test.rb
```

Each parallel worker has its own Chrome profile, `tmp/chrome_user_data/worker_<n>`, so the default
two workers run side by side. Capybara's ports are fixed, 9800 plus the worker number, and every
session shares the worker container's network: if another session is running system tests at the
same time, one of the two fails with `EADDRINUSE`. Run it again when the other is done.

Screenshots land in `tmp/capybara/` — Capybara writes one automatically for every failing
system test, which is usually the fastest way to see what a session's change actually did.
Share them the way [`references/GIT_WORKFLOW.md`](https://github.com/tadasant/zimmer/blob/main/references/GIT_WORKFLOW.md)
describes: a session's filesystem is not reachable by the person reading the PR.

A system test that drives a *runtime* rather than a screen is a different matter —
`test/system/smoke_test.rb` spawns a real agent process and will not pass here. That is not
a broken recipe; it is a test that needs something this environment does not have.

## Put anything long-lived in the scratch directory

The session container is recreated on every deploy, and the clone goes with it. Anything
that has to outlive that belongs under `$AO_SESSION_SCRATCH_DIR`, which is on the durable
volume. Test databases do not need this — they live in `devdb` — but a fixture corpus or a
captured artifact does.

## What an isolated session loses

On a deployment that runs sessions as
[a uid of their own](/sessions/spawning/#a-session-can-run-as-its-own-uid), a session has no
Docker, unless the deployment allows it. Everything above works the same. These do not:

- **The compose stack** in `.agent-containers/`. Use [`bin/agent-dev`](/sessions/dev-server/).
- **Building the image locally**, for a change to `Dockerfile` or `Dockerfile.base`.
- **Container-backed tests, even forced with `CI=true`.** They already skip inside the worker,
  for every session.

CI runs the container-backed tests: push, and read the job. It does not cover the other two on a
PR. No job starts the compose stack, and the app image is first built after the merge to `main`, or
by a `Deploy staging` run dispatched on the branch. Say so in the PR when a change touches either.

## What this does not cover

- **Booting the app** to click through a change: that is
  [`bin/agent-dev`](/sessions/dev-server/), which prepares the same database in the
  *development* environment and starts a server.
- **The full suite, `bin/rubocop --parallel` over the whole tree, or Brakeman.** CI owns
  those, and it is faster at them.
