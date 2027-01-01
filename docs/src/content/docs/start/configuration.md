---
title: Configuration reference
description: Every config file and environment variable, what reads it, and which ones the shipped deploy forgets to set.
sidebar:
  order: 3
---

## The config files

| File | What it is | Read by |
| --- | --- | --- |
| `air.json` | The AIR catalog wiring (dev/test) | `AirCatalogService` via the AIR CLI |
| `air.production.json` | Same, for the in-image catalog (prod/staging) | ditto |
| `roots.json` | Agent root definitions | `AgentRootsConfig` |
| `mcp.json` | MCP server registry | `ServersConfig` |
| `skills/skills.json` | Skill index | `SkillsConfig` |
| `plugins/plugins.json` | Plugin index | `PluginsConfig` |
| `hooks/hooks.json` | Hook index | `HooksConfig` |
| `references/references.json` | Reference index | `ReferencesConfig` |
| `config/goals.json` | Goal / stop-condition catalog | `GoalsConfig` |

:::caution[Never parse the AIR indexes directly]
The six artifact indexes are AIR's input; the resolved tree is Zimmer's data model. The resolved tree differs from
the raw index: references are canonicalized, `default_in_roots` is inverted into per-root defaults
*and then deleted*, and paths are absolutized.

Everything in Zimmer reads them through `AirCatalogService`. Code that reads `roots.json` with
`JSON.parse` is code that will be subtly wrong.
:::

`config/goals.json` is the exception — it's a plain static file that `GoalsConfig` reads directly, outside AIR.

## Environment variables

### Required in production

| Var | Purpose | Set by the shipped deploy? |
| --- | --- | --- |
| `SECRET_KEY_BASE` | Rails secret | ✅ (Kamal) |
| `DATABASE_HOST` / `_PORT` / `_USERNAME` / `_PASSWORD` / `_SSLMODE` | Postgres | ✅ (Kamal) |
| `REDIS_URL` | Cache | ✅ (Kamal) |
| `REDIS_PASSWORD` | Optional. What the cache's Redis asks for: [Closing the app's Redis to sessions](/operate/deploying/#closing-the-apps-redis-to-sessions) | Kamal, only when the deployment sets one |
| `API_KEYS` | REST API and MCP auth. Each entry gets a named row the first time it is used; revoke one, or mint more, on `/settings/api_keys` | ✅ (Kamal) |
| `APP_HOST` | MCP OAuth redirect URI, and the mailer link host | ✅ (Kamal) |
| `ZIMMER_PROD_BASE_URL` / `ZIMMER_STAGING_BASE_URL` | Externally-reachable base URL of this instance (e.g. `https://zimmer.your-domain.com`). `AppUrl` resolves it to build every absolute link Zimmer emits — session URLs in the orchestrator system prompt, "View trigger in Zimmer" alert links, MCP tool output, the MCP OAuth issuer, and the domain in the [Host allow-list](/operate/deploying/#the-host-allow-list). **Set this**: when unset it falls back to a non-functional `zimmer.example.com` placeholder and generated links break. The shipped deploy sets it in `config/deploy.{production,staging}.yml`; a self-hosted instance must set it to its own host | ✅ (Kamal) |
| `DATABASE_CAPACITY_GIB` | The database's disk in GiB, which Zimmer cannot read on a managed cluster. `/health` [warns](/operate/observability/#database-size-on-the-health-surface) on the share of it in use and on disk | not set (never warns); 80 in `config/deploy.production.yml` |
| `TRANSCRIPT_COPY_AFTER_DAYS` | How many days after archiving a session's transcript is [copied to object storage](/operate/background-jobs/#transcript-storage). The bucket and its credential are Parameter Store values, not environment variables | `7` |
| `TRANSCRIPT_PURGE_ENABLED` | `true` lets `TranscriptPurgeJob` [purge copied transcripts](/operate/background-jobs/#purging-and-restoring) from Postgres when the database passes 60% of `DATABASE_CAPACITY_GIB`, after a restore drill passes | not set (off) |
| `ZIMMER_TAILNET_HOSTNAME` | The droplet's MagicDNS name, added to the [Host allow-list](/operate/deploying/#the-host-allow-list) bare and as `<name>.<tailnet>.ts.net` | ✅ (Kamal) |
| `APNS_AUTH_KEY_P8` / `APNS_KEY_ID` / `APNS_TEAM_ID` | The APNs auth key (the `.p8` file's contents), its Key ID and the Apple team, for [iOS push](/extend/ios-app/#push-notifications). Read through the secret chain on every send. Until all three are set, no iOS push is sent | not set (iOS push off) |
| `APNS_TOPIC` | The iOS app's bundle id, sent as `apns-topic` | `com.tadasant.zimmer` |
| `ZIMMER_NATIVE_ACCESS_AUD` | The iOS app host's Cloudflare Access audience tag. The [edge handoff](/extend/ios-app/#signing-in) requires an assertion's `aud` to include it, and refuses every handoff while it is unset. Not a secret | not set (handoff refused) |
| `ZIMMER_NATIVE_ACCESS_TEAM_DOMAIN` | The Cloudflare Access team domain whose JWKS and `iss` the edge handoff checks | `tadasant.cloudflareaccess.com` |
| `ZIMMER_ALLOWED_HOSTS` | Extra hostnames for the [Host allow-list](/operate/deploying/#the-host-allow-list), comma-separated; `.example.com` also admits subdomains. `*` turns the check off | not set |
| `RAILS_MASTER_KEY` | Rails credentials | ✅ in a self-hosted production config; on staging it is [optional, and degrades silently when absent](/limitations/#rails_master_key-is-optional-on-staging-and-silently-degrades-when-absent) |
| `SLACK_BOT_TOKEN` | Everything Slack: the trigger pollers, the Slack health check, reactions and error replies, and the channel picker. Rails reads it and never publishes it to ENV, so a store-held token does not reach agent sessions | via [the secret chain](/operate/secrets-parameter-store/): the Parameter Store, then `mcp_secrets`, then ENV |
| `ENG_ALERTS_SLACK_CHANNEL_ID` | the operational alert channel. Zimmer does not post there — [the obs pipeline does](/operate/background-jobs/#alerts), through its own webhook — it reads this id only to recognize the channel and keep [passive listening](/sessions/triggers/) from treating a page as a conversation | via [the secret chain](/operate/secrets-parameter-store/): the Parameter Store, then `mcp_secrets`, then ENV |
| `SLACK_BOT_MENTION_ALLOWED_USER_IDS` | comma-separated Slack user IDs allowed to fire `bot_mention`, `dm_message` and passive-listening triggers. **Blank or unset means everyone** — see [the caveat](/limitations/#anyone-in-the-workspace-can-trigger-an-agent-via-bot-mention-by-default). If the store cannot be reached, triggers that rely on this list fail that poll rather than letting everyone through | via [the secret chain](/operate/secrets-parameter-store/): the Parameter Store, then `mcp_secrets`, then ENV |
| `SLACK_TRIGGER_INGEST_MODE` | how Slack triggers learn about messages: `poll` (default) or `webhook_with_poll_fallback`, which also fires them from Slack Events API deliveries to `POST /webhooks/slack`. See [Slack Events API delivery](/sessions/triggers/#slack-events-api-delivery) | not set; Slack is polled |
| `MCP_EVENT_SLACK_SERVERS` | comma-separated catalog names of MCP servers whose `message_posted` events announce messages in the Slack workspace `SLACK_BOT_TOKEN` is for. An event from one is [read back from Slack](/sessions/hierarchy-and-human-messages/#an-mcp-events-author), and a rostered author is recorded as a human message, so naming a server is a trust decision | not set; no MCP event is attributed to anybody |
| `SLACK_SIGNING_SECRET` | the Slack app's signing secret, which every Events API delivery is verified against. Without it `/webhooks/slack` answers 404 whatever the mode | via `mcp_secrets`; ENV is the fallback |
| `GITHUB_TRIGGER_INGEST_MODE` | how GitHub triggers learn about new issues and labels: `poll` (default) or `webhook_with_poll_fallback`, which also fires them from GitHub webhook deliveries to `POST /webhooks/github` and drops polling to a [daily safety check](/sessions/triggers/#the-daily-safety-check) for each repository whose webhook delivers. The retired `webhook_shadow` is read as `webhook_with_poll_fallback`, with a WARN at boot. See [GitHub webhook delivery](/sessions/triggers/#github-webhook-delivery) | not set; GitHub is polled |
| `GITHUB_PR_INGEST_MODE` | how the per-session PR pollers learn about merges, CI, comments and conflicts on the PRs sessions opened: `poll` (default) or `webhook_with_poll_fallback`, where GitHub webhook deliveries to `POST /webhooks/github` become signals that decide when to read a PR, and polling drops to a 10-minute fallback. The retired `webhook_shadow` is read as `webhook_with_poll_fallback`, with a WARN at boot. Uses `GITHUB_WEBHOOK_SECRET`. See [Driven by GitHub's webhook](/operate/background-jobs/#driven-by-githubs-webhook-instead-of-the-clock) | not set; PRs are polled |
| `GITHUB_TRIGGER_POLL_INTERVAL_MINUTES` | how often the GitHub trigger poller sweeps, 1–60 minutes (with the webhook on, only the repositories without a working one); its removal grace, degradation pages and liveness threshold scale with it. See [The poll interval](/sessions/triggers/#the-poll-interval) | not set; every minute |
| `GITHUB_WEBHOOK_SECRET` | the secret set on the GitHub webhook, which every delivery's `X-Hub-Signature-256` is verified against. Without it `/webhooks/github` answers 404 whatever the mode | via `mcp_secrets`; ENV is the fallback |
| `ZIMMER_GIT_USER_NAME` / `ZIMMER_GIT_USER_EMAIL` | the `user.name` / `user.email` every agent session commits with, written into the container's `~/.gitconfig` at boot. **Set both or neither** — Zimmer will not invent the missing half, and without them a session's first `git commit` fails with `Author identity unknown` ([why there is no default](/limitations/#a-deployment-that-configures-no-git-identity-still-cannot-commit)). Every commit a session makes is authored as this identity, so pick one you are content to see in `git log`. See [the git identity an agent session commits with](/operate/provisioning/#the-git-identity-an-agent-session-commits-with) | not set; sessions cannot commit until it is |
| `ZIMMER_ADMIN_USER` | the `users.key` of the human responsible for web UI actions. [Web sign-in](/auth/web-sign-in/), when it is on, does not change this: attribution does not read the signed-in identity. Unset falls back to `tadasant`; a value naming no row means web-UI [human messages](/sessions/hierarchy-and-human-messages/#who-is-the-admin) record nothing rather than guessing an author | not set; the default is the seeded admin |
| `ZIMMER_PUSH_NOTIFICATIONS_ENABLED` | whether push notifications are on until the Settings page says otherwise. `false`, `0`, `off` or `no` turns them off, and [Slack DMs to the operator](/operate/reaching-the-operator/) take their place | not set; push is on |
| `ZIMMER_CLAUDE_CODE_VERSION` | which Claude Code release is installed: `stable`, `latest`, or an exact version. See [Which Claude Code version runs](/operate/deploying/#which-claude-code-version-runs) | not set; `stable` |
| `ZIMMER_RELEASE_AGE_DAYS` | how many days old a package version must be before an MCP server started with `npx` or `uvx` resolves to it. `0` turns it off. See [How old a package version has to be](/air/mcp-servers/#how-old-a-package-version-has-to-be) | not set; `7` |
| `ZIMMER_WEB_AUTH_GOOGLE_CLIENT_ID` and the other `ZIMMER_WEB_AUTH_*` | the optional login wall in front of the web UI: Google Workspace sign-in limited to `ZIMMER_WEB_AUTH_ALLOWED_DOMAINS`, then an authenticator code. Setting the client ID turns it on. The full list, and the Google Cloud setup, are in [Web sign-in](/auth/web-sign-in/#turning-it-on) | not set; the web UI asks nobody to sign in |

The env, secrets, and data-store wiring all live in `config/deploy.*.yml` and `.kamal/secrets.*`,
not in Terraform — Terraform only provisions the host.

### Agent + tooling

| Var | Purpose |
| --- | --- |
| `ANTHROPIC_API_KEY` | Claude Code, when not using OAuth |
| `ANTHROPIC_BASE_URL` | Test-only; triggers reading the OAuth token off disk and passing it as an API key |
| `CODEX_HOME` | Codex config dir. Default `~/.codex` |
| `PI_CODING_AGENT_DIR` | Pi config dir (`auth.json`, `models.json`, `settings.json`). Default `~/.pi/agent`, and set explicitly in `Dockerfile.base` so every container agrees. `PiRuntimeAdapter` exports it to the spawned process |
| `PI_EXTENSIONS_DIR` | Where the [Pi extensions](/sessions/runtimes/#pi-brings-no-mcp-hooks-or-plugins-of-its-own) are installed. Default `/opt/pi-extensions`; CI runners that cannot write there redirect it |
| `OPENROUTER_API_KEY` | Pi's provider credential. Normally set in the Parameter Store, through the secrets console the Inference page's Pi tab links, rather than here — see [Runtimes](/sessions/runtimes/#credentials) |
| `PI_OPENROUTER_SESSION_KEYS` | Give each Pi spawn a short-lived, spend-capped OpenRouter key instead of the long-lived `OPENROUTER_API_KEY`: `on` (a failed mint fails the spawn), `on_with_fallback` (a failed mint falls back to the long-lived key and reports it), or `off`. Takes effect only when `OPENROUTER_MANAGEMENT_KEY` is in the Parameter Store too. Unset means `off`. See [Short-lived keys for Pi](/operate/secrets-parameter-store/#short-lived-keys-for-pi) |
| `INFERENCE_GATEWAY_BASE_URL` | Base URL of your own OpenAI-compatible inference gateway, including `/v1`. Needed only for Pi sessions on an `inference-gateway/*` model. Normally set in the Parameter Store. See [Your own inference gateway](/sessions/runtimes/#your-own-inference-gateway) |
| `INFERENCE_GATEWAY_API_KEY` | The key for that gateway. Set it in the Parameter Store, where `OPENROUTER_API_KEY` is |
| `INFERENCE_GATEWAY_MODEL_LIMITS` | Optional JSON overriding the context size, output limit and image support that gateway lists for its models. See [Model limits](/sessions/runtimes/#model-limits) |
| `ZIMMER_GITHUB_APP_SESSION_TOKENS` | Give each agent session a short-lived GitHub App installation token instead of the long-lived `GH_TOKEN`: `on` (a failed mint fails the spawn), `on_with_fallback` (a failed mint falls back to the long-lived token and reports it), or `off`. Takes effect only with `ZIMMER_GITHUB_APP_ID` set and `ZIMMER_GITHUB_APP_PRIVATE_KEY` in the Parameter Store. Unset means `off`. See [Short-lived GitHub tokens](/operate/secrets-parameter-store/#short-lived-github-tokens-for-sessions) |
| `ZIMMER_GITHUB_APP_ID` | The GitHub App's numeric id, for `ZIMMER_GITHUB_APP_SESSION_TOKENS` |
| `ZIMMER_GITHUB_APP_SLUG` | The GitHub App's slug (`https://github.com/apps/<slug>`). Not needed to mint; it names the bot account (`<slug>[bot]`) that agents' PRs and comments are authored by, so the PR comment poller quotes that bot's comments as thread context and never lets them wake a session. Independent of the switch. Unset means no bot is recognised. See [What the PR comment poller acts on](/operate/background-jobs/#the-allowlist-covers-quoted-context-too-not-just-the-trigger) |
| `ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE` | `repository` (default): a session's token reaches its own repository only. `installation`: every repository the owner's installation covers |
| `ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS` | Agent roots whose sessions get `installation` scope for their own owner's token while the setting above stays `repository`, comma-separated: `agent_root`, or `agent_root:owner` to apply only to that owner's repositories. Unset means none. See [How far a token reaches](/operate/secrets-parameter-store/#short-lived-github-tokens-for-sessions) |
| `ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS` | Further owners a session also gets a GitHub App token for, comma-separated: `owner` (every session) or `agent_root:owner` (that root's sessions). Each token covers the App's whole installation on that owner. Unset means none. See [Other owners](/operate/secrets-parameter-store/#short-lived-github-tokens-for-sessions) |
| `ZIMMER_GITHUB_APP_SESSION_DEPENDABOT_ALERTS_ROOTS` | Agent roots whose sessions' GitHub App tokens can also read Dependabot alerts, comma-separated: `agent_root` (every token its sessions get) or `agent_root:owner` (only the token for that owner). Needs "Dependabot alerts: read" granted to the App. Unset means none. See [Dependabot alerts](/operate/secrets-parameter-store/#dependabot-alerts-for-named-roots) |
| `ZIMMER_GITHUB_APP_ID__<OWNER>` / `ZIMMER_GITHUB_APP_SLUG__<OWNER>` | An owner's own GitHub App, used for that owner's tokens instead of the default App; `<OWNER>` is the owner upper-cased with `-` folded to `_`. Its key is `ZIMMER_GITHUB_APP_PRIVATE_KEY__<OWNER>`, in the Parameter Store only. See [More than one App](/operate/secrets-parameter-store/#short-lived-github-tokens-for-sessions) |
| `ZIMMER_GITHUB_APP_API_BASE_URL` | Where `GithubAppClient` sends App calls. Default `https://api.github.com`; override it only for a local stand-in |
| `PI_OPENROUTER_SESSION_KEY_LIMIT_USD` | The spend cap on each minted key, in USD. Default `20`; clamped to OpenRouter's range |
| `PI_OPENROUTER_SESSION_KEY_TTL_HOURS` | How long a minted key lives if Zimmer never revokes it. Default `24`; clamped to 1–168 |
| `OPENROUTER_KEY_MANAGEMENT_BASE_URL` | Where `OpenrouterKeyClient` sends key-management calls. Default `https://openrouter.ai/api/v1`; override it only for a local stand-in |
| `ZIMMER_STORE_CONSOLE_URL` | The console that administers Zimmer's own secret store. The Inference page's Pi tab and `/live`'s key panel link it as the place to set `OPENROUTER_API_KEY` and `LIVE_OPENAI_API_KEY`. Unset, they show the parameter path with no link. Separate from the `ZIMMER_SECRETS_CONSOLE_*` triple the Connectors page uses — see [Secrets Zimmer itself depends on](/operate/secrets-parameter-store/#secrets-zimmer-itself-depends-on) |
| `ZIMMER_STORE_CONSOLE_STORE_NAME` | Optional. What that console calls Zimmer's store, shown beside the link. Production sets `Zimmer production` |
| `CLAUDE_CONFIG_DIR` | Login isolation only (a scratch dir during the login flow) |
| `AIR_CONFIG` | Which `air.json` to resolve. Always wins over the per-environment default. |
| `AIR_CATALOG_REF` | Staging-only catalog pinning: rewrites every `github://tadasant/zimmer-catalog/…` URI in the **in-image** `air.production.json` to pin that ref. It is read inside the `AIR_CONFIG` fallback, so setting `AIR_CONFIG` bypasses it entirely — and `air.production.json` declares no `github://` URIs, so as shipped it pins nothing on any deployment and staging warns at boot and resolves the catalog unrewritten. See [Catalog pinning is real code for a catalog this deployment does not run](/limitations/#catalog-pinning-is-real-code-for-a-catalog-this-deployment-does-not-run) |
| `ELICITATION_EXPIRATION_MINUTES` | How long a new [elicitation](/sessions/elicitation/#expiry) (an MCP server's approval request) stays answerable, in minutes. Default 60. An MCP server that sends its own `_meta["com.pulsemcp/expires-at"]` keeps it; this sets the default for everything else. Blank is treated as unset; a non-numeric or zero/negative value is logged and ignored; anything above the 7-day ceiling is clamped |
| `TRANSCRIPT_REDACTION_ALLOWLIST_VARIABLES` / `TRANSCRIPT_REDACTION_ALLOWLIST_VALUES` | Comma-separated variable names, and literal values, whose resolved values transcript redaction never treats as secrets. The `ZIMMER_*_BASE_URL` variables are always on the list; you do not need to set anything for session links to survive. A credential-named variable cannot be added. See [Public values are not credentials](/sessions/transcripts/#public-values-are-not-credentials) |
| `X_OAUTH_REDIRECT_URI` | Where X sends the operator after the consent that `/supervisor` starts, on both the consent request and the token exchange. Default `http://localhost:8080/callback`, where nothing listens, so the operator pastes the redirect URL back. Set it to `https://<APP_HOST>/supervisor/x_oauth/callback` and the flow finishes on its own. Whatever you set must already be registered on the X app — that registration is a manual step on X's developer portal. See [X (Twitter) is minted from `/supervisor`](/auth/mcp-oauth/#x-twitter-is-minted-from-supervisor) |
| `ZIMMER_CONTENT_SEARCH_BUDGET_SECONDS` | Wall-clock ceiling for one transcript content search (`search_contents`), in seconds. Default 20, chosen to sit well under the proxies' timeouts ([How long a request may take](/operate/deploying/#how-long-a-request-may-take)) — raising it past them trades a structured "scan incomplete" answer for a 504. Zero means "stop before the first chunk"; a negative value is ignored. See [Searching transcript contents](/extend/rest-api/#searching-transcript-contents) |
| `ZIMMER_CONTENT_SEARCH_CHUNK_SIZE` | How many sessions one content-search statement reads at a time. Default 100. Smaller chunks make the budget finer-grained at the cost of more round trips |

### Paths

| Var | Default |
| --- | --- |
| `AGENT_CLONES_DIR` | `~/.zimmer/clones` |
| `AGENT_TRANSCRIPT_ARCHIVE_DIR` | `~/.zimmer/transcript_archives` (`…-development` / `…-test` in those environments) — where `TranscriptArchiveJob` writes `latest.zip`. A sibling of the clones dir, and on the same `zimmer_data` volume, because the job runs in the `worker` container and every reader of the archive is an HTTP route in `web`. Point it somewhere both roles mount, or the reader stops seeing the writer |
| `AGENT_SCRATCH_DIR` | per-session durable scratch |
| `REPO_BASE_PATH` | `tmp/repos` (bare repos) |

### Concurrency and logging

`WEB_CONCURRENCY`, `RAILS_MAX_THREADS`, `REDIS_POOL_SIZE`, `RAILS_LOG_LEVEL`, `PIDFILE`, `PROCESS_*`.

Worker concurrency is per queue: `GOOD_JOB_AGENTS_THREADS`, `GOOD_JOB_POLLERS_THREADS`,
`GOOD_JOB_MAINTENANCE_THREADS`, `GOOD_JOB_TRIGGERS_THREADS`, `GOOD_JOB_AUTH_THREADS`,
`GOOD_JOB_INFERENCE_THREADS`, `GOOD_JOB_DEFAULT_THREADS`. Each of those threads can hold a database
connection for the whole life of a job, so they size the ActiveRecord pool too — raising one raises
the number of connections the database must be able to serve. `DB_POOL` and `CABLE_DB_POOL` override
the derived pools directly, but read [the connection
budget](/operate/deploying/#the-database-connection-budget) before you do.

`GOOD_JOB_AGENTS_RESERVED_THREADS` (default `0`) keeps that many of the `GOOD_JOB_AGENTS_THREADS`
threads for turns a person is waiting on. It comes out of the total, so no pool or budget moves. It
must be less than the total: a negative number, something that is not a number, or a value that would
leave machine-written turns no thread stops Zimmer from booting, with an error naming the variable.
What it does and what it does not is in [Threads kept for
people](/sessions/lifecycle/#threads-kept-for-people).

### Observability

`SENTRY_DSN_BACKEND`, `OTEL_SERVICE_NAME`, `OTEL_LOGS_EXPORTER_ENDPOINT`,
`OTEL_LOGS_EXPORTER_BEARER_TOKEN`.

### MCP server secrets

Consumed as `${VAR}` placeholders in `mcp.json`, resolved by `SecretsLoader` at prepare time:
`FLY_IO_API_TOKEN`, `OP_SERVICE_ACCOUNT_TOKEN`, `GITHUB_API_TOKEN`, …

They resolve in this order: `XOauthTokenVendor` → Rails credentials (`mcp_secrets`) → `ENV`.
Zimmer's secrets store is deliberately not in that list: agents never read it. See
[Agents never read this store](/operate/secrets-parameter-store/#agents-never-read-this-store).

## Settings you change in the UI

`/settings` writes to a single `AppSetting` row:

- **Default runtime** (`claude_code` | `codex` | `pi`) and default model. See
  [Runtimes](/sessions/runtimes/).
- **Experimental toggles** — MCP tool search and any experimental extension (the
  `extension_states` JSONB map). See [Experimental
  settings](/operate/costs/#experimental-settings) and [Extensions](/extend/extensions/).
- Catalog refresh controls.

Both values here are picked up by every session create that does not override them, with or without
an `agent_root`: `POST /api/v1/sessions`, MCP `start_session`, the new-session form and
`Session.create_from_agent_root!` all resolve through `Sessions::ResolveSpawnDefaults`, and with no
root the chain falls straight through to this page.
Pinned by `sessions_controller_contract_test.rb` ("create without agent_root honors the global
default runtime and model") and by `start_session_test.rb` ("a rootless spawn resolves runtime and
model through the Settings-page defaults").

The default runtime and model and the Experimental toggles are also reachable over MCP, through
`get_app_settings` / `action_app_settings` in the opt-in `settings` tool group. See [Zimmer's MCP
server](/extend/mcp-server/).

## Hard-coded limits

| Limit | Value |
| --- | --- |
| Prompt max length | 500,000 chars |
| Session notes max | 50,000 chars |
| Search query max | 1,000 chars |
| MCP servers per session | 50 |
| Skills / hooks per session | 100 each |
| Plugins per session | 50 |
| API pagination | default 25, max 100 |
| MCP server startup timeout | 180,000 ms (3 min) |
| Elicitation expiry ceiling (`ELICITATION_EXPIRATION_MINUTES`) | 7 days |
| `needs_input` push debounce | 60 seconds |
| Trash retention (dirty clones) | 4 days |
