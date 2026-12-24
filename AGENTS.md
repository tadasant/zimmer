# AGENTS.md — Zimmer

Guidance for humans and coding agents working in this repository. (`CLAUDE.md` is
a symlink to this file.)

## What this is

Zimmer is a Rails 8 app (Ruby 3.4.13) that orchestrates AI coding agents. Key
stack: PostgreSQL, Redis, GoodJob, Hotwire (Turbo + Stimulus), Tailwind.

## Production invariants

Before starting work, check the desired invariants for the Tadasant production
deployment. The `check-invariants-before-starting-work` skill loads them; the
canonical source is `artifacts/references/PRODUCTION_INVARIANTS.md` (reference id
`production-invariants`) in `tadasant/tadasant-internal`.

They are *desired* invariants, and not all of them are true today. Work in this
repo should move toward them. If a change moves away from one, say so rather than
landing it quietly.

## Working here

- Always run Rails/bundler commands from the repo root (this is the app root).
- Use a feature branch off the latest `main`; `main` is protected and lands via PR.
- Run **targeted** tests locally; let CI run the full suite:
  `bin/rails test test/models/session_test.rb`
- Lint with `bin/rubocop`, security-scan with `bin/brakeman`.

## No production box access — ops actions ship with the deploy

**Design every feature so that operating it needs no shell on the production box.** If finishing
your change leaves behind a step like "and then someone runs `rake …` on prod", the change is not
finished: that step is part of the feature and has to ship with it.

This is not a preference about ergonomics. Agent sessions run *on* the production droplet, the
operator key is not authorized as root there, and the SSH agent root is excluded from the catalog
baked into the image. An ops step that needs a shell is one no agent can take and a human has to be
interrupted for.

Deliver ops actions one of three ways, in this order:

1. **A deploy** — a migration, or, for a **one-time** step that needs application code, a
   **post-deploy task**: one file in `db/post_deploy/` (`bin/rails generate post_deploy_task
   <name>`), run automatically by `PostDeployTaskJob` within a couple of minutes of the deploy and
   never again. That is the default answer for "and then someone runs `rake …` on prod", including
   for work that takes an hour — a task returns `PostDeployTask::CONTINUE` to be resumed from its
   cursor on the next tick. See
   [One-time post-deploy tasks](docs/src/content/docs/operate/deploying.md).
2. **A scheduled idempotent job** — for anything that has to keep converging. A *recurring* need is
   a cron entry, not a post-deploy task.
3. **The app's own surfaces** — a button in the web UI, a REST endpoint, an MCP action — for
   anything an operator triggers deliberately.

Two obligations come with running unattended: the action must be **safe to run repeatedly** (a
unique key, an upsert, a completion marker — something that makes a second run a no-op), and it must
give an **observable answer** to "has it run, and what does it cover" through a surface a human can
reach without SSH. A rake task is fine as a developer convenience; it is not the delivery mechanism.

A post-deploy task gets both for free: `succeeded` is terminal and the claim is a conditional
`UPDATE`, and `post_deploy_task_runs` is rendered on `/health`, in `GET /api/v1/health`, by
`get_system_health`, and at `/supervisor/post_deploy_task_runs`. `TokenUsageBackfillJob` is the
older hand-rolled worked example — see
[Token spend](docs/src/content/docs/operate/costs.md) and
[Ops actions ship with the deploy](docs/src/content/docs/operate/deploying.md).

## Dropping a column takes two deploys

**Never drop a column in the same deploy that stops using it.** kamal-proxy health-gates
the cutover, so the old containers keep serving while the new schema is already live:
they booted with the column present, so their model still has the attribute, but their
`SELECT`s come back without it and raise `ActiveModel::MissingAttributeError`. That cost
12 errors and a page to `#alerts` the one time it shipped ([#482](https://github.com/tadasant/zimmer/issues/482)).

1. **Deploy 1** — add the column to the owning model's `ignored_columns` and remove every
   code reference. No migration.
2. **Deploy 2** — a later PR drops the column, removes the `ignored_columns` entry, and
   annotates the migration `# two-phase-drop: phase 2 of #<phase-1 PR>`.

**A rename is a drop and an add at the same instant, so it costs more deploys, not fewer.**
`rename_column` strands the old containers the same way; `rename_table` and `drop_table` do it
harder, with `PG::UndefinedTable` on every query rather than one attribute on one model. Nothing
renames in place: expand (add the new name, write both, backfill from a post-deploy task), switch
reads, stop writing the old name, then contract with the two-phase drop above. A `drop_table` is
two deploys — delete the model and every reference, then drop.

`TwoPhaseColumnDropGuard` (`test/support/two_phase_column_drop_guard.rb`) fails the `lint` and
`test-unit` CI jobs on a forward `remove_column` / `remove_reference` / `t.remove` / `DROP COLUMN`
without that annotation, and on a forward `rename_column` / `t.rename` / `rename_table` /
`drop_table` — and their raw-SQL spellings — without `# expand-contract: contract of #<ref>`.
Neither annotation clears the other's shape. Full recipes:
[Dropping a column takes two deploys](docs/src/content/docs/operate/deploying.md#dropping-a-column-takes-two-deploys)
and [Renames and table drops expand before they contract](docs/src/content/docs/operate/deploying.md#renames-and-table-drops-expand-before-they-contract).

## Documentation lives in `docs/` — update it in the same PR

`docs/` is the Zimmer documentation site (Astro Starlight, deployed to Cloudflare
Pages). It is the canonical prose for how Zimmer works, and the premise is that it
stays true commit-by-commit.

**If your PR changes behavior, update the page that describes that behavior in the
same PR.** If it introduces a limitation, a hack, or a known-broken edge, add it to
`docs/src/content/docs/limitations.md` — that page is a feature, not a confession.

| You changed… | Update… |
| --- | --- |
| `app/models/concerns/session_state_machine.rb` | `sessions/lifecycle.md` |
| `app/jobs/agent_session_job.rb`, the CLI adapters | `sessions/spawning.md` |
| `config/routes.rb`, `app/controllers/api/**` | `extend/rest-api.md` |
| `air.json`, `roots.json`, `mcp.json`, `skills/`, `plugins/`, `hooks/` | `air/*.md` |
| `RuntimeRegistry`, a new runtime | `extend/agent-harness.md` |
| `app/extensions/**` | `extend/extensions.md` |
| OAuth, `ClaudeAccount`, `McpOauthCredential` | `auth/*.md` |
| `ConnectorsController`, `ConnectorStatusProbe` | `auth/mcp-oauth.md` |
| `SecretProviders`, `ParameterStore::*`, `SecretsLocation` | `operate/secrets-parameter-store.md` |
| `infra/`, `.github/workflows/**`, `Dockerfile*` | `operate/deploying.md`, `operate/provisioning.md` |
| sshd, the firewall, `admin_ssh_pubkeys`, Tailscale SSH | `operate/ssh-access.md` |
| `config/goals.json`, `app/services/orchestrator_system_prompt_builder.rb` | `sessions/goals.md` |
| `app/workflows/**`, `WorkflowRun`, a trigger's `workflow_id` | `sessions/workflows.md` |
| any cron job (`config/cron_schedule.rb`) | `operate/background-jobs.md` |
| `BroadcastService`, `BroadcastsThroughService`, any model-side broadcast | `operate/background-jobs.md` (The circuit breaker on the UI) |
| an ops action that would otherwise need a prod shell | `operate/deploying.md` (Ops actions ship with the deploy) |
| `db/post_deploy/**`, `PostDeployTask*` | `operate/deploying.md` (One-time post-deploy tasks) |
| `config/initializers/otel_logs_exporter.rb`, `config/initializers/sentry.rb`, `lib/tasks/obs.rake` | `operate/observability.md` |
| `docs/scripts/generate-icons.mjs`, `docs/scripts/zimmer-icon-source.jpg`, `public/icons/**`, `public/favicon.ico`, `docs/public/*.png`, `public/manifest.json` | `meta/contributing.md` |
| `OperatorDmDelivery`, `AppSetting.push_notifications_enabled?` | `operate/reaching-the-operator.md` |
| `config.public_file_server.headers` | `operate/deploying.md` |
| a migration that removes a column | `operate/deploying.md` (Dropping a column takes two deploys) |
| a migration that renames a column or table, or drops a table | `operate/deploying.md` (Renames and table drops expand before they contract) |
| a migration that adds a column | that model's `app/dashboards/*_dashboard.rb` — `/supervisor` renders only what `ATTRIBUTE_TYPES` names, silently, so `test/dashboards/dashboard_schema_coverage_test.rb` fails until the column is either on the dashboard or in its `DELIBERATELY_OMITTED` with a reason |

Pages are `docs/src/content/docs/**`. A new page must also be added to the `sidebar`
array in `docs/astro.config.mjs` — Starlight does not auto-discover it. `cd docs &&
npm run build` is what CI runs; the `docs_site` job fails the PR if it breaks.

Diagrams are Mermaid fenced code blocks, rendered client-side. Keep them accurate to
the code rather than illustrative.

**Brand and voice.** All user-facing prose (docs, README, UI copy) follows
`references/BRAND.md` (what Zimmer is and who it's for — a single circle of trust,
not teams or enterprise) and `references/BRAND_VOICE.md` (plain, direct, honest, no
AI slop). Both travel with the `sync-docs` skill. Write new prose in that voice;
don't leave slop behind when you fix a stale fact.

## Architecture (orientation)

- `app/models/session.rb` + `app/models/concerns/session_state_machine.rb` — the core
  Session state machine (AASM): waiting → running → needs_input → failed / archived.
- `app/jobs/agent_session_job.rb` — spawns and monitors agent processes.
- `app/services/` — service objects (process management, transcript polling,
  runtime registry, config services).
- `app/services/runtime_registry.rb` — the pluggable-runtime seam (`claude_code`, `codex`).
- `app/services/zimmer/` — the removable-extension seam.

The prose for all of the above is in `docs/`.

## AI artifacts (the AIR catalog)

Zimmer ships a **self-contained** AIR catalog: the top-level artifact indexes are
the catalog, resolved offline by the `@pulsemcp/air` CLI. `air.json` (dev/test)
and `air.production.json` (in-image) wire six types:

| Type | Index | Bodies |
| --- | --- | --- |
| Skills | `skills/skills.json` | `skills/<id>/SKILL.md` |
| Agent roots | `roots.json` | — |
| MCP servers | `mcp.json` | — |
| Plugins | `plugins/plugins.json` | `plugins/<id>/.plugin/plugin.json` |
| Hooks | `hooks/hooks.json` | `hooks/<id>/` |
| References | `references/references.json` | `references/<file>.md` |

The app reads all six through `AirCatalogService` (which shells out to
`air resolve`); `SkillsConfig` / `AgentRootsConfig` / `PluginsConfig` /
`ReferencesConfig` are thin readers over it. Never parse the indexes directly.

Two rules worth internalizing before you touch them:

- **The catalog is the only source of skills — vendor what you need.** Zimmer's
  catalog is self-contained and single-scope (everything resolves under `@local/`),
  so a standalone install inherits nothing from an outside orchestrator. Generic
  workflow skills (`open-pr`, `wait-for-ci`, `recover-from-compaction-thrashing`) are
  vendored into `skills/` under the `workflow` category, alongside the
  Zimmer-specific ones under `zimmer`. With one scope there is no cross-scope
  shortname collision to fear — but do not register the same id twice.
- **No dangling references.** A skill/MCP/hook/plugin/root reference to something
  that does not exist makes AIR drop it, which `AirCatalogService` treats as a
  failed resolve — degrading the app to a stale snapshot and failing the test
  suite globally (`test/test_helper.rb` pre-warms the catalog at boot).

`skills/zimmer-change-ai-artifact/SKILL.md` is the full guide, including how
`default_in_roots` makes an artifact default-on and how to verify with
`air resolve` before pushing.

## Conventions

- Prefer fewer features that are proven to work at runtime over more that may or may not work. If
  a code path can't be runtime-verified, don't add it, and never merge to `main` anything that
  hasn't been proven to work at runtime. What counts as proof, and what to do with an unverifiable
  path already on `main`: `references/ENGINEERING_PRACTICES.md`.
- Keep controllers thin; put logic in models/services.
- No temporal comments ("now", "used to be") — write code as the canonical state.
- Don't add backwards-compat shims during refactors; update all call sites.
- Never commit secrets. Secrets flow through environment variables / GitHub
  Actions secrets / Terraform variables, never files in git.

## Known coupling

Session creation validates `agent_root` — and `catalog_skills` — against the
artifact catalog above. The catalog is wired and self-contained, so this resolves
offline and the suite is green. But the coupling is real and global: a catalog
that fails to resolve does not fail one test, it fails **all** session-creating
tests at once (`test/test_helper.rb` pre-warms the catalog at boot, before
`parallelize` forks its workers). A sudden wave of `ActiveRecord::RecordInvalid`
across unrelated session tests almost always means a broken catalog, not a broken
model — see [CONTRIBUTING.md](CONTRIBUTING.md#known-coupling-the-agent-artifact-catalog).
