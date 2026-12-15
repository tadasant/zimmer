---
title: Provisioning and secrets
description: The Terraform variables, the GitHub Actions secrets, the Tailscale ACLs — and where secrets end up that they shouldn't.
sidebar:
  order: 2
---

## Terraform variables

**Non-secret** (set in `staging.tfvars` / `production.tfvars`):

Terraform only provisions the **host**. The app image, its env, and the data stores are Kamal's
(`config/deploy.*.yml`) — they are no longer Terraform variables at all.

| Variable | Notes |
| --- | --- |
| `environment` | validated `staging` \| `production` |
| `region` / `droplet_size` | default `nyc3` / `s-2vcpu-4gb`. In `Deploy staging`, `droplet_size` is the *preferred* size: it [falls back](/operate/deploying/#the-droplet-size-is-chosen-before-the-apply) when the region is not selling it, and never resizes an existing droplet. |
| `domain` | `""` by default. Set it to turn on [custom-domain HTTPS over the tailnet](/operate/deploying/#custom-domain-https-over-the-tailnet) — cloud-init runs a Caddy terminator on `:443` fronting kamal-proxy. Terraform does not create the DNS record; the `domain-cert` workflow owns the A record. |
| `manage_project` | still `false`. Remote state fixes the case where Terraform *created* the project, but a **pre-existing** one (both envs have one) still 409s on its account-unique name. Turning it on needs a one-time `terraform import` first; a DO Project is just a console folder, so it isn't worth the failure mode. |
| `admin_ssh_pubkeys` | Operator/tooling public keys cloud-init authorizes for `root`, on top of the Kamal deploy key. Per environment, and the environments are **[deliberately not the same](/operate/ssh-access/#who-is-authorized-where)** — do not reconcile them. `[]` by default, and it is the one non-secret variable that does **not** come from the committed tfvars: staging reads it from the [`ADMIN_SSH_PUBKEYS` Actions variable](/operate/ssh-access/#operator-keys), because `staging.tfvars.example` is public and copied verbatim onto the runner, so a key there would authorize that key on every fork's droplet. It rides cloud-init, so a key added [reaches only a rebuilt box](/operate/ssh-access/#adding-a-key-does-not-touch-a-running-droplet). |
| `ssh_key_fingerprints` | DigitalOcean-registered keys. **Leave it empty.** It is `ForceNew` on `digitalocean_droplet`, so adding a key makes the deploy workflow's auto-approved `terraform apply` *destroy and recreate the droplet* — skipping the tailnet-node reap that only runs behind `recreate_droplet`, which lands the replacement as `zimmer-<env>-1` and breaks the hostname the deploy resolves. Use `admin_ssh_pubkeys`: it rides cloud-init, which is under `ignore_changes`, so it can never force-replace the box. |
| `monitoring` | `true`. DigitalOcean's own metrics agent — host CPU, memory, disk and load history, and the only metrics DO's resource alert policies can evaluate. A variable so a downstream copy of the module can decline it; **create-time only** either way, because the attribute is `ForceNew` and sits in `ignore_changes` (see [Known limitations](/limitations/#terraform-cannot-give-the-digitalocean-metrics-agent-to-a-droplet-that-already-exists)). |
| `node_exporter_enabled` | `false`. Opt into a pinned Prometheus [`node_exporter`](https://github.com/prometheus/node_exporter) as a systemd unit, serving `/metrics` on the droplet's **tailnet address only**, port `9100`. Off, the rendered cloud-config carries no trace of it. For a deployment that scrapes host metrics into its own monitoring plane and wants the conventional `node_*` names. It rides cloud-init, so it [reaches only a rebuilt droplet](/limitations/#node_exporter-is-opt-in-and-reaches-only-a-rebuilt-droplet). |
| `managed_db_cluster_name` | `""` for staging (Kamal runs a throwaway Postgres accessory); set for production |
| `app_required_backends` | Client backends the database must be able to serve. Not a free parameter — it is what `ConnectionBudget.required_backends` derives (see [the connection budget](/operate/deploying/#the-database-connection-budget)), and a test fails if the two drift. A `lifecycle.postcondition` on the managed cluster fails the plan when its plan slug cannot serve it. |

`ssh_key_fingerprints` is not the only `ForceNew` attribute on the droplet. `monitoring` is the other,
and it is handled by sitting in `ignore_changes` rather than by a warning: see
[Known limitations](/limitations/#terraform-cannot-give-the-digitalocean-metrics-agent-to-a-droplet-that-already-exists).
Being a variable does not make it any less create-time only — `ignore_changes` suppresses the diff, so
flipping it against a running droplet changes nothing on the box.

`node_exporter_enabled` has the same shape for a different reason: it is delivered through cloud-init,
and `user_data` is under `ignore_changes` too. **Flipping it on a live droplet produces no plan diff and
installs nothing.** A rebuild is what applies it — `recreate_droplet: true` on the staging deploy, or an
explicit `terraform taint digitalocean_droplet.zimmer`.

The host's metadata block has the same shape. cloud-init installs `zimmer-metadata-block.service`, a
oneshot tied to `docker.service`, so it re-applies whenever Docker starts. It puts a `REJECT` for
`169.254.169.254` in the host's `DOCKER-USER` chain, which refuses DigitalOcean's metadata service to
every container on a bridge network, including the worker, its agent sessions and their nested
containers. The host's own processes and host-network containers (Caddy) still reach it. A droplet
created before the block landed does not have it until it is rebuilt. Rebuilding destroys the droplet
and creates a new one from `user_data`. The reserved IP carries over, and so does the SSH host key:
it is pinned through `ssh_host_ed25519_key` where that is set, and re-pinned by
`converge-ssh-identity.sh` on staging ([Hostname stability](#hostname-stability)). A staging
`recreate_droplet: true` run deploys onto the new box in the same workflow. A `terraform taint`
rebuild brings the app back only on the next deploy. The unit fails instead of passing if `FORWARD`
does not consult `DOCKER-USER`, as it would not under Docker's nftables firewall backend. The only
check is on the host (`iptables -S DOCKER-USER`, `systemctl status zimmer-metadata-block`). From
inside the worker, the in-worker rule refuses the same address, so a refused `curl` there cannot
tell you whether the host rule is present.

**Secrets** (as `TF_VAR_*`):

`do_token` · `tailscale_auth_key` (optional: `""` by default, which means [no Tailscale at
all](#running-without-tailscale)) · `deploy_ssh_pubkey` (public half of the Kamal deploy key;
cloud-init authorizes it for root) · optional `ssh_host_ed25519_key` / `_pub` (pins the droplet's SSH
host identity so it survives a rebuild — see [Hostname stability](#hostname-stability)).

A `lifecycle.precondition` on the droplet fails the plan if `deploy_ssh_pubkey` is empty, since Kamal
could not reach the box.

## Running without Tailscale

Tailscale is optional. Leave `tailscale_auth_key` empty (its default) and the module provisions the
same Kamal-ready host with no tailnet:

- cloud-init skips installing Tailscale and `tailscale up`. Everything else renders the same: Docker,
  sysbox, the deploy and admin keys, key-only sshd, the [root-password fix](/operate/ssh-access/#digitalocean-force-expires-roots-password-and-that-rejects-every-openssh-session),
  Caddy.
- The firewall is the same in both modes: one `41641/udp` rule, which has nothing behind it here, and
  no TCP at all. Still no `22` rule, and this module never adds one. Keeping the UDP rule means a key
  that arrives empty by mistake on a live tailnet droplet changes nothing.
- `node_exporter_enabled = true` fails the plan. The exporter binds the tailnet address and nothing
  else, and this box has none.
- The `tailscale_hostname` output is `null`.

With a non-empty key, the plan and the rendered cloud-config are byte-identical to the module before
the key was optional. The tailnet mode is unchanged.

A box like that is reachable two ways, and the module provides neither:

1. **The app**, through an outbound tunnel: the [optional Cloudflare
   edge](/operate/deploying/#optional-cloudflare-edge). cloudflared dials out, so it needs no inbound
   rule.
2. **SSH, for a deploy.** The consumer's workflow opens `22/tcp` to its runner's own `/32` on this
   firewall for the length of the job (`doctl compute firewall add-rules`), deploys over plain key-only
   OpenSSH on `:22` with the Kamal deploy key, and removes the rule in an `always()` step. Run
   `terraform apply` *before* opening the rule: Terraform does not know about it, so an apply in the
   middle of the job removes it.

   On a **freshly created** droplet, `:22` answers before cloud-init is done. Until runcmd
   authorizes the deploy key, clears DigitalOcean's forced root-password expiry, and restarts sshd,
   SSH fails with `Permission denied (publickey)` and then `Password change required`. In tailnet
   mode the deploy cannot connect until `tailscale up`, late in the same run, so it never sees this
   window. Retry the first SSH until it succeeds, then run `cloud-init status --wait` before
   deploying.

Break-glass is the DigitalOcean web console. There is no `tailscale ssh`.

For the host certificate, run `scripts/domain-cert.sh` with `CERT_HOST_IP` (the droplet's reserved
IP) and `CERT_SSH_KEY` instead of `TS_HOST`. In that mode it never writes DNS, because the tunnel owns
the name. It runs its final HTTPS check on the box over SSH, because the runner can reach only `:22`.
That SSH crosses the public internet, so pass `CERT_KNOWN_HOSTS`, a known_hosts file holding the
droplet's pinned `ssh_host_ed25519_key_pub`, to make the script verify the host key. Without it,
the script accepts whatever host key answers.
See [Custom-domain HTTPS](/operate/deploying/#custom-domain-https-over-the-tailnet).

What you give up: MagicDNS (`http://zimmer`), the ACLs as the control on who reaches the box,
publickey SSH on `:2222` for an operator or an `ssh-*` MCP server, and `node_exporter`. Like every
cloud-init input, the mode is **create-time only**. Flipping the key on a running droplet changes its
firewall, not the box.

## The managed Postgres cluster

Production points `DATABASE_HOST` at a DigitalOcean Managed Postgres cluster, named by
`managed_db_cluster_name`. Terraform holds it as a **data source**, deliberately: a data source has no
destroy path, so Terraform can never delete, replace, or resize the one irreplaceable resource in the
system. Staging has no managed cluster at all — it runs a throwaway `postgres:16` Kamal accessory on
the droplet.

The consequence worth knowing before you size anything: **the connection ceiling is a property of the
plan, and Terraform cannot change it.** DigitalOcean allots 25 connections per GiB of RAM and reserves
3 for its own superuser, so the app only ever sees `(25 × GiB) − 3`:

| Plan | Usable backends |
| --- | --- |
| `db-s-1vcpu-1gb` | 22 |
| `db-s-1vcpu-2gb` | 47 |
| `db-s-2vcpu-4gb` | 97 |
| `db-s-4vcpu-8gb` | 197 |

`max_connections` is not in DigitalOcean's tunable Postgres config surface, and a DigitalOcean
connection pool cannot conjure headroom either — a pool's backends are allotted *out of* this same
number. Growing the ceiling means changing the plan:

```bash
doctl databases resize <cluster-id> --size db-s-2vcpu-4gb --num-nodes 1
```

That is an in-place operator action. What Terraform does instead is refuse to proceed without it: a
`lifecycle.postcondition` on the data source fails the plan when the cluster's slug cannot serve
`app_required_backends`. The error names the current plan, the number of backends it serves, and the
resize command.

## GitHub Actions secrets

| Secret | Used by |
| --- | --- |
| `DIGITALOCEAN_ACCESS_TOKEN` | `terraform apply` / `destroy` (the DO provider) |
| `SPACES_ACCESS_KEY_ID` / `SPACES_SECRET_ACCESS_KEY` | the Terraform **state backend** on DO Spaces (passed as `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`) |
| `KAMAL_SSH_KEY` / `KAMAL_SSH_PUBKEY` | Kamal's SSH control channel to the droplet (private half in CI; public half baked into cloud-init) |
| `TS_OAUTH_CLIENT_ID` / `TS_OAUTH_SECRET` | minting the droplet's cloud-init auth key on every deploy: a Tailscale OAuth client with the `auth_keys` scope that owns `tag:zimmer-staging`. The key it mints is single-use, ephemeral, pre-authorized and valid for an hour, so there is nothing to rotate |
| `TAILSCALE_AUTH_KEY` | fallback for the droplet's cloud-init `tailscale up`, used only when the OAuth client above is unset. Tailscale caps a pre-minted key at **90 days**, and it expires silently: the next droplet creation boots with no tailnet and the deploy dies at `zimmer-staging never came online on the tailnet` |
| `TS_CI_OAUTH_CLIENT_ID` / `TS_CI_OAUTH_CLIENT_SECRET` | **CI's own** tailnet join, to resolve the droplet's IP, reach it over Tailscale SSH and health-check it: a Tailscale OAuth client with the `auth_keys` scope that owns `tag:zimmer-ci`. `.github/scripts/tailnet-authkey.sh` mints a single-use, ephemeral, pre-authorized `tag:zimmer-ci` key from it per job, valid for 15 minutes. It must be a separate client from `TS_OAUTH_CLIENT_ID`: that one owns only `tag:zimmer-staging`, and no SSH rule lets `tag:zimmer-staging` into the droplet |
| `TS_CI_AUTHKEY` | fallback for CI's tailnet join, used only when the OAuth pair above is unset or its mint fails, with a warning. A pre-minted key, so it expires after at most 90 days |
| `TS_API_CLIENT_ID` / `TS_API_CLIENT_SECRET` | reaping the stale tailnet node |
| `GHCR_PULL_TOKEN` | Kamal's registry login, so the droplet can pull the image |
| `STAGING_SECRET_BASE` | Rails `SECRET_KEY_BASE` for staging |
| `STAGING_DB_PASSWORD` | the staging Postgres accessory's password — a stable secret, deliberately *not* derived from `SECRET_KEY_BASE` (rotating the latter must stay safe; `POSTGRES_PASSWORD` only takes effect on first initdb) |
| `STAGING_REDIS_PASSWORD` | optional. Makes the app's Redis require a password, so agent sessions cannot use it: [Closing the app's Redis to sessions](/operate/deploying/#closing-the-apps-redis-to-sessions) |
| `STAGING_API_KEYS` | REST API and MCP keys (`API_KEYS`). The first entry is also the self-session key every staging agent session is handed. Each entry is revocable on `/settings/api_keys` without a redeploy |
| `STAGING_RAILS_MASTER_KEY` | decrypts the committed `config/credentials/staging.yml.enc` (`mcp_secrets`: `SLACK_BOT_TOKEN`, `ENG_ALERTS_SLACK_CHANNEL_ID`). Optional — without it the deploy still succeeds, but Slack and every credential-bearing MCP server go quiet ([why](/limitations/#rails_master_key-is-optional-on-staging-and-silently-degrades-when-absent)) |
| `STAGING_OTEL_LOGS_EXPORTER_ENDPOINT` / `STAGING_OTEL_LOGS_EXPORTER_BEARER_TOKEN` | ship staging's WARN/ERROR/FATAL logs over OTLP. **Both** are required — either one missing is a silent no-op ([observability](/operate/observability/)) |
| `STAGING_SENTRY_DSN_BACKEND` | staging's GlitchTip DSN. Must be a **staging-only project**, never production's — a DSN selects a project, and GlitchTip's alert rules are per-project with no environment filter |
| `STAGING_OPERATOR_SSH_KEY` | base64 of the operator SSH **private** key — the identity agent sessions SSH with ([below](#the-ssh-identity-an-agent-session-holds)). Optional: without it the app boots fine and only the `ssh-*` MCP servers fail |
| `STAGING_ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON` | base64 of the `zimmer-secrets-staging` resolver service-account key — the first link of the `${VAR}` chain ([Parameter Store](/operate/secrets-parameter-store/#staging-gets-its-own-project-and-one-more-link-than-production)). Optional: without it the app boots fine and every `${VAR}` resolves from `staging.yml.enc` as before |
| `STAGING_CLOUDFLARE_TUNNEL_TOKEN` | the [optional Cloudflare edge](/operate/deploying/#optional-cloudflare-edge)'s connector, passed to `scripts/install-cloudflared.sh` by the deploy. Optional: unset, the converge changes nothing. Deliberately **not** a Terraform variable, so it never lands in `user_data` |
| `CLOUDFLARE_API_TOKEN` | `domain-cert-staging.yml`: the ACME DNS-01 challenge and the `domain → tailnet IP` A record ([TLS](/operate/deploying/)) |
| `ACME_EMAIL` | `domain-cert-staging.yml`: the contact address the ACME account is registered with. lego refuses to issue without one, so a run that has to issue fails when it is unset. A secret rather than a literal in the workflow because a public repo's workflow logs are public |
| `SLACK_BOT_TOKEN` / `SLACK_ALERTS_CHANNEL_ID` | `alert-ci-failure.yml`, posting main-branch CI failures to #alerts ([below](#slack-ci-failure-alerts)) |

## GitHub Actions variables

Not everything CI needs is a secret. One value is a **variable** (Settings → Secrets and variables →
Actions → Variables, or `gh variable set`):

| Variable | Used by |
| --- | --- |
| `ADMIN_SSH_PUBKEYS` | `deploy-staging.yml` → `TF_VAR_admin_ssh_pubkeys`. A JSON list of strings: `["ssh-ed25519 AAAA… op@host"]`. Optional — unset means `[]` and a droplet that authorizes no operator key ([Operator keys](/operate/ssh-access/#operator-keys)). Deliberately a variable and not a secret: public keys are not secret, and GitHub masks a secret's value everywhere in a log, which would blank out the accounting line the deploy prints |

:::caution[The runner's tailnet join fails loudly]
`tailscale/github-action` reports success even when every `tailscale up` was rejected. The step
after it, `.github/scripts/tailnet-verify-joined.sh`, checks the runner's own `BackendState` and
fails with `Runner is not on the tailnet` when it is not `Running`. That error is about CI's
credential, not the droplet. Without the check, an expired `TS_CI_AUTHKEY` surfaces ten
minutes later as `zimmer-staging never came online on the tailnet`.
:::

## GitHub tokens: one per repository owner

Zimmer authenticates to GitHub with **fine-grained personal access tokens** (`github_pat_…`), one per
repository owner. A fine-grained token is bound to a single resource owner — a user or an organization —
and cannot read or write anything private outside it. The `gh auth login` OAuth token (`gho_…`) and a
classic PAT (`ghp_…`) are the opposite: they reach every organization the account belongs to. The
operator's account belongs to organizations nothing in Zimmer may touch, so production holds
per-owner tokens and nothing broader.

One owner per token means several tokens. They live in the [Parameter Store](/operate/secrets-parameter-store/)
beside each other:

| `${VAR}` | Store path | Authenticates |
| --- | --- | --- |
| `GH_TOKEN` | `/zimmer/{env}/secrets/static/GH_TOKEN` | the default owner, `ZIMMER_GITHUB_DEFAULT_OWNER` (production: `tadasant`) |
| `GH_TOKEN__<OWNER>` | `/zimmer/{env}/secrets/static/GH_TOKEN__<OWNER>` | that owner, e.g. `GH_TOKEN__PULSEMCP` for `pulsemcp` |

The variable name is the owner upper-cased, with `-` folded to `_`. Seeding a new `GH_TOKEN__<OWNER>` is
all it takes to add an owner. `GhTokenProvisioner` discovers every name with that prefix in the chain.

### The routing rule

`GithubTokens` (`app/services/github_tokens.rb`) decides which token a call to `owner`'s repository uses:

1. `GH_TOKEN__<OWNER>`, when it is set.
2. Otherwise `GH_TOKEN`, but only if `owner` is `ZIMMER_GITHUB_DEFAULT_OWNER`, or if no default owner is
   configured at all. The second case keeps a single-token deployment working: staging, a self-hoster,
   or dev.
3. Otherwise nothing. git gets no credential, and a private repository fails closed.

| Caller | How it picks a token |
| --- | --- |
| `GitCloneService`, and `git` in every session | git's credential helper is `bin/zimmer-git-credential`, set with `credential.https://github.com.useHttpPath=true` so git tells it `path=<owner>/<repo>`. It applies the rule above to the tokens in its inherited environment |
| the PR-status, comment and merge-conflict pollers, the issue probe, the ledger and backlog readers | `GithubCli.run` reads the owner off the argv (`--repo owner/name`, `gh api repos/owner/…`, a GraphQL `-F owner=…`) and runs `gh` with `GH_TOKEN` set to that owner's token |
| `GithubSearchService` (trigger poller, health check, issue snapshot) | a query whose `repo:` qualifiers span owners with different tokens runs once per token, and the results are merged and deduplicated by URL |
| spawned agent sessions | `CliSpawnEnv#apply_github_token`: see below |

**How the helper gets the tokens.** Only through its environment. git spawns the helper itself, so the
tokens reach it the same way they reach `gh`: `GhTokenProvisioner` writes them into the worker's
process environment, and git and the helper inherit it. No token is ever in an argv, which any process
can read in `ps`. None is written to a file either. A process's environment is readable only by its
own user, through `/proc/<pid>/environ`. The token goes back to git on stdout, which is how the
credential-helper protocol works.

The helper restates the rule in bash, because git runs it with no Ruby in reach.
`test/services/github_tokens_test.rb` drives the Ruby rule and the script through the same table of
cases, so the two cannot drift apart without a test failing.

### What a session holds

A session is handed **its own repository owner's token and no other**. At spawn, every runtime runs
`apply_github_token`, which reads the owner from the clone's `origin` remote. That step sets the
session's `GH_TOKEN` to that owner's token, unsets every `GH_TOKEN__*`, and pins
`ZIMMER_GITHUB_DEFAULT_OWNER` to the session's owner. It also points `GH_CONFIG_DIR` at a directory
with no login in it, so the session's `gh` can never fall back to the stored `gh auth login`
credential. Inside the session, `gh` acts as the owner's token and the git helper routes only that
owner, so a session working on a `tadasant` repository cannot push to a `pulsemcp` one. A session
whose owner has no token gets no `GH_TOKEN`, and both its `git` and its `gh` fail closed.

This is defense in depth, not isolation. Sessions run as the same user as the worker, so a process
that goes looking can still read another process's environment through `/proc/<pid>/environ`, or the
stored login from `~/.config/gh` until that login is retired. What the narrowing removes is every
path by which the session's own `git` and `gh` *use* a token that is not its owner's.

The map is stripped rather than passed through for the helper. The helper only needs the other
tokens to reach other owners, and no root is cross-owner by design today. A root that needs to be can
set the extra tokens in its clone's `.env`, which wins here as everywhere.

The routing flag is named `ZIMMER_GITHUB_CREDENTIAL_ROUTING` rather than anything with `TOKEN` in
it. Runtimes that filter credential-looking variables out of a session's shell, such as Codex's
`shell_environment_policy`, would otherwise strip it. Its absence would send the helper back to the
stored login.

The warm process pool counts the token map in its environment key, so a rotation recycles a
pre-booted process rather than letting it carry the old token for up to an hour.

### The fine-grained guard

`GhTokenProvisioner` refuses any token that does not start with `github_pat_`. A refused token is not
published, and whatever `ENV` held under that variable is removed. The provisioner logs the
variable, the owner and the kind of token it saw, and never the value. The switch is
`ZIMMER_GITHUB_REQUIRE_FINE_GRAINED_TOKENS`: on by default when `RAILS_ENV=production`, off everywhere
else. Staging runs `RAILS_ENV=staging`, so its existing `tadasant-test` token keeps working.

### Routing mode, and the stored login

Until at least one token is published, nothing changes. The helper delegates to `gh auth
git-credential`, and the stored `gh auth login` credential on the `gh_config` volume authenticates
everything, as it always has. When `GhTokenProvisioner` publishes its first token, it also sets
`ZIMMER_GITHUB_CREDENTIAL_ROUTING=1`. From then on the helper never consults the stored login, and every
worker-side `gh` call carries a `GH_TOKEN`, which `gh` prefers over the stored login.

### Expiry

Fine-grained tokens expire. The `gh` row on the CLIs page (`/clis`, and `GET /api/v1/clis`) shows each
published token's account and expiry date, read from the `github-authentication-token-expiration`
header on one `GET /user` per token. That read is cached for an hour. A token less than 30 days from
expiry is flagged there and logged at WARN. An expired token does not alert on its own. Its owner's
pollers start failing, and the CLIs page is where that shows.

### Cut-over runbook (production)

Deploying this changes nothing on its own: the token map is empty, so the stored `gho_` login keeps
authenticating git and `gh` exactly as before. The cut-over is driven from the secrets console and
needs no shell on the box:

1. **Mint the tokens** in a browser signed in as the account that holds the access. Mint one
   fine-grained PAT per owner. For `tadasant`, set the resource owner to `tadasant`. For `pulsemcp`,
   set the resource owner to the `pulsemcp` organization. Grant repository access to the repositories
   Zimmer works on, with **Contents: read and write**, **Pull requests: read and write**,
   **Issues: read and write**, **Actions: read** and **Metadata: read**. Never grant **Workflows**: any
   session can read its own token, and a workflow-scoped token would let it rewrite
   `.github/workflows/**`.
2. **Seed both tokens back to back** in strad's `/ui/secrets`, store `Zimmer production`:
   `GH_TOKEN__PULSEMCP` and `GH_TOKEN`. The provisioner turns routing on as soon as it has published
   either one, so a refresh that lands between the two writes routes one owner and fails the other
   closed until the next refresh, five minutes at most. Seeding both within a minute or so keeps that
   window empty in practice.
3. **Verify** within about five minutes, with no redeploy. The `gh` row on `/clis` lists both tokens
   with their accounts and expiry dates. A new session on a `pulsemcp` root can push its branch.
4. **Retire the stored login.** Zimmer's own `git` and `gh` stop using it once routing is on, but the
   file stays on the `gh_config` volume, readable by any process on the worker (see
   [limitations](/limitations/)). Retiring it, and `.github/workflows/gh-auth-prod.yml`, which
   installs it, is owned by the `tadasant-internal` root.

To roll back, delete the tokens from the store and restart the worker (a redeploy). With no token
published, routing turns off and the stored login answers again.

## Staging `gh` auth (the `tadasant-test` account)

The staging box needs the `gh` CLI authenticated for two things: `GithubTriggerPollerJob` shells out
to `gh api search/issues` (and gates on `gh auth status` succeeding), and git clones go through the
`bin/zimmer-git-credential` helper that `Dockerfile.base` wires up. With no credential the poller runs on
schedule but **skips every tick** — `github_label` / `github_issue` triggers silently never fire — and
private clones fail.

Staging authenticates with a **dedicated, non-primary** GitHub account — **`tadasant-test`**, never
Tadas's personal `tadasant` — so the box never holds his personal token.

The token lives in the [Parameter Store](/operate/secrets-parameter-store/) as the `${VAR}` named
**`GH_TOKEN`**, at `/zimmer/staging/secrets/static/GH_TOKEN`. It is deliberately **not** a GitHub Actions
secret: storing a GitHub credential in GitHub puts the thing and the lock in one place, and a value in
the store rotates with one `gcloud` command instead of a redeploy.

### How it reaches `gh`

`GhTokenProvisioner` resolves `GH_TOKEN` through the ordinary chain — Parameter Store, then encrypted
credentials, then whatever `ENV` already held — and publishes it into the **process environment**.
`gh` reads `GH_TOKEN` from its environment. Staging sets no `ZIMMER_GITHUB_DEFAULT_OWNER`, so under
[the routing rule](#the-routing-rule) this one token serves every owner. It reaches the poller, git
and every session in the same way production's per-owner tokens do.

It runs at two moments, the same belt-and-suspenders shape as the [operator SSH
key](#the-ssh-identity-an-agent-session-holds): once in an initializer at boot, so auth is a property
of the container rather than of whether a poll has run yet, and again inside
`GithubSearchService.configured?` on every poll tick, which is what carries a **rotation** into a
long-lived worker (the chain itself is consulted at most once every five minutes, so a once-a-minute
cron does not become continuous GCP traffic) (and, since sessions inherit that process's environment, into every session spawned
after it). Both calls are idempotent, and neither can raise: a store outage leaves the last resolved
token in place rather than blanking a working credential.

Verified on the staging image (`gh` 2.96.0): with `GH_TOKEN` set, `gh auth status` reports
`using token (GH_TOKEN)`. The git side is `bin/zimmer-git-credential`, which answers
`username=x-access-token` / `password=$GH_TOKEN` for any owner while no default owner is set.

:::note[This depends on the resolver credential]
The store link only exists when `STAGING_ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON` is set
([above](#github-actions-secrets)). Until it is, staging's chain is `[credentials, env]`, `GH_TOKEN`
resolves to nothing, and the poller skips exactly as it does today — the designed absent state, not a
failure. That resolver key is the one bootstrap credential that necessarily lives outside the store.
:::

### Runbook: mint and seed the token

The **first step cannot be automated** — minting the PAT requires a browser signed in as
`tadasant-test`. Neither can the third: no agent in this deployment has `gcloud` or a GCP credential
that can write, [by design](/operate/secrets-parameter-store/).

1. **Sign in to GitHub as `tadasant-test`** (not `tadasant`) and confirm the account can see the repos
   staging must search — e.g. it can read `tadasant/zimmer` issues/PRs. For public repos no grant is
   needed; for private repos add `tadasant-test` as a read collaborator.
2. **Mint a least-privilege PAT** under that account. Which kind depends on whether staging needs any
   **private** repo, and the reason is a real constraint rather than a preference: a fine-grained
   PAT can only select repositories owned by its *resource owner*. `tadasant-test` does not own
   `tadasant/zimmer`, so "only select repositories" cannot reach it — being a collaborator does not
   make it selectable.
   - **Public repos only** (the case today — `tadasant/zimmer` is public): a **fine-grained** token
     with resource owner `tadasant-test` and repository access **"Public repositories (read-only)"**.
     It needs no additional permission scopes: searching and cloning public repos only requires a
     valid token for API access. This is the tightest option, and it cannot write anywhere.
   - **Any private repo**: a **classic** token with just `repo`, and add `tadasant-test` as a read
     collaborator on each one. `repo` is coarse — it carries write — so prefer keeping staging's
     targets public if you can.

   **Never grant `workflow` scope.** Any agent session on the worker can read the token back with
   `gh auth token`; a `workflow`-scoped token would let it rewrite `.github/workflows/**`.

   Set an expiry you are willing to renew, and note that an expired token fails the same way an
   absent one does: the poller skips and logs, it does not alert.
3. **Seed it into the store** as `/zimmer/staging/secrets/static/GH_TOKEN`, with the admin identity —
   the four steps from [Adding a secret](/operate/secrets-parameter-store/#adding-a-secret), whose parameter id for
   this path is `zimmer-staging-secrets-static-gh-token`. Do not skip the `secretAccessor` binding: without
   it every read 400s while the Connectors banner stays green.
4. **Keep a copy in 1Password**, so it can be recovered and rotated deliberately.
5. **Verify.** The value is picked up within the snapshot TTL — no redeploy. Confirm with
   `gh auth status` on the box, or watch the poller create a session from a labelled item. The
   Connectors page reports which provider answered for `GH_TOKEN`.

**Rotation** is one command against Secret Manager (`gcloud secrets versions add`); the running worker
picks the new value up on its next poll tick.

Staging's guard is off (`RAILS_ENV=staging`), which is why this classic token is accepted. Production
uses per-owner fine-grained tokens. See [GitHub tokens: one per repository owner](#github-tokens-one-per-repository-owner).

## Slack CI failure alerts

[`alert-ci-failure.yml`](/operate/deploying/#ci-failure-alerts) needs a Slack bot token and the ID of
the channel to post into.

The Slack side already exists and does not need rebuilding: the **`github_ci_alerts`** app in the
Tadasant workspace holds the `chat:write` scope and is already a member of **#alerts** (a bot cannot
post to a channel it is not in — that is the usual way this breaks, and it surfaces as
`not_in_channel` in the run log). Its bot token lives in **1Password → Zimmer vault → "GitHub CI
alerts SLACK_BOT_TOKEN (Tadasant)"**.

What each repo needs is the two secrets. `tadasant` is a personal GitHub account, not an org, so
there are **no org-level secrets** — every repo that runs this alerting workflow needs its own
copy, under **Settings → Secrets and variables → Actions → New repository secret**:

| Secret | Value |
| --- | --- |
| `SLACK_BOT_TOKEN` | the `xoxb-…` token from 1Password above |
| `SLACK_ALERTS_CHANNEL_ID` | the `C0…` ID of #alerts (click the channel name in Slack; it's at the bottom of the dialog) |

Then smoke-test without breaking anything: **Actions → CI failure alert → Run workflow** on `main`.
It posts a smoke-test message to #alerts instead of a real alert. If the job goes red, the error
annotation names the exact cause (`not_in_channel`, `invalid_auth`, `missing_scope`, …) and what to
do about it.

## SSH is tailnet-only

`digitalocean_firewall.zimmer` opens **no public TCP port at all** — the single inbound rule is
Tailscale's `41641/udp`. On the tailnet interface, SSH is two different servers: `:22` is **Tailscale
SSH** (tailnet identity, ignores publickey, and the channel Kamal deploys over), and `:2222` is **real
OpenSSH** for publickey clients (`admin_ssh_pubkeys` plus the Kamal key).

That split, how to connect through it, how to authorize an operator key on a box you cannot rebuild,
and the traps between you and a shell — socket-activated sshd, first-match-wins `sshd_config.d`,
DigitalOcean's force-expired root password — have a page of their own:
**[SSH and tailnet access](/operate/ssh-access/)**.

## The SSH identity an agent session holds

An agent session runs as a child process of the worker container, so it inherits that container's
`$HOME` (`/home/rails`). The image ships no SSH key, and none of the durable volumes cover `~/.ssh` —
so out of the box a session has **no SSH identity at all**, and every `ssh-*` MCP server dies on its
startup health check with `All configured authentication methods failed`. That reads like the host
rejected the key; there was no key.

One ed25519 keypair (comment `zimmer-production-operator`) fixes that, and it travels in two halves:

| Half | Where it lives | How it gets there |
| --- | --- | --- |
| private | the `ZIMMER_OPERATOR_SSH_KEY` env var, **base64-encoded** | a GitHub Actions secret (`STAGING_OPERATOR_SSH_KEY`; `PROD_OPERATOR_SSH_KEY` in the [private repo](/operate/companion-repo/)) → Kamal `env.secret` → `OperatorSshKeyProvisioner` decodes it to `~/.ssh/zimmer_operator_ed25519` (`0600`) at boot and at every spawn |
| public | the `ADMIN_SSH_PUBKEYS` Actions **variable** → `TF_VAR_admin_ssh_pubkeys` (never the committed tfvars — [why](/operate/ssh-access/#operator-keys)) | cloud-init → `/root/.ssh/authorized_keys`, reachable only over the tailnet on `:2222` |

Four details are load-bearing:

- **Base64, not the PEM.** Kamal hands env vars to Docker through an env-file, and a Docker env-file
  cannot carry a newline. A raw PEM arrives truncated at its first line break.
- **Zimmer's own filename, not `id_ed25519`.** Every consumer is handed an explicit path, so nothing
  needs the conventional name — and writing it would clobber the personal key of a developer or
  self-hoster who sets the variable and runs `bin/rails console`. An agent that wants the plain CLI
  runs `ssh -i "$SSH_PRIVATE_KEY_PATH"` (and, since nothing seeds `known_hosts`, an explicit
  `-o StrictHostKeyChecking=accept-new`).
- **The key has to be a *path*.** `ssh-agent-mcp-server` is an ssh2 publickey client: it reads
  `SSH_AUTH_SOCK` first and `SSH_PRIVATE_KEY_PATH` second, and nothing else — it does not go looking
  in `~/.ssh`. There is no ssh-agent in the container, so `CliSpawnEnv` exports
  `SSH_PRIVATE_KEY_PATH` into the [spawn environment](/sessions/spawning/#the-spawn-environment).
- **The runtimes reach the MCP server differently.** Claude Code hands a stdio MCP server its own
  environment, so the spawn env is enough. Codex does not: it builds each server's environment from a
  fixed whitelist plus exactly the vars the entry names in `env_vars`. So
  `CodexConfigTomlPostProcessor` adds `SSH_PRIVATE_KEY_PATH` to every stdio server's `env_vars` in
  `.codex/config.toml`. Miss that and the fix works for Claude sessions and silently does not for
  Codex ones. [Pi](/sessions/runtimes/) gets the variable on its CLI process from the same shared
  `CliSpawnEnv` step, and has no `env_vars`-style forwarding of its own.

The key material itself is deliberately **not** a `mcp_secret`: a `mcp_secret` can be written in
plaintext into a session clone's `.env`, inside the git tree the agent operates on — scoped now to the
sessions whose artifacts ask for it ([below](#what-reaches-a-session-clones-env)), but a secret that no
session should hold does not belong in that bundle at all. `CliSpawnEnv` also unsets
`ZIMMER_OPERATOR_SSH_KEY` for the agent process — a session needs the key's path, never its bytes.

Nothing is fatal when the key is absent: the app boots, and only SSH-based MCP servers fail. The
staging deploy prints whether the secret is set for exactly that reason.

:::caution[Authorizing the public half only takes effect on a rebuild]
`admin_ssh_pubkeys` rides `user_data`, and the droplet's `lifecycle` block **ignores changes to
`user_data`** — deliberately, so a normal deploy can never force-replace the box. Adding a key
therefore produces no plan diff, and a running droplet never authorizes it: cloud-init only runs at
creation ([admin keys are add-only](/limitations/#admin-keys-are-add-only)).

To authorize the key on a **live** host, either `recreate_droplet: true` (destructive — fine for
staging, not for production), or append the public key to `/root/.ssh/authorized_keys` by hand over
Tailscale SSH. Terraform is what makes it survive the *next* rebuild; the manual append is what makes
it work *now*.
:::

:::caution[This key is root on every host that authorizes it — and production deliberately does not]
`admin_ssh_pubkeys` authorizes `root`; there is no unprivileged SSH user. So the only thing bounding
what a session can reach is **which hosts authorize the key**, and production is left out on purpose:
a session runs *on* production, and a session holding root on its own host can take the orchestrator
down with itself still inside it. Staging, the observability box, and the CI runner do authorize it —
that is the fleet these sessions exist to operate.

The full table, and the second layer that keeps a production session from even *attaching* an SSH MCP
server aimed at its own host, are in [who is authorized
where](/operate/ssh-access/#who-is-authorized-where). Do not reconcile the lists so they match.

Being a **separate identity** from the Kamal deploy key is what makes any of this revocable: dropping
one line from a key list has no effect on deploys ([admin keys are
add-only](/limitations/#admin-keys-are-add-only), so a live box also needs the line removed from
`/root/.ssh/authorized_keys`).
:::

## The git identity an agent session commits with

The same `$HOME` inheritance that leaves a session without an SSH key left it without a **git
identity**. `Dockerfile.base` writes the `bin/zimmer-git-credential` helper into `~/.gitconfig` and no
`[user]` section, and clone preparation sets a remote and a branch and never an identity — so
*pushing* worked and *committing* did not. Every committing session paid for that once, with a first
`git commit` that exits 128:

```
Author identity unknown
fatal: empty ident name (for <rails@…>) not allowed
```

118 times in three days on one production instance, spread thin across many clones
([#575](https://github.com/tadasant/zimmer/issues/575)). The session then recovered by *inventing* an
identity — usually by reading `git log` — which made authorship a norm rediscovered per session
rather than a configured fact.

`GitIdentityProvisioner` closes it. Two env vars, in the clear (neither half is a secret — both are
published in every commit they sign):

| Variable | What |
| --- | --- |
| `ZIMMER_GIT_USER_NAME` | `user.name` for every commit a session makes |
| `ZIMMER_GIT_USER_EMAIL` | `user.email` for the same |

Both are declared in `config/deploy.yml`'s `env.clear` and read from the deploy-time environment, so
each destination supplies its own; for production that is the [private companion
repo](/operate/companion-repo/) that orchestrates the deploy. `config/initializers/git_identity.rb`
writes them into `~/.gitconfig` at boot, beside the credential helper the image already put there.

Three details are load-bearing:

- **The global config, not the clone.** A session's working trees are not all clones Zimmer made:
  `GitCloneService` clones the session's own, `ForkSessionService` `git init`s a scaffold for a fork
  with no source tree to copy, and an agent freely makes worktrees and scratch repos. One `[user]`
  section covers all of them — including whatever creates a working tree next — where a
  `git config --local` write covers exactly the call sites that remembered to make it.
- **Boot, not build.** An identity is per-deployment; a credential helper is not. Baking a name and
  an email into a public image would put this deployment's identity in a self-hoster's git history.
- **No default, and no half.** An unconfigured deployment gets nothing written and one line in the
  log naming both variables; a deployment that sets only one gets a warning and still nothing. A
  missing identity fails loudly at commit time and is recoverable — a *guessed* one lands silently in
  history and is not. That is the [limitation this
  leaves](/limitations/#a-deployment-that-configures-no-git-identity-still-cannot-commit).

Worth being explicit about what this settles rather than solves: **every agent commit is authored as
whatever identity you configure, with nothing in `git log` distinguishing it from a commit the human
typed.** Configuring the operator's own name and email — which is what the observed norm already was,
198 of the last 200 commits — makes that uniform and deliberate instead of rediscovered per session,
but it does not make agent authorship legible. A deployment that wants that separation should give
the sessions their own identity here; the mechanism does not care which you pick. Attribution *of a
push* is a different and still-open problem — every session shares one GitHub token
([#214](https://github.com/tadasant/zimmer/issues/214)).

## What reaches a session clone's `.env`

Every agent session's clone gets a `.env` (mode `0600`, gitignored) holding secrets from
`SecretsLoader.all` — the `mcp_secrets` block of the environment's encrypted credentials. That file is
loaded into the agent CLI's process environment by `CliSpawnEnv#load_env_file`, and on Claude Code the
stdio MCP servers the CLI spawns inherit it.

With [`ZIMMER_SECRETS_OUTSIDE_CLONE`](/sessions/spawning/#secrets-outside-the-clone-zimmer_secrets_outside_clone)
on, the same scoped secrets are written to `session.env` in the session's secrets directory, outside
the clone, and reach the process environment the same way. The clone's `.env` keeps only lines
Zimmer does not manage, and is removed when none are left.

**It is not the whole bundle.** A session gets the secrets *its own artifacts declare*, computed by
`SessionSecretScope`:

| Source | What it contributes |
| --- | --- |
| Every MCP server the session has selected — explicit and plugin-bundled (`Session#user_selected_mcp_servers`) | every `${VAR}` in the catalog entry: `ServersConfig::Server#required_variables` + `#optional_variables` |
| Every catalog skill and hook the session carries | every `$VAR` / `${VAR}` that appears in the artifact's own files, **intersected** with the names Zimmer holds |
| `ZIMMER_SESSION_ENV_EXTRA_KEYS` | the names it lists, same intersection |

Three things are deliberately outside it. **Auto-injected Zimmer servers** do not count: the self-session server is injected into every session and authenticates with `${ZIMMER_PROD_API_KEY}`, a key to Zimmer's whole API, which Zimmer resolves straight into that entry's own header — counting it would hand the key to every clone's shell for no reason. **References** are not scanned — they are prose Zimmer injects
for context, and the secrets references alone name three dozen credentials in passing, so scanning them
would put most of the bundle back. And a name mentioned in prose **without a `$`** does not count:
"set `GITHUB_PERSONAL_ACCESS_TOKEN`" is talking about the variable, `$GITHUB_PERSONAL_ACCESS_TOKEN` is
using it.

Nothing in the bundle is needed by a clone for a reason no artifact states. A clone runs `bin/rails`
off `config/database.yml` and the image's master key, not off `mcp_secrets`; a session with no servers,
skills or hooks gets a `.env` with no secrets in it.

The file is rewritten by `SessionEnvFile` on **every runtime-config prepare** — the session's next
turn, a restart, a fork, an unarchive — and on the job-retry path that reuses a clone without
preparing it. Clones that existed before scoping shipped were narrowed in place by the
`ScopeExistingCloneEnvFiles` [post-deploy task](/operate/deploying/#one-time-post-deploy-tasks). That is what keeps it in
step with [`Sessions::UpdateCatalogSelection`](/sessions/lifecycle/), which persists a new server list
and deliberately regenerates nothing on the grounds that the next prepare will. Lines Zimmer does not
manage are carried over verbatim, so an operator's `ELICITATION_REQUEST_URL` or `PARALLEL_WORKERS`
override in a clone `.env` survives the rewrite.

### Getting back a credential a narrowing took away

Smallest blast radius first:

1. **Per session** — attach the MCP server that declares the variable (the Servers picker, `PATCH
   /api/v1/sessions/:id/mcp_servers`, or the `change_mcp_servers` MCP tool). The `.env` is rewritten on
   the session's next turn.
2. **Fleet-wide, one variable** — `ZIMMER_SESSION_ENV_EXTRA_KEYS=A,B` in the deploy config.
3. **Fleet-wide, everything** — `ZIMMER_SESSION_ENV_SCOPE=all`: every clone gets the whole bundle
   again. One deploy-time variable, no code change, no shell on the box.

A catalog Zimmer cannot read fails **closed** — fewer keys, not more. A broken catalog silently
restoring the whole bundle is the failure mode this is built to avoid.

## Where secrets end up that they shouldn't

:::caution[The Tailscale auth key is in the droplet's `user_data`]
The app secrets — `SECRET_KEY_BASE`, the database password, the GHCR token — now flow through Kamal's
`env.secret` from GitHub Actions, **not** through cloud-init. What cloud-init still interpolates into
`user_data` is the `tailscale_auth_key` (plus the deploy public key and, optionally, the SSH host
key).

`user_data` is readable from the DigitalOcean metadata service by anything on the box, including every
agent process Zimmer spawns. That is why the staging deploy mints a single-use, one-hour key from the
OAuth client rather than baking in the client secret or a long-lived key: by the time anything on the
box reads it, it has been spent at first boot or has expired.
:::

:::danger[Nothing is encrypted at rest in the database]
No model declares `encrypts`; there is no `active_record.encryption` config. Anthropic and OpenAI
refresh tokens, MCP OAuth access and refresh tokens, client secrets, and PKCE verifiers are all
plaintext columns — and the [`/supervisor` panel](/auth/overview/) renders the MCP and X tokens in
its edit forms with no credential in front of it, like the rest of the web UI. The perimeter is the
only wall. ([#43](https://github.com/tadasant/zimmer/issues/43))
:::

## App env vars

`API_KEYS` and `APP_HOST` are set by Kamal (`config/deploy.staging.yml`), so the REST API works and
MCP OAuth callbacks resolve to the real host. `RAILS_MASTER_KEY` is set too, from the
`STAGING_RAILS_MASTER_KEY` secret — it decrypts the committed `config/credentials/staging.yml.enc`,
which is what makes `mcp_secrets` (and therefore Slack) work on staging. It stays
[optional, and degrades silently when absent](/limitations/#rails_master_key-is-optional-on-staging-and-silently-degrades-when-absent).

The staging database is a Postgres accessory container Kamal runs on the droplet — nothing external
to provision. A self-hosted production deployment supplies its own database (Terraform can reference
an existing cluster as a read-only data source rather than creating it); that lives in your own
private infrastructure, out of scope for these docs.

## Tailscale ACLs

The droplet joins the tailnet with `--hostname zimmer` (or `zimmer-staging`) and `--ssh`. MagicDNS then
gives you `http://zimmer`.

**The ACL is the only thing bounding who may scrape host metrics.** With
[`node_exporter_enabled`](#terraform-variables) on, `:9100` serves node_exporter with no TLS and no
auth, exactly as `:80` serves the app — so any peer the ACL lets reach this node can read host
telemetry from it. If that matters for your tailnet, scope it there; nothing in the Terraform module
does.

**CI reaches the droplet as `tag:zimmer-ci`.** Every staging deploy step that touches the box —
Kamal, the password-expiry repair, the SSH-identity converge, the cert push — goes over tailnet `:22`,
which is Tailscale SSH. So the policy needs two things for the runner: a grant from `tag:zimmer-ci`
to `tag:zimmer-staging`, and an `ssh` rule with `action: accept`, `src: ["tag:zimmer-ci"]`,
`dst: ["tag:zimmer-staging"]`, `users: ["root"]`. The droplet's own tag needs no `ssh` rule, and
must not get one for CI's sake: the CI OAuth client is a separate client that owns `tag:zimmer-ci`.

## Remote Terraform state (DigitalOcean Spaces)

State lives in a **DigitalOcean Spaces** bucket (`zimmer-tfstate`) via the S3-compatible backend, with
S3-native locking (`use_lockfile`, Terraform ≥ 1.10 — Spaces has no DynamoDB). The backend block in
`main.tf` is deliberately empty; each environment supplies bucket/key/endpoint through
`-backend-config=backend.<env>.hcl`, which is what keeps `main.tf` byte-identical to the production
mirror.

```bash
terraform init -input=false -backend-config=backend.staging.hcl
```

The Spaces access keys are passed as `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` (the
`SPACES_ACCESS_KEY_ID` / `SPACES_SECRET_ACCESS_KEY` Actions secrets).

This is what lets `apply` **converge**. Previously state evaporated with the CI runner, so the deploy
had to hand-reap the droplet and firewall through the DigitalOcean API before every run, `apply` could
never reconcile, `terraform destroy` never worked properly, and `manage_project` had to default to
`false` because an account-unique project name would 409 on a re-run. All of that is gone:
teardown is a real `terraform destroy`, and there are no reap loops. (`manage_project` stays `false`:
a pre-existing DO project 409s on its account-unique name, and importing one is not worth it.)

## Hostname stability

Because the droplet is now persistent, a rebuild is rare — which is the main reason its identity stops
drifting. Two things pin it when a rebuild does happen:

- **`digitalocean_reserved_ip`** is a separate resource, so the public IP survives a droplet rebuild
  (the droplet itself is deliberately *not* `create_before_destroy` — the tailnet hostname is fixed).
- **`ssh_host_ed25519_key`** (optional; empty on staging) pins the SSH **host key**, so a rebuild does
  not invalidate an SSH client's `known_hosts`. Without it, every re-provision rotates the host key and
  breaks anything keyed to it. cloud-init installs it through its `ssh` module's `ssh_keys`, not
  `write_files`: that module deletes every host key on first boot before it writes the ones it was
  handed, so a key written earlier by `write_files` is replaced, and the droplet presents a key nobody
  pinned. The RSA and ECDSA host keys are still generated fresh on each box. Like the rest of
  `user_data`, it takes effect only when a droplet is created.

`scripts/tailnet-reap-node.sh` deletes the stale tailnet node so the MagicDNS name doesn't drift to
`zimmer-staging-1`, `-2`, …

:::caution[It silently no-ops when `TS_API_CLIENT_*` are unset]
And then the name *does* drift. The health check compensates by trying **every** online peer named
`zimmer-staging` — which works, but means you can end up with a pile of dead nodes in your tailnet and
no error telling you. ([#123](https://github.com/tadasant/zimmer/issues/123))
:::
