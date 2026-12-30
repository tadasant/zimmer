---
title: Deploying
description: The topology, the Docker images, and the GitHub Actions workflows behind a Kamal deploy onto a persistent, Tailscale-only droplet.
sidebar:
  order: 1
---

Zimmer deploys with [Kamal](https://kamal-deploy.org/) onto a single DigitalOcean droplet, reachable
only over Tailscale. Terraform bootstraps the box (Docker, Tailscale, Caddy, the deploy key); Kamal
owns the app stack — a `web` role and a `worker` role, with durable named volumes. There is no
Kubernetes, no load balancer, and no HA. TLS is optional and off by default — setting `var.domain`
adds a tailnet-only HTTPS front door (see [below](#custom-domain-https-over-the-tailnet)). An
[optional Cloudflare edge](#optional-cloudflare-edge) can serve that domain to the internet through an
outbound-only tunnel, still with no public port open.

These docs cover the **staging** deployment, which is the one this repo operates. A production
deployment is self-hosted and lives in your own private infrastructure — the `config/deploy.yml` /
`config/deploy.production.yml` and `.kamal/secrets.production` here are public-safe templates, but the
production environment (its DNS, its database, its secrets, and the workflow that drives it) is out of
scope for these docs.

## The topology

```mermaid
flowchart TB
    subgraph do["DigitalOcean"]
        subgraph droplet["Droplet: zimmer-staging (ubuntu-24-04, s-2vcpu-4gb preferred, nyc3)"]
            subgraph kamal["Kamal (config/deploy.yml + deploy.staging.yml)"]
                WEB["web<br/>ghcr.io/tadasant/zimmer<br/>bin/thrust bin/rails server<br/>:80 via kamal-proxy"]
                WRK["worker<br/>bundle exec good_job start<br/>(no published port)"]
                RDS["redis:7 accessory<br/>(cache only)"]
                DBS["postgres:16 accessory<br/>(staging DB)"]
                VOL[("named volumes<br/>zimmer_data · claude_home · codex_home<br/>pi_home · gh_config · claude_local")]
            end
            TS["tailscaled<br/>MagicDNS: zimmer-staging"]
        end
        FW["Firewall<br/>inbound: 41641/udp ONLY<br/>NO public TCP at all — not even SSH"]
    end

    GH["GHCR<br/>ghcr.io/tadasant/zimmer<br/>ghcr.io/tadasant/zimmer-base"]
    U["You (on the tailnet)"]

    GH -->|"kamal deploy"| WEB
    GH -->|"kamal deploy"| WRK
    WEB --> RDS
    WEB --> DBS
    WRK --> DBS
    WEB -.- VOL
    WRK -.- VOL
    U -->|"http://zimmer-staging (tailnet only)"| WEB
    FW -.-> droplet
```

By default there is no TLS. The web container serves plain HTTP on :80 behind kamal-proxy, and
`production.rb` sets `assume_ssl` and `force_ssl`, which works *only* because `assume_ssl` makes Rails
pretend the request arrived over TLS. The actual encryption is WireGuard, via Tailscale. A future
*public* ingress would break this subtly and badly.

Setting `var.domain` adds a real HTTPS front door (see below), still tailnet-only, which makes
`assume_ssl` true in reality.

## Custom-domain HTTPS over the tailnet

Plain HTTP with `assume_ssl` is a known sharp edge: because Rails computes `https://` origins that
never match the browser's `http://`, every CSRF-protected form POST 422s and every ActionCable upgrade
is rejected. Setting `var.domain` (e.g. `zimmer.tadasant.com`) fixes this class at the source by putting
a genuine cert on a custom name — while staying reachable only over the tailnet.

The trick is that TLS behind a tailnet is awkward: the firewall opens no public 80/443, so ACME
HTTP-01/TLS-ALPN-01 can't work — only DNS-01 can. On-box renewal would mean parking a Cloudflare token
on the droplet, so the work is split so the box holds no DNS credential:

```mermaid
flowchart LR
    subgraph droplet["Droplet (gated on var.domain)"]
        CADDY["caddy:2 on :443<br/>plugin-less, NO ACME<br/>serves /opt/zimmer/certs/{cert,key}.pem<br/>proxies to app"]
        APP2["app on :80<br/>(unchanged)"]
        CADDY --> APP2
    end
    subgraph ci["GitHub Actions — domain-cert-*.yml"]
        SH["scripts/domain-cert.sh<br/>ACME DNS-01 via Cloudflare<br/>weekly, no-op unless cert missing/<30d"]
    end
    CF[("Cloudflare DNS<br/>A record → tailnet IP (100.x)")]
    SH -->|"upsert A record"| CF
    SH -->|"push cert over tailscale ssh<br/>+ restart caddy"| CADDY
    U["Tailnet peer"] -->|"https://zimmer.tadasant.com"| CADDY
```

- **On the droplet** (`cloud-init.yaml.tftpl`, only when `var.domain` is set): a stock, plugin-less
  `caddy:2` container on `:443` that does no ACME. It serves the cert files at
  `/opt/zimmer/certs/{cert,key}.pem` and reverse-proxies to the app. The app keeps publishing `:80`, so
  the MagicDNS `http://…` path is unchanged and a Caddy misconfig can't take the box down. A self-signed
  placeholder is written at boot so Caddy can start before the real cert arrives.
- **In CI** (`scripts/domain-cert.sh`, run by `domain-cert-staging.yml`): discovers the droplet's tailnet
  IP, upserts a Cloudflare `domain → tailnet IP (100.x)` A record, issues/renews the Let's Encrypt cert
  via ACME DNS-01 through Cloudflare, pushes only the cert onto the box over `tailscale ssh`, and
  restarts Caddy (the Caddyfile sets `admin off`, so there's no live-reload endpoint — a restart re-reads
  the bind-mounted files). The Cloudflare token lives only in GitHub Actions.

The A record points at the **tailnet IP**, so tailnet peers resolve and reach it while everyone else
gets an unroutable address — same tailnet-only exposure as the MagicDNS name, now with a real cert.

On a droplet [without Tailscale](/operate/provisioning/#running-without-tailscale), pass
`CERT_HOST_IP` (the droplet's address) and `CERT_SSH_KEY` instead of `TS_HOST`. The script SSHes
there as root with that key, and it never touches DNS: the Cloudflare edge's tunnel owns the name,
and a public A record would point at a box that admits no TCP. Its final check runs `curl` on the
box against its own Caddy, because the runner's firewall rule is `:22` only. `CERT_HOST_IP` without
`CERT_SSH_KEY` fails before doing anything. Set `CERT_KNOWN_HOSTS` to a known_hosts file to make it
verify the droplet's host key, which matters once that SSH crosses the public internet.

:::note[Turning it on]
Mint a Cloudflare API token scoped to `Zone:DNS:Edit + Zone:Zone:Read` on the parent zone only, add it
as the `CLOUDFLARE_API_TOKEN` Actions secret (on staging → `tadasant/zimmer`; on production →
your private production repo), add the ACME account's contact address as the `ACME_EMAIL` secret (lego will
not register without one; a secret rather than a literal because a public repo's workflow logs are public), set `domain` in the environment's tfvars, deploy, then run the
`domain-cert-*` workflow once (`workflow_dispatch`) to issue the first cert. The weekly schedule renews
thereafter — a no-op unless the cert is missing, self-signed, wrong-name, or within 30 days of expiry, so
it issues only ~every 60 days. `domain=""` renders byte-identically to the plain-HTTP setup, so existing
deployments are unaffected.
:::

:::caution[Certs persist across image upgrades; a droplet replacement drops them]
Certs live in a host directory, so they persist across image auto-upgrades (container recreate). A
droplet **replacement** (a fresh `provision`) drops them; the next `domain-cert-*` run re-registers the A
record and re-issues.
:::

## Optional Cloudflare edge

Off by default. With it on, the custom domain is served to the internet through a [Cloudflare
Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/), with
[Cloudflare Access](https://developers.cloudflare.com/cloudflare-one/policies/access/) in front of it
and Zimmer's own sign-in behind it. The firewall does not change: the droplet still admits no public
TCP at all, because the connector dials **out** to Cloudflare and serves the hostname over that
connection. Tailscale stays for everything that is not a browser. That covers SSH, Kamal deploys, the
metrics exporter, and CI's health checks on `http://<tailnet-ip>/up`.

```mermaid
flowchart LR
    B["Browser"] -->|"https://zimmer.example.com"| EDGE["Cloudflare edge<br/>Access policy"]
    EDGE -->|"tunnel (outbound from the box)"| CFD
    subgraph droplet["Droplet (firewall: 41641/udp only)"]
        CFD["zimmer-cloudflared<br/>--network host"]
        KP["kamal-proxy :8080"]
        CADDY["Caddy :80 / :443<br/>(tailnet + on-box)"]
        WEB["web"]
        WRK["worker<br/>(agent sessions)"]
        CFD -->|"http://localhost:8080"| KP
        CADDY --> KP
        KP --> WEB
        WRK -->|"https://zimmer.example.com/mcp<br/>pinned to tailnet address"| CADDY
    end
    T["Tailnet peer"] -->|"tailnet IP"| CADDY
```

It has three parts, and each is off until a deploy turns it on.

### 1. The connector: `scripts/install-cloudflared.sh`

The deploy runs this converge on every deploy. Given `CLOUDFLARE_TUNNEL_TOKEN`, it runs the pinned
`cloudflare/cloudflared` image as `zimmer-cloudflared`, with `--network host` and `restart:
unless-stopped`, the same shape as Caddy. The token is the one the Cloudflare dashboard gives a
**remotely-managed** tunnel. The script then polls cloudflared's `/ready` on host loopback
(`127.0.0.1:20241`), which answers 200 only while a tunnel connection is registered, and fails the deploy
if none appears. That check runs on every deploy, including one that changed nothing, so a tunnel that has
lost its connections is caught. With the token empty the script changes nothing.
`ZIMMER_CLOUDFLARED_REMOVE=1` with an empty token is the only thing that takes a connector down. On
staging that is the `remove_cloudflared` input of **Deploy staging**.

It is idempotent. Same token and same image pin means a no-op that leaves the running tunnel alone. A
rotated token, or a bumped `IMAGE=` in the script, recreates the connector on the next deploy. That is
also how a long-lived droplet gets updated. Production reconciles its droplet rather than recreating it,
so cloud-init could never deliver this; the deploy does.

**The token is deliberately not a Terraform variable.** Anything Terraform renders into cloud-init lands
in `user_data`, and [`user_data` is readable from the metadata
service](/operate/provisioning/#where-secrets-end-up-that-they-shouldnt) by every process on the box,
including every agent session. A tunnel token lets whoever holds it run a second connector for the same
tunnel, and Cloudflare load-balances real, already-authenticated requests onto it. So the token travels
over SSH stdin into `/etc/zimmer/cloudflared/token`. That file is mode `0400`, owned by the image's
nonroot uid, and sits outside `/opt/zimmer`, which production bind-mounts parts of into the app
containers. cloudflared reads it with `--token-file`, so it never appears in `docker inspect`.
`test/infra/cloudflared_test.rb` fails the build if a token turns up in `main.tf` or the cloud-init
template, or if any Kamal mount overlaps the token directory.

### 2. The tunnel's origin is `http://localhost:8080` (kamal-proxy), not Caddy

Point the tunnel's public hostname at **`http://localhost:8080`**. Of the two candidates, it is the
one that keeps the client's address:

- **Caddy replaces `X-Forwarded-For`** with the peer it saw. Behind the tunnel, that peer is
  cloudflared on `localhost`, so every request would reach Rails looking like it came from the box.
  That holds for an `https://localhost:443` origin as much as for `:80`, and its cost is concrete:
  the Quick Router rate limit becomes one bucket shared by every client, and every refusal log line
  names `127.0.0.1`.
  Caddy can be told to trust its peer, but its Caddyfile is cloud-init-only and
  [never reaches a running droplet](/limitations/#user_data-is-frozen-so-the-deploy-key-and-the-caddyfile-cant-be-updated-in-place).
- **kamal-proxy appends.** With `ssl: false`, `forward_headers` defaults on, so the edge's header
  survives with kamal-proxy's docker peer added at the end. TLS terminates at the edge, and the hop from
  cloudflared to kamal-proxy is host loopback. Health-gated container swaps still apply.

The header shape was checked end to end through a real Cloudflare edge, cloudflared 2026.10.0 and
kamal-proxy v0.9.2. A client that sent `X-Forwarded-For: 10.9.9.9, 6.6.6.6` arrived as
`10.9.9.9, 6.6.6.6,<client>, 172.x.0.1`. The edge **appends** the address it saw, so a forged entry
always sits to its left. Rails' `remote_ip` takes the right-most entry that is not a private or loopback
proxy, which is the edge's. So the Quick Router rate limit and every "refused from <ip>" log line,
including web sign-in's, key on the real client, with no Cloudflare-specific code.

**Zimmer does not read `CF-Connecting-IP`, on purpose.** The tailnet path goes through Caddy, which
passes that header through from any tailnet client untouched, so trusting it would let a tailnet peer
choose its own address. `X-Forwarded-For` is safe on both paths: Caddy overwrites it on the tailnet path,
and the edge appends to it on the tunnel path. A third path is narrower but real: kamal-proxy
publishes `:8080` on every interface, so a tailnet peer can skip Caddy and forge `X-Forwarded-For`
itself. That has always been true. It reaches only the tailnet, and Tailscale ACLs decide who that is. `test/integration/client_ip_behind_cloudflare_test.rb`
pins all three cases.

**A client-sent `Forwarded` or `Client-Ip` header is dropped before Rails reads it.** No proxy on
either path sets one. `ActionDispatch::RemoteIp` cross-checks both against `X-Forwarded-For`, and
since Rails 8.1.4.1 that includes `Forwarded`. When they disagree it raises `IpSpoofAttackError`, and
it does so from the request logger, outside `ShowExceptions`, so a forged header would turn any
request into a bare 500. The `StripClientAddressHeaders` middleware, which sits before `RemoteIp`,
deletes both headers. The address is then always the one the proxies appended to `X-Forwarded-For`.

### 3. Keep the box's own traffic on the box: `ZIMMER_PIN_DOMAIN_TO_HOST`

Agent sessions call Zimmer at `https://<domain>/mcp`. Once public DNS points the domain at Cloudflare,
that call would leave the box and meet Cloudflare Access, which a session cannot pass. Set
`ZIMMER_PIN_DOMAIN_TO_HOST=<domain>` in the environment `kamal deploy` runs in, and `config/deploy.yml`
adds `--add-host <domain>:<deploy-host-address>` to both the web and the worker containers. The address
comes from the one populated deploy-host variable (`PRODUCTION_HOST` or `STAGING_HOST`), and can be
set explicitly with `ZIMMER_PIN_DOMAIN_TO_ADDRESS`. It must be an IP address. The name then resolves
to the host's tailnet address, where Caddy listens on `:443` and serves the domain's own certificate,
so TLS still validates. Unset, nothing is added. Staging sets it on every deploy and then proves it
from inside the worker: the name resolves to the staging host, and `https://<domain>/up` answers 200
through it.

The target is deliberately not Docker's `host-gateway` token. Docker resolves that token to the
default `docker0` gateway, while Kamal attaches app containers to a separate `kamal` bridge. On a
host with no containers on `docker0`, that interface is down and the pinned connection is refused.

### Turning it on

1. **Cloudflare side** (not in this repo): create a remotely-managed tunnel, add a public hostname
   `<domain>` → `http://localhost:8080`, and put an Access application on the hostname. Anything that is
   not a browser needs its own Access policy: a service token, or a bypass for specific paths. That
   includes REST API clients, remote MCP clients and inbound webhooks.
2. **Deploy side**, in the same deploy:
   - pass the token to `scripts/install-cloudflared.sh <host>` as `CLOUDFLARE_TUNNEL_TOKEN` (staging:
     the `STAGING_CLOUDFLARE_TUNNEL_TOKEN` secret, already wired);
   - export `ZIMMER_PIN_DOMAIN_TO_HOST=<domain>` for `kamal deploy`;
   - keep running `scripts/domain-cert.sh` as before. It reads the live DNS record: when `<domain>`
     is a CNAME to `*.cfargotunnel.com`, it leaves DNS alone instead of upserting the tailnet A record.
     The upsert would otherwise fail every week. The certificate is still needed, because Caddy keeps
     serving it to tailnet peers and to the pinned containers. The script's final check uses
     `--resolve` against the tailnet IP, so it tests this box's Caddy and not the edge.
3. **DNS**: once the connector reports registered, let the tunnel's hostname replace the tailnet A
   record.

Nothing in the app changes. The hostname stays the same, so `APP_HOST`, OAuth callbacks and
[the Host allow-list](#the-host-allow-list) need nothing. `assume_ssl` and `force_ssl` already treat every request as HTTPS, so
cookies stay `Secure`, and the edge sends `X-Forwarded-Proto: https` regardless.

To turn it off, run the converge once with an empty token and `ZIMMER_CLOUDFLARED_REMOVE=1`, delete
the tunnel's CNAME (the next `domain-cert` run puts the tailnet A record back), and unset
`ZIMMER_PIN_DOMAIN_TO_HOST`.

## How long a request may take

A request to the web passes up to five hops, and the shortest timeout among them wins:

| Hop | Limit | Where it is set |
| --- | --- | --- |
| Cloudflare edge (when it is on) | 100s, and a Free or Pro zone cannot raise it | Cloudflare |
| Caddy, the host's TLS front door | none set (`reverse_proxy localhost:8080`) | `infra/terraform/cloud-init.yaml.tftpl` |
| kamal-proxy | 100s (`proxy.response_timeout`; Kamal's default is 30) | `config/deploy.yml` |
| Thruster, in front of Puma | 100s (`THRUSTER_HTTP_WRITE_TIMEOUT`; Thruster's default is 30) | `config/deploy.yml` |
| Puma | none: a request runs until it finishes, even after a proxy gave up on it | — |

The two 100s settings exist for MCP's [`sync: true`](/extend/mcp-server/#sync-true-one-call-and-the-answer-inline),
which holds a tool call open while a session answers: 55 seconds by default, 90 at most. Everything else should
still answer well inside 30 seconds. Raising the proxies does not lengthen how long Puma works on a
request, because Puma never stopped at the proxy's limit. It only lets a slow answer reach the client
instead of a 504. `test/config/kamal_deploy_config_test.rb` checks that both settings stay above the
sync ceiling.

## The Host allow-list

Production and staging turn on Rails' Host authorization (`config.hosts`), which refuses a request
whose `Host` or `X-Forwarded-Host` the deployment does not answer to with an empty `403`. That stops
DNS rebinding against a tailnet peer's browser, and it stops a forged `Host` from reaching anything
that builds a URL from the request. `AllowedHosts` builds the list at boot from the process
environment, because `config/environments/*.rb` runs before the secret store can be reached. Each
Host the deployment actually receives, and what admits it:

| Who | Host | Admitted by |
| --- | --- | --- |
| Browsers via Cloudflare, the host Caddy on `:443`, on-box sessions [pinned to the domain](#3-keep-the-boxs-own-traffic-on-the-box-zimmer_pin_domain_to_host) | `zimmer.tadasant.com` | the host of `ZIMMER_PROD_BASE_URL` / `ZIMMER_STAGING_BASE_URL`, and of `APP_HOST` |
| Deploy health checks and smoke tests (`http://<tailnet-ip>/up/deep`, `/`, `/cable` through Caddy `:80`) | `100.x.y.z` | any IP literal, v4 or v6 |
| A person on the tailnet using `http://<tailnet-hostname>/` | `zimmer`, `zimmer.<tailnet>.ts.net`, and `zimmer-1` (Tailscale's name for a rebuilt droplet while the stale node holds `zimmer`) | `ZIMMER_TAILNET_HOSTNAME`, set in `config/deploy.{production,staging}.yml` |
| `curl localhost:8080` on the box | `localhost` | always |
| kamal-proxy's health gate | the container's own address | nothing: `/up` is excluded from the check |
| Anything else, such as a second public hostname | | `ZIMMER_ALLOWED_HOSTS` |

The list is read from the process environment, not the secret chain, so a base URL set only in the
Parameter Store moves the links and the OAuth issuer but not the list. Name that host in
`ZIMMER_ALLOWED_HOSTS` as well.

A request on a second hostname gets links to the base URL's host, not its own. The session, outcome
and transcript links that MCP tools return, and the session links in the plugin-trigger and
work-backlog REST responses, are built from `ZIMMER_PROD_BASE_URL` / `ZIMMER_STAGING_BASE_URL`
whenever it is set, so an edge that routes only `/mcp` still hands out links that open. With no base
URL configured, those links use the host the request arrived on.

Admitting every IP literal costs nothing: an IP cannot be a DNS-rebinding target, and Cloudflare only
routes hostnames it has a record for. Staging's domain is not on production's list, and production's
is not on staging's.

**Break-glass:** if a legitimate Host is ever refused, set `ZIMMER_ALLOWED_HOSTS=*` in the
environment `kamal deploy` runs in and redeploy, and the check is off. On staging that is the
`ZIMMER_ALLOWED_HOSTS` repository variable, which `Deploy staging` passes through. The production
deploy lives in the private companion repo and has to pass it the same way. A deployment that configured no hostname at all
also leaves it off, because an allow-list with no domain in it would refuse every real visitor. The
refused Host is logged at ERROR as `[ActionDispatch::HostAuthorization::DefaultResponseApp] Blocked hosts: …`.
`assume_ssl` and `force_ssl` are unaffected. Host authorization runs before the SSL middleware, so a
forged Host gets a `403`, not an https redirect to itself.

The iOS app's host (`zimmer-app.tadasant.com`) and the native-app MCP host (`zimmer-mcp.tadasant.com`)
need no entry here. The edge rewrites their Host to the main domain before the request reaches Rails.

### The iOS app's edge audience

`GET /native/access-handoff` refuses every Cloudflare Access assertion until `ZIMMER_NATIVE_ACCESS_AUD`
names the native app's Access audience tag, the edge Terraform's `native_app_access_aud` output. See
[the iOS app](/extend/ios-app/#signing-in). Both Kamal configs read it from the environment
`kamal deploy` runs in, the way `ZIMMER_ALLOWED_HOSTS` is read. On staging, `Deploy staging` passes
the `ZIMMER_NATIVE_ACCESS_AUD` repository variable through. The production deploy lives in the
private companion repo and has to pass it the same way. It is not a secret.

### The iOS app's universal links

`GET /.well-known/apple-app-site-association` is a 404 until `ZIMMER_IOS_APPLE_TEAM_ID` names the
Apple Team ID that signs the iOS app; `ZIMMER_IOS_BUNDLE_ID` overrides its bundle id for a fork. See
[the iOS app](/extend/ios-app/#deployments). Both Kamal configs read them from the deploy's
environment. On staging, `Deploy staging` passes the repository variables of the same names. The
production deploy lives in the private companion repo and has to pass them the same way. Neither is a
secret. Apple's CDN fetches the file anonymously, so an edge that gates the whole host needs an open
bypass for that one path.

## Background jobs and durable state

`config/environments/production.rb` sets `good_job.execution_mode = :external`, which requires a
separate `bundle exec good_job start` process. Kamal runs exactly that as a dedicated **`worker`**
role (`config/deploy.staging.yml`), alongside the `web` role — so cron, pollers, orphan cleanup,
token refresh, and catalog refresh all run. The deploy workflow asserts the worker container is up
before it reports success.

On **staging** the worker role also runs under the `sysbox-runc` runtime as container-root, so agent
sessions get their own Docker daemon inside it and can use `.agent-containers/`. `Deploy staging`
carries a `nested_docker` dispatch input, **on by default**; unchecking it deploys the worker under
plain `runc` as uid 1000, which is the rollback. The workflow preflights the droplet for sysbox before
the cutover and verifies the running worker after it. Production is unaffected and still defaults off —
see [Nested Docker for agent sessions](/operate/nested-docker/).

Both roles mount the same durable named volumes, so state survives a deploy and a container recreate:

- `zimmer_data` → `/home/rails/.zimmer` — the clones (`~/.zimmer/clones`), scratch, and every
  Claude session's own `CLAUDE_CONFIG_DIR` (`~/.zimmer/claude-config/<session_id>`), which is
  the only credential file a Claude session reads and holds `mcpOAuth` and nothing else
  ([the DB owns the chain](/auth/harness/#session-scoped-credentials-the-db-owns-the-chain)).
- `claude_home` → `~/.claude` — Claude Code's transcripts (`projects/`), which every
  per-session config dir symlinks back to. No subscription credential lives here any more.
- `codex_home` → `~/.codex` (`CODEX_HOME`) — Codex's rollout transcripts, `auth.json`, and
  thread store.
- `pi_home` → `~/.pi/agent` (`PI_CODING_AGENT_DIR`) — Pi's credential and provider state
  (`auth.json`, `models.json`, `settings.json`). Its transcripts live in the session's own clone
  under `zimmer_data`.
- `gh_config` → `~/.config/gh` — the GitHub CLI's stored auth (from an interactive `gh auth login`).
  It is the fallback, used only while no GitHub token is seeded. Once one is, the durable credentials
  are per-owner fine-grained tokens (`GH_TOKEN`, `GH_TOKEN__<OWNER>`), resolved from the Parameter
  Store into the process environment on every boot and poll tick, so they survive a rebuild without
  anyone logging in again. A deploy never turns this on by itself: until a token is in the store, git
  and `gh` keep using the stored login. See [GitHub tokens: one per repository
  owner](/operate/provisioning/#github-tokens-one-per-repository-owner) for the cut-over order, and
  [Staging `gh` auth](/operate/provisioning/#staging-gh-auth-the-tadasant-test-account) for staging.
- `claude_local` → `~/.local` — where `bin/install-claude-code` writes.

No host Docker socket is bind-mounted into either role. The `docker` commands agent sessions and
`DockerCleanupJob` run reach the **inner** daemon `bin/docker-entrypoint` starts inside the worker
under sysbox — see [Nested Docker for agent sessions](/operate/nested-docker/).

### Where a mount is declared, and why that matters

The list above lives **once**, in `config/deploy.yml`, on both roles. `config/deploy.staging.yml`
and `config/deploy.production.yml` carry only what genuinely differs between the two destinations:
hosts, the worker's `memory:` cap, the nested-Docker `runtime`/`user` pair, and the `env` blocks.

That split is load-bearing, because of how Kamal merges the two files. `load_config_files` folds
the destination file over the base with ActiveSupport's `deep_merge!`, which recurses into
**hashes** and **replaces arrays**. So a destination that restates `volume:` does not add to the
shared list — it overrides it, and the next mount added to the base silently reaches the other
destination only. That is the shape of the bug
[`678f768`](https://github.com/tadasant/zimmer/commit/678f768) had to fix for `CODEX_HOME`: the
runtime home lived on the container layer, every deploy destroyed it, and the next `resume` failed
with "no rollout found".

**To add a mount everywhere, add it to `config/deploy.yml`. To add one for a single destination,
use that destination's top-level `volumes:` key** — Kamal appends it to every app role's
`docker run`, so it stacks with the shared list instead of replacing it. Production does exactly
that for its three `/opt/zimmer` bind mounts — the catalog and its encrypted credentials, both
delivered by `artifacts-sync-prod`, and the
[private extension](#an-extension-can-also-arrive-from-outside-the-image).
`test/config/kamal_deploy_config_test.rb` asserts the merged result for both destinations, so
getting this wrong fails CI rather than a deploy.

### Three memory caps, and what each one protects

The `worker` role carries a container `memory:` cap — 10g in production, 2g on staging — and it
protects the **host**. Uncapped, an overshoot in the only role that runs arbitrary work is a
global out-of-memory event: the kernel takes victims across every cgroup, sshd and Caddy lose
their working set, and the droplet stops answering. The cap relocates that kill into one cgroup,
at a moment the config chose. Both numbers are derived from their own droplet and are not
transferable between them; the reasoning is written out in the deploy files themselves.

Underneath it, `ZIMMER_SESSION_MEMORY_MAX_MB` gives **each agent session** its own cgroup and its
own `memory.max` — 4096 in production, 1024 on staging. That one protects the worker's own cgroup
from a single session inside it, which the container cap cannot: one runaway command used to be
able to spend the whole budget and let the kernel pick a victim by size rather than by blame
([#815](https://github.com/tadasant/zimmer/issues/815)). Setting it to `0` disables the bound,
which is the break-glass; changing it is a deploy, never a shell. It needs the nested-Docker worker.
Without one the variable limits nothing, `/health` says so, and
[sessions are killed before the worker](/sessions/spawning/#without-session-cgroups-sessions-are-killed-before-the-worker)
instead.

**Read "underneath" literally, because the natural misreading of it is that session memory has
moved out of the container's budget.** It has not. cgroup v2 is hierarchical: the per-session
cgroups live at `zimmer.sessions/sessions/shared/session-<id>`, *inside* the container's cgroup, so every
byte a session charges is charged to the container cap as well. The per-session bound catches
**one runaway** session; it creates no headroom and cannot stop N in-budget sessions from summing
over the cap — six sessions at 4 GiB is 24 GiB against 10g, which is why it is a runaway bound and
not an admission-control budget.

Between the two, `ZIMMER_SESSIONS_MEMORY_MAX_MB` caps **all sessions together** — 6144 in
production, 1024 on staging — on a `zimmer.sessions/sessions` pool cgroup that holds every
session cgroup and *not* the Rails worker. Per-session bounds do not sum to anything: eight
sessions each far inside their 4 GiB reached 8.7 GB between them, the container cap fired, and
the kernel killed `bundle exec good_job start` — the worker running every session on the box
([#981](https://github.com/tadasant/zimmer/issues/981)). The pool's number is chosen so that it
fires *before* the container cap does, leaving 4096 MB for the worker and the inner `dockerd`
that sit outside it; a pool sized without that margin would be decorative. `0` means no
aggregate cap, with per-session bounds left in force.

Inside that pool, `ZIMMER_NESTED_DOCKER_MEMORY_MAX_MB` caps **every nested container and
`docker build` step together** — 3072 in production, 768 on staging. Being in the pool is what
keeps a build from reaching the worker; this number keeps it from using up the whole pool
([#1899](https://github.com/tadasant/zimmer/issues/1899)). `0` means no cap of its own, with the
pool's still in force. See
[Nested Docker's memory is capped inside the sessions pool](/operate/nested-docker/#nested-dockers-memory-is-capped-inside-the-sessions-pool).

**The pool bounds the blast radius; it does not reduce the demand.** A pile-up still exhausts it,
and a session still dies — what changes is that the victim is a session process rather than the
GoodJob worker that runs all of them. The width of the `agents` lane
(`GOOD_JOB_AGENTS_THREADS`, 8) remains what limits how often that happens, and
`config/connection_budget.rb` carries the measurements behind that number — the CPU ones that
size it, and the memory ones it still has to fit.

**A one-off boost does not move any of these numbers.** One session can be given a larger
per-session limit for a few hours, but the extra memory comes out of the pool: everyone else is
capped together at what is left, and the pool, the container cap and the worker's margin stay
where they are. A boost bigger than the pool minus 1 GiB is a bigger pool, which means changing
`ZIMMER_SESSIONS_MEMORY_MAX_MB` here. See
[A one-off memory boost](/sessions/spawning/#a-one-off-memory-boost).

The mechanism, the sizing arguments, and what a session sees when either fires are in
[Each session gets its own memory bound](/sessions/spawning/#each-session-gets-its-own-memory-bound);
the deployments that get no bound at all are in
[Limitations](/limitations/#a-sessions-memory-bound-needs-the-nested-docker-worker).

## Running agent sessions as their own uid

`ZIMMER_SESSION_UID=1` runs each in-scope agent session as a Unix uid of its own, so a session can
no longer read the worker's environment (`/proc/<pid>/environ`), the app's credential files, or another
session's clone. It is **off by default**, and with the variable unset the rendered deploy config,
the entrypoint's commands and every spawn argv are exactly what they were before it existed. How it
works is in [Spawning](/sessions/spawning/#a-session-can-run-as-its-own-uid). What it does not
cover is in [Limitations](/limitations/#per-session-uids-are-opt-in-and-claude-code-only).

### The variables

| Variable | Default | What it does |
| --- | --- | --- |
| `ZIMMER_SESSION_UID` | unset | `1` turns isolation on. `0` keeps the root start without isolation, for a rollback deploy. Unset changes nothing. |
| `ZIMMER_SESSION_UID_ROOTS` | empty | Comma-separated agent roots to isolate. Empty means every root. Use one throwaway root for a canary. |
| `ZIMMER_SESSION_UID_DOCKER` | `0` | `1` gives isolated sessions the nested Docker socket. That voids the boundary, because the inner daemon will bind-mount any path in the container. |
| `ZIMMER_SESSION_UID_UNISOLATED_RUNTIMES` | empty | Comma-separated runtimes (`codex`, `pi`) to run as the app's user even though every root is isolated. Empty refuses them. It only matters when `ZIMMER_SESSION_UID_ROOTS` is empty. Each one listed gives up the boundary for the whole worker, because any session can start one. |
| `ZIMMER_SESSION_UID_MIN` / `_MAX` | `20000` / `49999` | The uid range. It has to fit inside the container's user namespace, which is ids 0–65535 under sysbox and Incus by default. The entrypoint warns if it does not. Keep the top below 50000: [script triggers](/sessions/script-triggers/#what-the-code-can-reach) run as 50000–65000, and refuse to run TypeScript if the ranges meet. |

All of them are read at deploy time by `config/deploy.production.yml` and `config/deploy.staging.yml`
and only rendered into the containers when `ZIMMER_SESSION_UID` is `0` or `1`. Either value also
starts **both** roles as container-root: web writes into session directories too (uploads, forks,
MCP OAuth re-injection), and needs the same capabilities. `bin/docker-entrypoint` drops each role
straight back to uid 1000. Under `1` the app keeps six ambient capabilities (`chown`,
`dac_override`, `fowner`, `kill`, `setgid`, `setuid`), and the worker writes a passwd entry for every
uid in the range.

Staging takes the same switch as a `deploy-staging.yml` input (`session_uid`: off, on, rollback, plus
`session_uid_roots`). Production's deploy environment is set in the private companion repo, so turning
it on there is a change in that repo, made by the root that owns production deploys.

### Turning it on

1. Deploy with `ZIMMER_SESSION_UID=1` and `ZIMMER_SESSION_UID_ROOTS=<one throwaway root>`. Sessions
   on every other root run as before, except that they no longer inherit the app's capabilities.
2. Start a session on that root. Its `/supervisor` page shows its `agent_uid`, and its log says
   `Session runs as uid N (SessionUid)`. A spawn that cannot be isolated fails with an error naming
   what is missing. It never quietly runs as uid 1000.
3. Widen `ZIMMER_SESSION_UID_ROOTS`, then clear it. Clearing it also turns off Codex and Pi, unless
   `ZIMMER_SESSION_UID_UNISOLATED_RUNTIMES` lists them. Before you do, check three things that would
   otherwise fail every time: the default runtime on the Settings page, any agent root whose
   `default_runtime` is one of them, and any trigger that names one. Each such start is refused with
   a message naming the setting. A trigger keeps reporting the failure each time it fires.

Existing sessions are safe to carry across. On the first isolated spawn the worker closes the app's
files to other users and hands the session's own directories to its uid. A session from before the
flag also has its Claude transcripts moved out of the shared tree into its own config directory, so
`--resume` keeps working.

### What the boundary covers, and what it does not yet

With `ZIMMER_SESSION_UID=1`, `ZIMMER_SESSION_UID_ROOTS` and `ZIMMER_SESSION_UID_UNISOLATED_RUNTIMES`
empty, and `ZIMMER_SESSION_UID_DOCKER` at `0`:

| A session cannot | Enforced by |
| --- | --- |
| Read the app's environment, files or credentials, or another session's | The kernel: a uid of its own, no capabilities, `no_new_privs` |
| Use the nested Docker daemon | No supplementary groups |
| Start a session that runs as the app's user, over REST, MCP or a trigger | The runtime refusal, at creation and again at spawn |
| Redirect what the app reads, writes or deletes in its clone, or what a prepare or a fork copies | `SessionUid::PathGuard`, and commands run as the session |
| Name one of the app's secrets in its own MCP config and have it filled in | `SessionUid::PrepareStage`: only catalog entries are resolved |
| Have the app clone a local repository, or pass git an option, through `git_root` | `GitCloneSource`, at creation and again at clone |
| Read another session's prompt or system prompt from its command line | Prompts travel on stdin and in files |
| List another session's temporary files, where the tool that made them uses `TMPDIR` | A private `TMPDIR` for each session |
| List another session's processes | `/proc` mounted `hidepid=2`, where the container can remount it |

Not covered yet:

- **Codex and Pi.** They are refused rather than isolated. Permitting one brings the gap back.
- **Every session holds a Zimmer API key** with that key's whole REST and MCP surface. The boundary
  stops it getting the app's user, not reading or messaging other sessions through the API.
- **`/proc` on a container that can't remount it**, which is any worker not under sysbox. The worker
  checks by looking at `/proc` as a session would. It logs `[SessionProcessHiding] active` or
  `NOT active` within a couple of minutes of booting, and `process_hiding_health` in
  `GET /api/v1/health` carries the current answer. Without it, sessions still see each other's process names, flags,
  working directories in argv, and session ids.
- **The network.** Sessions share the worker's network, so anything listening there without a
  password answers them.
- The rest, in
  [Limitations](/limitations/#per-session-uids-are-opt-in-and-claude-code-only).

### Rolling it back

Deploy with `ZIMMER_SESSION_UID=0`: set it to `0`, don't unset it. The containers still start as
root, so the worker's reclaim sweep hands every file a session uid owns back to uid 1000 at boot.
Sessions that ran isolated then resume as the app's uid. On production nested Docker already starts
the worker as root, so unsetting the variable also works there. On a deployment without nested
Docker an unset variable starts the worker as uid 1000. Nothing then chowns the files back, and
those sessions can't read their own clones. After one deploy at `0`, unsetting is safe.

The modes the worker tightened (and web, the first time it runs git in an isolated session's clone,
as when it prepares an unarchive) — `/home/rails` at 0711, the app's files at 0700 or 0600 — all still
let uid 1000 in, so nothing else needs undoing.

## Agent roots without built-in tools

Some agent roots only read and report through MCP servers. `ZIMMER_NO_BUILTIN_TOOLS_ROOTS` names
them, comma-separated, and their sessions start with no shell, no file access and no web tools. They
get the MCP servers attached to the session and the ones Zimmer injects, and no others: a server in
the repository's own `.mcp.json` is dropped.

It is **unset by default**, and unset changes nothing. `config/deploy.production.yml` and
`config/deploy.staging.yml` pass it to both roles when the deploy environment sets it; staging's
workflow takes it from the `STAGING_NO_BUILTIN_TOOLS_ROOTS` repository variable. It is an environment
variable so that no session can change it through Zimmer's API.

It holds for every process Zimmer starts for the session: the first one, every resume, retry and
restart, a fork, and the [warm router process](/sessions/spawning/#the-warm-router-process). Only
Claude Code can be started this way. On a named root, Codex and Pi are refused, both when a session
is created and when one that already exists tries to start.

To turn it on:

1. Deploy with the variable set to the root's name as the catalog has it. A name that matches no root
   takes tools from nobody, and only the application log says so, so check the next step.
2. Start a session on the root and read its timeline. The `Command:` line has
   `--tools "" --strict-mcp-config` when the setting applies.

If you rename the root in the catalog, change the variable too: sessions created after the rename are
on the new name.

A session that records no root is judged by its repository. If any named root uses the same repository
and subdirectory, the session gets no built-in tools, because Zimmer cannot tell that it is not on it.

**Its Zimmer server reaches only itself.** Every session gets `zimmer-self-session`, and elsewhere those
tools take any session's id. On a named root they work on the calling session and refuse every other. It can:

- read its own status, notes and transcript with `get_session`, and what people said to it with
  `get_session_provenance`. Neither shows its parent, other sessions, or what people said to them;
- archive itself, rest in `needs_input`, wait in the spot queue, and set its own title, notes, heartbeat
  and CarPlay fit;
- wake itself later, send you a notification about itself, and read its own cost.

It is not offered `get_configs`, `wake_me_up_when_session_changes_state`, `message_parent` or
`fast_route_verdict`, and it cannot poll [session events](/extend/mcp-server/#mcp-events-what-sessions-do-as-events). It ends by
archiving or by resting in `needs_input`, so don't build a flow that waits for it to message its parent.

Zimmer decides this on every request, so it covers sessions that are already running when you deploy. If it cannot
tell which root a session is on, it treats the session as if it were on a named one. That includes a
session whose root has left the catalog, and every session while the catalog cannot be read. While the
variable is set, an API-key connection to `/mcp?tool_groups=self_session` that names no session, or one
that does not exist, gets none of these tools.

This covers the `self_session` tools and nothing else. A Zimmer server you attach to the root, or the
`zimmer` server a root with `default_subagent_roots` gets, keeps the reach it has on any root. Attach one
only if the session should have that reach.

A process already running when you deploy keeps its built-in tools until it exits. How it works is in
[Spawning](/sessions/spawning/#a-root-can-go-without-built-in-tools), and what it does not cover is in
[Limitations](/limitations/#a-root-without-built-in-tools-is-not-a-sandbox).

## Closing the app's Redis to sessions

Agent sessions share a container network with the Redis that backs `Rails.cache`. Two things keep
them from using it against the app.

**A cache read trusts nothing it did not sign.** `SignedCacheCoder` (`lib/signed_cache_coder.rb`)
puts an HMAC on every entry, made with a key derived from `SECRET_KEY_BASE`, and checks it before
parsing anything. What it parses is MessagePack restricted to plain types, never Marshal, so a read
can't instantiate an arbitrary object. Anything unsigned is a cache miss. This is always on and needs
no setting. The first deploy that carries it starts with a cold cache: the old entries read as misses
and are rewritten. So does a `SECRET_KEY_BASE` rotation. While old and new containers overlap, each
reads the other's entries as misses. One kind of entry can't be rewritten straight away: a lock
written only if absent, such as a GitHub rate-limit hold. An old one stays unreadable until it
expires, within the hour.

**A password keeps isolated sessions out.** Both halves assume sessions run under
[their own uid](#running-agent-sessions-as-their-own-uid). A session that runs as the app's user can
read the app's environment, which holds the password and the key entries are signed with. The
password is off until the deploy environment sets one:

| Destination | Set in the deploy environment | Value |
| --- | --- | --- |
| production | `PROD_REDIS_PASSWORD` (a secret in the companion repo, passed to `kamal deploy`) | `openssl rand -hex 32` |
| staging | `STAGING_REDIS_PASSWORD` (a GitHub Actions secret on this repo) | `openssl rand -hex 32` |

Deploy once with it set. Both roles get `REDIS_PASSWORD` and log in with it, and
`RedisPasswordEnforcementJob` makes the running Redis require it within a minute of the worker
booting, and drops the connections opened before that. To see that it worked, read
`redis_password_health` in `GET /api/v1/health`. No accessory has to be recreated and no cache is
lost: Redis accepts the app's login both before and after. A Redis container created later starts
with the password already required.

Sessions never get `REDIS_URL` or `REDIS_PASSWORD`, whether or not a password is set. Nothing a
session does uses this Redis:

| What uses Redis | Needs a session's access? | What a session loses |
| --- | --- | --- |
| `Rails.cache`: page and API caches, health streaks, GitHub rate-limit holds | No | Nothing |
| Rate limiters (quick router, browser sessions, MCP events webhook, MCP Apps) | No, they count through `Rails.cache` | Nothing |
| `/up/deep` and `/health` | No, the app makes the connection | Nothing |
| Action Cable | Not on Redis: `solid_cable`, in Postgres | Nothing |
| GoodJob | Not on Redis: Postgres | Nothing |
| `bin/agent-dev` in a Zimmer clone | No | The dev app runs without a cache, so features that count or remember through it do not work. Export your own `REDIS_URL` to get one. |

**Changing or removing the password** takes `kamal accessory reboot redis -d <destination>`, because
the running server keeps the one it has. No shipped workflow runs that: add the step to the one
deploy that changes the value. Until then the app logs
`Redis refuses REDIS_PASSWORD` and every cache read misses; pages still render, and `/up/deep` fails.
Rolling back to a release from before this setting does the same, since that release sends no
password.

## Secrets outside the clone

`ZIMMER_SECRETS_OUTSIDE_CLONE=1` stops a prepare writing resolved secret values into a session's
working folder; each runtime reads them from its environment instead. How it works is in
[Spawning](/sessions/spawning/#secrets-outside-the-clone-zimmer_secrets_outside_clone), and what it
does not cover is in [Limitations](/limitations/#secrets-outside-the-clone-are-still-in-the-agents-environment).

It is read at deploy time by `config/deploy.production.yml` and `config/deploy.staging.yml`, which
render it into **both** roles only when the deploy environment sets it. Web prepares forks and
unarchives and the worker prepares everything else, so the two must agree. Unset, the rendered
config is exactly what it was before the variable existed. Production's deploy environment is set in
the private companion repo, so turning it on there is a change in that repo. Staging takes it as the
`secrets_outside_clone` input of `deploy-staging.yml` (off, on), which applies only to the deploy
that passes it. Nothing else is needed:
`~/.zimmer/session-secrets` is created on first use, and a running session moves over on its next
prepare. To turn it off, deploy without it. A config written while it was on gets its values back
on the session's next prepare.

## Session GitHub App tokens

`ZIMMER_GITHUB_APP_SESSION_TOKENS`, `ZIMMER_GITHUB_APP_ID`, `ZIMMER_GITHUB_APP_SLUG`,
`ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE`, `ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS`,
`ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS`, `ZIMMER_GITHUB_APP_SESSION_DEPENDABOT_ALERTS_ROOTS`, and every
per-owner App's `ZIMMER_GITHUB_APP_ID__<OWNER>` and `ZIMMER_GITHUB_APP_SLUG__<OWNER>` are read
the same way: `config/deploy.production.yml` and `config/deploy.staging.yml` render each one into
both roles only when the deploy environment sets it, so a deployment that sets none of them is off
and renders exactly what it did before. The App's private key is never among them; it is read from
the Parameter Store. Production's values are set in the private companion repo. Staging takes the
mode as the `github_app_session_tokens` input of `deploy-staging.yml` (off, on_with_fallback, on) and
the rest from the `STAGING_GITHUB_APP_ID`, `STAGING_GITHUB_APP_SLUG`,
`STAGING_GITHUB_APP_REPOSITORY_SCOPE`, `STAGING_GITHUB_APP_INSTALLATION_SCOPE_ROOTS`,
`STAGING_GITHUB_APP_EXTRA_OWNERS` and `STAGING_GITHUB_APP_DEPENDABOT_ALERTS_ROOTS` repository variables.
Staging's workflow carries the default App only; a per-owner App reaches staging only when the
deploy environment itself sets its variables.
What to set, in what order, and what breaks at each stage:
[Turning on session GitHub App tokens](/operate/secrets-parameter-store/#turning-on-session-github-app-tokens).

## Ops actions ship with the deploy

**Nothing Zimmer needs done in production requires a shell on the box.** A feature is not finished
when the code is deployed and an operator still has to SSH in and run something; that step is part
of the feature, and it has to ship with it.

There is no fallback here to fall back to. Agent sessions run *on* the production droplet, the
operator key is deliberately not authorized as root there, and the SSH agent root is excluded from
the catalog baked into the image — see [SSH access](/operate/ssh-access/). So an ops step that needs
a shell is a step no agent can take and a human has to be interrupted for.

Three delivery mechanisms, in order of preference:

1. **A deploy.** A migration, or — for a **one-time** step that needs application code — a
   post-deploy task in `db/post_deploy/`. That is the default answer, and it has its own section
   below. `TokenUsageBackfillJob` predates it and is the bespoke worked example of the same shape:
   it starts a sweep on the first tick after the deploy, records its progress in a table, and costs
   an indexed lookup per tick forever after. See
   [Token spend](/operate/costs/#why-a-job-and-not-a-rake-task).
2. **A scheduled idempotent job.** Anything that has to keep converging — refreshes, reconciliation
   sweeps, cleanups. Idempotence is what makes an unattended cron safe to leave running. A
   *recurring* need is a cron entry, not a post-deploy task.
3. **The app's own surfaces** — a button in the web UI, a REST endpoint, an MCP action. This is
   where operator-*triggered* actions belong. The Token Spend page's re-scan button,
   `POST /api/v1/costs/backfill` and `action_health`'s `backfill_token_usage` are the same request
   through the three surfaces Zimmer already exposes.

Two obligations come with it. An action that runs unattended must be **safe to run repeatedly** —
for the backfill that is the unique index on `request_id`, which makes re-ingestion a no-op. And it
must give an **observable answer** to "did it run, and what does it cover", or an operator has
traded a shell for a guess. A rake task is still fine as a developer convenience; it is not the
delivery mechanism.

### The one sanctioned exception: an action Zimmer must not hold the credential for

There is exactly one case where a rake task *is* the delivery mechanism, and it is worth writing
down so it is applied narrowly rather than reached for: **when running the action inside Zimmer
would require baking a credential into the image that Zimmer is deliberately built not to have.**

The worked case is the Parameter Store namespace migration
([Running the migration](/operate/secrets-parameter-store/#running-the-migration)). Zimmer's
resolver key ships in the image and reaches every session's environment resolution; it holds three
read roles and no write role, and that absence is checked at runtime. Delivering the migration as a
post-deploy task would mean shipping the write-capable key alongside it to run **once**,
permanently widening the blast radius of the one baked credential. So the task runs from wherever
the writer credential already is, and it touches only Google — no Zimmer database, no running
process — so it needs no shell on the box either.

**The two obligations above still apply, and are still met.** The migration is safe to run
repeatedly by construction (it holds no cursor; every step is decided from what the store holds
now), and "has it run, and what does it cover" is answered on the Connectors page, which needs no
shell. An exception to the *mechanism* is not an exception to the properties the mechanism exists
to guarantee — if you cannot state both, this is not your case.

## Dropping a column takes two deploys

**A migration that drops a column and the code change that stops using it cannot ship in the same
deploy.** kamal-proxy health-gates the cutover, so the old and new containers run *together* until
the new one answers `/up`. That is the same window the
[connection budget](#the-database-connection-budget) doubles for, and `bin/docker-entrypoint` has
already run `db:prepare` by the time it opens. So for its whole length the **old** processes are
serving against the **new** schema.

That is not a survivable combination. The old process booted with the column present, so its model
still defines the attribute; its `SELECT`s now come back without it, and reading the attribute raises
`ActiveModel::MissingAttributeError`.

```mermaid
sequenceDiagram
    participant Old as old container (booted pre-drop)
    participant PG as Postgres
    participant New as new container
    New->>PG: db:prepare — ALTER TABLE … DROP COLUMN
    New-->>New: boot, wait for /up to answer
    loop until /up is healthy
        Old->>PG: SELECT * FROM sessions
        PG-->>Old: row without the column
        Old--xOld: ActiveModel::MissingAttributeError
    end
    Note over Old,New: kamal-proxy cuts over, old container stops
```

Dropping `sessions.blocked_by_session_id` in one phase did exactly this: 12 `ERROR` records in 12.8
seconds across the three GitHub pollers of the day — since fused into `GithubPrPollPassJob` — which
crossed the backend log-error alert threshold and paged
`#alerts`. The polls it interrupted really did abort — they recovered on the next tick, but a
PR-merge notification arrived a poll interval late. See
[zimmer#482](https://github.com/tadasant/zimmer/issues/482).

### The recipe

**Deploy 1 — stop reading the column.** Add it to the owning model's `ignored_columns` and delete
every code reference: the attribute, the association, the scope, the strong parameter, the view, the
fixture column. No migration.

```ruby
class Session < ApplicationRecord
  # Phase 1 of dropping this column. Active Record stops loading it, so nothing
  # in either image reads it. Phase 2 drops the column and this line.
  self.ignored_columns += %w[blocked_by_session_id]
end
```

`ignored_columns` makes Active Record behave as if the column were already gone — no attribute
method, and it is left out of `SELECT` lists. That is what makes the *next* deploy safe: by the time
the column disappears, the old containers were never reading it either.

**Deploy 2 — drop it.** A separate pull request, merged after deploy 1 is actually live. It drops the
column *and* removes the `ignored_columns` line, and it annotates the migration with the number of
the pull request that shipped phase 1:

```ruby
# two-phase-drop: phase 2 of #474
class DropBlockedBySessionFromSessions < ActiveRecord::Migration[8.0]
  def up
    remove_reference :sessions, :blocked_by_session, index: true
  end
end
```

Leaving the `ignored_columns` entry behind is not harmless: it silently hides a column of that name
if one is ever added back.

### The guard

`TwoPhaseColumnDropGuard` (`test/support/two_phase_column_drop_guard.rb`) fails CI when a migration
makes a column or a table stop answering to the name the running image compiled against, in the
forward direction, without the annotation its shape calls for. It sorts what it finds into four
shapes:

| Shape | Caught in | Annotation |
| --- | --- | --- |
| `column_drop` | `remove_column`, `remove_columns`, `remove_reference`, `remove_belongs_to`, `t.remove`, raw `DROP COLUMN` | `# two-phase-drop: phase 2 of <ref>` |
| `column_rename` | `rename_column`, `t.rename`, raw `RENAME COLUMN` | `# expand-contract: contract of <ref>` |
| `table_rename` | `rename_table`, raw `RENAME TO` | `# expand-contract: contract of <ref>` |
| `table_drop` | `drop_table`, raw `DROP TABLE` | `# expand-contract: contract of <ref>` |

Raw SQL is matched against string *contents*, so heredocs count — which is how anyone actually
writes SQL in a migration. A rename is only recorded while the statement in scope alters a *table*,
so the `ALTER INDEX … RENAME TO` that ends a zero-downtime index swap does not trip it, and neither
does `ALTER TYPE` or `ALTER SEQUENCE`. `rename_index` and `remove_index` are absent for the same
reason: an index carries no attribute and no query of the old container names it, so neither
strands anything. Lines beginning `--` are SQL comments, not statements, and are skipped.

The two annotations are separate because they assert different facts. `two-phase-drop` says an
`ignored_columns` deploy shipped. `expand-contract` says an earlier deploy left the old *name*
unread and unwritten by the running image — which for a rename is the end of an
add-dual-write-backfill-switch sequence, not a one-line model change. Neither annotation clears
the other's shape, so a migration that renames one column and drops another has to carry both.

It parses the migration rather than grepping it, because the direction is a syntactic fact. A
`remove_column` inside `def down`, `dir.down { }` or `revert { }` is the undo of an `add_column`, and
a regex cannot tell it from the forward body two lines above: 14 of this repo's migrations contain a
`remove_column` and only 6 of them actually drop one. The pruning is by method *name* though, so a
removal factored out of `down` into a helper is still reported. Inline it into `down` rather than
annotating a phase 1 that never happened.

The annotation is the escape hatch, and it has to name something a reviewer can go and read: a PR or
issue number (`#474`), a commit sha, or the phase-1 migration's version. It is read off the parsed
comments, so the same text inside a SQL heredoc is not evidence, and `# two-phase-drop: phase 2 of the
earlier PR` does not pass.

Two jobs run it. `bin/rails test` picks up `test/migrations/two_phase_column_drop_test.rb` in
`test-unit`, which is also where the `ignored_columns` half is checked — an entry naming a column that
no longer exists is a phase-2 cleanup someone forgot. The guard itself needs neither Rails nor a
database, so `lint` runs it directly and answers in seconds. That is also how you run it by hand:

```bash
bundle exec ruby -r./test/support/two_phase_column_drop_guard -e 'puts TwoPhaseColumnDropGuard.report'
```

`lint` runs a second guard of the same shape for the same reason — `InertSubprocessTimeoutGuard`,
which fails when a `Timeout.timeout` encloses an `Open3` call that joins its wait thread in an
`ensure`. It is documented in
[background-jobs.md](/operate/background-jobs/#timeouttimeout-around-open3capture3-bounds-nothing).

Ten migrations that shipped before the guard covered their shape are named in its `GRANDFATHERED`
list — seven single-phase column drops, and the three single-phase renames that were invisible to it
until the detected set widened. That list is closed, and a `GRANDFATHER_CUTOFF` assertion keeps it
that way: a new drop or rename gets the deploys and the annotation, not an eleventh entry. The
newest drop is the case for the guard — `#680` dropped `app_settings.provenance_via_mcp_enabled` in
a single phase on 2026-08-28, twelve days after the incident, because nothing was checking. The
newest rename is the case for widening it: [#629](https://github.com/tadasant/zimmer/pull/629) renamed two `app_settings` columns on 2026-08-23
and nothing said a word.

**What it does not cover.** Schema changes that keep every name intact — a widened type, a changed
default, a new `NOT NULL` — are outside it. Those can still break an old container, but they break
it on the *values* rather than on the names, and the guard reads names.

## Renames and table drops expand before they contract

The mechanism above was never about dropping a column. It is that kamal-proxy health-gates the
cutover, so the old containers keep serving after `db:prepare` has already changed the schema.
Anything that makes a column or a table stop answering to the name the old image compiled against
reproduces it, and three shapes do:

| Migration | What the old container hits |
| --- | --- |
| `rename_column` | `ActiveModel::MissingAttributeError` on reads — the `SELECT` comes back with the new name and without the old one — and `PG::UndefinedColumn` on writes, because its `INSERT` still names the old column. |
| `rename_table` | `PG::UndefinedTable` on **every** query against the table, not one attribute on one model. |
| `drop_table` | `PG::UndefinedTable`, the same, permanently. |

A rename looks like one operation and is two: a drop and an add at the same instant. So it does not
get a two-deploy recipe — it gets the drop's recipe with an add in front of it.

### Renaming a column

Nothing renames in place. Expand: add the new name and fill it. Contract: take the old one away
once nothing touches it.

| Deploy | Migration | Code |
| --- | --- | --- |
| 1 — **expand** | `add_column :sessions, :goal, :string` (nullable, no default), `change_column_null :sessions, :stop_condition, true` if the old column was `NOT NULL`, plus a post-deploy task that backfills | the model writes **both** names on every write; reads still come from `stop_condition` |
| 2 — **switch reads** | none | every read moves to `goal`; both are still written |
| 3 — **stop writing the old name** | none | `self.ignored_columns += %w[stop_condition]`, and the dual-write goes |
| 4 — **contract** | `remove_column :sessions, :stop_condition`, annotated `# two-phase-drop: phase 2 of #<deploy-3 PR>` | the `ignored_columns` line goes |

Deploys 3 and 4 are exactly [the two-phase drop](#dropping-a-column-takes-two-deploys), because by
then that is all that is left. Deploys 1 and 2 are what a rename adds.

**The backfill is a post-deploy task, not part of the migration.** A migration runs in
`bin/docker-entrypoint`, *before* the new container answers `/up` — so every row the old containers
write during the swap window lands after the backfill has already read the table, with the new
column NULL. A [post-deploy task](#one-time-post-deploy-tasks) runs from the new image a couple of
minutes later, once the old containers have drained. Nothing can slip past it in the other
direction either: from deploy 1 onward every write from a new container fills both names.

```ruby
# db/post_deploy/20260906120000_backfill_session_goal.rb
class BackfillSessionGoal < PostDeployTask
  def up
    sweep(Session.where(goal: nil).where.not(stop_condition: nil)) do |batch|
      Session.where(id: batch.map(&:id)).update_all("goal = stop_condition")
    end
  end
end
```

`sweep` pages by primary key and checkpoints its cursor, so the task resumes where it left off if a
slice runs out of its 90-second budget. The `goal IS NULL` predicate is what makes a second run a
no-op.

**The old column has to be nullable before deploy 3, whatever else you do.** `ignored_columns`
leaves it out of every `INSERT`, so a `NOT NULL` column with no database default gives
`PG::NotNullViolation` on the new image's first write. Relax the constraint back in deploy 1, where
it cannot hurt anyone: the old containers still write the column, and dropping a constraint never
breaks a writer.

**Deploys 2 and 3 are separate for a reason.** Merge them and, for the length of that swap window,
the new containers are inserting rows with the old column NULL while the old containers are still
reading it. You may merge them when the old code shrugs at a NULL there — a display string, say —
and you may not when it does not.

**The cheapest correct rename is usually no rename.** Four deploys to improve a name is a real
price. `alias_attribute`, or just living with `stop_condition` in the schema and `goal` in the
code, costs nothing and strands nobody. Rename when the old name is actively misleading, not when
the new one is nicer.

### Retyping a column: the shadow takes the old name

Changing a column's *type* is a rename wearing a different hat, and `sessions`' five `json` → `jsonb`
columns are the worked example ([#847](https://github.com/tadasant/zimmer/issues/847)). The obvious
migration is the one not to write:

```sql
ALTER TABLE sessions ALTER COLUMN metadata TYPE jsonb USING metadata::jsonb;  -- DO NOT
```

`json` and `jsonb` are not binary-coercible, so that rewrites the whole table under
`ACCESS EXCLUSIVE` — `transcript` and all, which `SessionContentSearch` puts at gigabytes. So it
goes through a shadow instead, and the twist is in the contract: the new column does not keep its
scaffolding name, it **takes the old one**, and every reader in the app lands on the new type
without a single call site changing.

| Deploy | Migration | Code |
| --- | --- | --- |
| 1 — **expand** ([#1018](https://github.com/tadasant/zimmer/pull/1018)) | `add_column :sessions, :metadata_jsonb, :jsonb` — catalog-only, plus a post-deploy task that backfills it | every write path fills both; nothing reads the shadow |
| 2 — **swap** ([#1179](https://github.com/tadasant/zimmer/pull/1179)) | converge the shadow, `rename_column :metadata, :metadata_json_legacy`, `rename_column :metadata_jsonb, :metadata`, then `add_column :metadata_jsonb` **again, empty**; rebuild the expression indexes the first rename carried away | the dual-write goes; all ten dead names go into `ignored_columns` |
| 3 — **contract** | `remove_column` on the ten dead names, annotated `# two-phase-drop: phase 2 of #1179` — merged only once deploy 2 was live | the `ignored_columns` line goes |

Three things in deploy 2 are what make it survivable, and each one is a way the obvious version
breaks:

- **Re-adding the shadow name, empty.** The old containers write it from every path the dual-write
  covered, and `columns_hash` was cached at boot — so they will name that column whether or not it
  is still there. Drop it and every save from an old container is a `PG::UndefinedColumn` for the
  length of the swap window.
- **Renaming the original aside instead of dropping it.** Dropping it here would be a single-phase
  drop: no image ever shipped with it in `ignored_columns`, so the `two-phase-drop` annotation would
  be a claim about a deploy that never happened. Renaming retires the name, keeps the values for one
  deploy as the undo, and makes deploy 3's annotation true.
- **Converging the shadow first, behind an explicit `LOCK TABLE`.** A backfill that reads
  `succeeded` proves the rows that existed when it ran, not the rows as they are now — a writer
  reaching the original through `update_all` or raw SQL leaves a shadow that is stale and *not*
  null, and the rename would promote it silently. So deploy 2 re-runs the predicate as an
  `UPDATE … WHERE <shadow> IS DISTINCT FROM <original>::jsonb`. **Take `ACCESS EXCLUSIVE`
  explicitly, as the first statement of `up`**: an `UPDATE` on its own takes only `ROW EXCLUSIVE`,
  so without it a one-sided writer can commit in the gap between the convergence and the first DDL
  statement, and the rename promotes exactly the stale shadow the convergence was there to catch.
  Taking the strongest lock up front instead of upgrading into it mid-transaction also removes the
  lock-upgrade deadlock the sequence would otherwise be shaped like.

The old containers read the swapped column happily, which is the part that makes the whole shape
work: Active Record casts `json` and `jsonb` to the same Ruby Hash, the wire format is text either
way, and `json` → `jsonb` is an *assignment* cast in PostgreSQL — so even a write that explicitly
casts its expression back to `::json` lands in the retyped column without complaint. A retype that
is not assignment-castable in the old direction does not get this recipe.

**`rename_column` carries its indexes with it.** The expression and partial indexes over `metadata`
followed it to `metadata_json_legacy`, names included, so recreating them against the new column
collides until the old ones are dropped. `remove_index` then `add_index` in the same migration — an
index carries no attribute, so neither call strands anything and the guard ignores both.

### Renaming or dropping a table

A `rename_table` is the same expand-and-contract one level up: create the new table, write both,
backfill from a post-deploy task, switch reads, stop writing the old table, drop it. That is a lot
of machinery for a name — `self.table_name` on the model lets the class say `Goal` while the table
stays `stop_conditions`, and it ships in one deploy.

A `drop_table` is genuinely two deploys, because there is nothing to expand into:

1. **Deploy 1 — stop querying it.** Delete the model and every reference to it: the association,
   the fixture, the dashboard entry, the job, the route. No migration. Nothing in either image then
   touches the table.
2. **Deploy 2 — drop it.** A later pull request, merged after deploy 1 is live, carrying the
   annotation.

### The annotation

The three name-changing shapes take their own annotation, and it names the deploy that left the old
name unread and unwritten:

```ruby
# expand-contract: contract of #474
class DropWidgetsTable < ActiveRecord::Migration[8.0]
  def up
    drop_table :widgets
  end
end
```

It is deliberately not the `two-phase-drop` one. That annotation claims an `ignored_columns` deploy
shipped; this one claims a whole expand-and-switch shipped, and a reviewer checking the wrong claim
against the wrong pull request would find nothing wrong. Neither clears the other's shape, so a
migration that renames one column and drops another carries both. Same rule on the reference: a PR
or issue number, a commit sha, or the earlier migration's version — something a reviewer can go and
read.

On a `rename_column` the annotation should be rare to the point of suspicious. Follow the recipe
and there is no `rename_column` left to annotate — deploy 4 is a `remove_column` carrying
`two-phase-drop`. It is honest only when the old name is *already* dead in the deployed image: a
column nothing has read since some earlier release, renamed for tidiness.

## Two migrations may not share a version

Rails builds its migration list at boot, not at migrate time, and it raises rather than picking a
winner: two files whose version prefixes are equal give `ActiveRecord::DuplicateMigrationVersionError`,
two files declaring the same class name give `DuplicateMigrationNameError`. `maintain_test_schema!`
walks that list on the way into every test run, so the failure is not one broken test — it is the
whole suite dying before any test executes.

That shipped on 2026-09-05. Two PRs each hand-wrote a migration numbered `20260905180000` —
[#1005](https://github.com/tadasant/zimmer/pull/1005) against `trigger_conditions`,
[#1008](https://github.com/tadasant/zimmer/pull/1008) against `sessions`. Both were green in
isolation, because the collision did not exist on either branch. It existed on `main` the moment the
second one merged, and from then on `test-unit` and `test-system` failed identically on every commit
until the second migration was renumbered — for that window, no commit on `main` was provably
green.

`MigrationVersionGuard` (`test/support/migration_version_guard.rb`) reports both collisions, naming
the version or class name and every file claiming it. It reads filenames and nothing else — not even
the file bodies the two-phase guard parses — so like that guard it needs no Rails, and `lint` runs it
with no Postgres and no Redis. That is the point: what it detects is a Rails boot failure, so a check
that had to boot Rails would be silent in the case that matters most. It answers in under a fifth of
a second over this repo's migrations. `test/migrations/migration_version_test.rb` runs it again
inside `bin/rails test`, and by hand it is:

```bash
bundle exec ruby -r./test/support/migration_version_guard -e 'puts MigrationVersionGuard.report'
```

It carries a copy of Active Record's own `MigrationFilenameRegexp` and glob rather than a stricter
pattern of its own, and it compares what Rails compares: the version as an Integer, the name
camelized. Every one of those matters, because each difference is a collision that hides. A guard
that read 14 digits off a flat directory listing would wave through a 13-digit version, a leading
zero, an adapter-scoped `..._create_foo.postgresql.rb` and a migration in a subdirectory; one that
compared the snake_cased names would wave through `add_widget_2` alongside `add_widget2`, which are
one `AddWidget2` to Rails. Tests assert the copied regexp still matches the constant and that the
guard reads every `.rb` file in `db/migrate`, since it cannot ask Active Record at the moment it
runs.

Generating migrations with `bin/rails generate migration` rather than hand-writing the timestamp
avoids the collision within a branch. Renumbering after the fact means re-dumping `db/schema.rb` too,
so its `version:` still matches the newest migration on disk — `SchemaDumpTest` asserts that.

**What it does not cover.** Duplicates only. Rails raises `IllegalMigrationNameError` on a file the
glob matches and the regexp does not — `20260101000000_AddFoo.rb` — at the same point in boot, and
the guard says nothing about it: one file is enough to trigger it, so there is no pair to report, and
the fix is a different one. Nor does it look at `db/cable_migrate`, the cable database's configured
migrations path, which is not a directory in this repo.

More importantly, a branch-local check sees a duplicate that exists *on that branch*. Two
independent branches each adding `…180000` each pass, which is exactly how the incident happened —
and how it happened again on 2026-09-11, when
[#1155](https://github.com/tadasant/zimmer/pull/1155) and
[#1156](https://github.com/tadasant/zimmer/pull/1156) both hand-wrote `20260912120000` and
[#1163](https://github.com/tadasant/zimmer/pull/1163) renumbered the second one. The checks below
exist for that case.

### Checking a PR against `main` as it is now

On a pull request, `actions/checkout` builds the merge with `main` as it was when the PR last
pushed. Nothing re-runs that check when `main` moves later. On 2026-11-13,
[#1484](https://github.com/tadasant/zimmer/pull/1484) merged with green CI from two days earlier.
[#1483](https://github.com/tadasant/zimmer/pull/1483) had put the same version, `20261111120000`,
on `main` the day before ([#1500](https://github.com/tadasant/zimmer/issues/1500)). Two checks cover
that gap:

- **At PR time**, `lint`'s *Migration versions vs current main* step fetches `origin/main` and asks
  whether merging the PR into it now would collide. It builds the merged tree itself: `main`'s
  migrations, minus the ones the PR deletes or renames away, plus the ones it adds. The PR's
  changes come from the PR files API, so the step needs no history in its checkout. A rename counts
  as a delete plus an add, which is how a PR that renumbers a colliding migration clears the
  collision it fixes. The step only fails on a collision involving a migration the PR adds. A
  collision already on `main` is `main`'s to fix, and `main`'s own `lint` run is already red.
- **When `main` moves**, `.github/workflows/migration-versions-vs-main.yml` runs on every push to
  `main` that touches `db/migrate/` and asks every open PR that adds a migration the same question.
  It writes the answer to the PR's head commit as the `migration versions vs main` commit status.
  That status blocks nothing by itself, because the `main` ruleset requires `all-checks-pass` and
  nothing else. So the sweep also re-runs the colliding PR's latest CI run. Its `lint` fetches
  `main` again and fails, and `all-checks-pass` fails with it. If the PR carries `ready to merge`,
  the sweep also posts a comment showing the collision and then removes the label. The merge gate
  keys on that label, and the session holding the PR sees it gone at its next check. The status, the
  re-run and the label removal are attempted independently, except that the label stays on if the
  comment can't be posted. If one PR can't be read, or one of those steps fails, the sweep logs it,
  checks the rest, and fails at the end.

Both run `.github/scripts/migration-versions-vs-main.rb` (`check` and `sweep`), and both compare
with `MigrationVersionGuard.merge_collisions`. `sweep --dry-run` prints the verdicts without writing
anything.

A transient GitHub failure (a 5xx or 408, a GraphQL execution error, a dropped connection) is
retried up to four times, waiting 2, 5, 10 and 20 seconds. No retry starts more than 300 seconds
into the run, so the waits can't use up the sweep's 10-minute timeout. A permanent error such as a 404
or 403, or a rate limit, fails on the first attempt. So does either of the two writes that must not
land twice, the comment and the CI re-run. A call that is out of retries fails the way a permanent
error does, so the run still exits non-zero. If the failing call is the one that lists the open PRs,
the sweep stops there with nothing checked.

One window is still open. The sweep can queue for a runner for a few minutes after the push, and
a PR that merges in that time is not stopped. A merge that ignores the
red `all-checks-pass` or the missing label isn't stopped either. The setting that closes this
completely is a repository one: turn on *Require branches to be up to date before merging* on the
`main` ruleset (`strict_required_status_checks_policy`), or put a merge queue in front of `main`.
Neither is configured. Both change the merge flow for every PR, so they are a human's decision, not
a diff.

### A colliding image refuses to boot

If a collision reaches `main` anyway, the release build fails: the `Dockerfile` runs
`bin/migration-version-guard` in its final stage, so a colliding image is never pushed. That step
also proves the guard can load from the image. This matters because the entrypoint fails closed.

If a colliding image exists anyway, `bin/docker-entrypoint` stops it before Rails starts. It
runs `bin/migration-version-guard` first, on every role and every command, and exits 1 on a
collision. The web container never answers `/up`, so Kamal's health gate keeps the old containers
serving and the deploy fails where someone can see it.

The entrypoint can't leave this to `db:prepare`. That task builds a `Migrator`, which is what raises
`DuplicateMigrationVersionError`, only when something is pending. On 2026-11-13 production already
had `20261111120000` applied from #1483, so nothing was pending. #1484's `create_table` was treated
as applied and never ran, and the web role booted healthy. From then on the worker raised
`PG::UndefinedTable` every minute, and every `mcp_event` trigger stopped polling.

The script is plain `ruby` with no bundler and no Rails. It loads the same
`test/support/migration_version_guard.rb`, which ships in the image because nothing in
`.dockerignore` excludes `test/`. `MIGRATION_VERSION_GUARD_DIR` points it at another directory,
which is how `test/config/docker_entrypoint_migration_guard_test.rb` runs the real entrypoint against
fixture filenames.

### Renumbering safely

Renumber the migration that landed **second**. The one that landed first held the version alone for
a while, so a database that migrated in that window recorded the shared version *for it*; renumbering
that one would leave such a database skipping the other migration forever and re-running the first
against a column it already added.

That reasoning covers `db:migrate`, which validates duplicates in `Migrator#initialize` and so
applies nothing at all while the collision is live. It does **not** cover a schema *load*. Loading
`db/schema.rb` into a database that does not exist yet ends in `assume_migrated_upto_version`, which
validates duplicates only over versions strictly *below* the schema version — and a collision at the
newest migration is not below it. So a database **created** during the window comes up perfectly
cleanly, with both migrations' columns present (the dumped schema has them) and a single row standing
in for both versions. The renumbered migration is then pending against it, and the column it adds is
already there.

Give the renumbered migration `if_not_exists:` whenever a database could have been created that way,
which is any window longer than a moment: every agent-session clone builds its dev and test databases
by loading the schema. `add_column`, `add_index`, `add_foreign_key`, `add_check_constraint` and
`create_table` take that option; anything else — a `change_column_null`, a raw `execute` — needs a
`column_exists?` guard written by hand.

### And it happened again, with a bigger blast radius

On 2026-09-11 [#1155](https://github.com/tadasant/zimmer/pull/1155) and
[#1156](https://github.com/tadasant/zimmer/pull/1156) both merged a migration numbered
`20260912120000`, and [#1163](https://github.com/tadasant/zimmer/pull/1163) renumbered the second an
hour later. What made this one worse than the 2026-09-05 collision was not the collision — it was
what the new code did while the collision was live.

`ActiveRecord::Migrator` validates duplicates in `#initialize`, so `db:migrate` raised before
applying **anything**. Production ran the new image against a database that consequently had no
`api_keys.grant` column, and `ApiKey.authenticate` read that attribute on every authenticated
request. The result was `NoMethodError: undefined method 'grant'` — a 500 on **every** REST API and
`/mcp` call, which is every agent session in the fleet, while the web UI kept answering 200 because
its pages never touch that table. A missing key still returned 401, and a valid one 500ed.

**So: code may not hard-require a column its own deploy adds.** The
[two-deploy rule for dropping a column](#dropping-a-column-takes-two-deploys) exists because old
containers keep serving after the schema moves; this is the mirror image, and it bites whenever a
migration has not run yet for *any* reason — a duplicate version, a failed migrate step, a rollback,
a container that boots before the migrate step finishes. Read a newly added column through one
accessor that answers the pre-migration default when the attribute is absent, the way
`ApiKey#effective_grant` does:

```ruby
def effective_grant
  has_attribute?(:grant) ? self[:grant] : API_GRANT
end
```

`column_names` is the table's own shape, so the answer is the meaning that row already had. Ask the
table rather than the row: `has_attribute?` is *also* false for a record loaded through a projection
that left the column out, and answering the old default for one of those would apply it to a row
that really does carry a value. Guard the column's validations with the same test, and have any
write that *needs* the column fail loudly rather than silently storing something weaker.

**The default is only correct in the forward direction, and that bound is the price.** It holds
while the column has never existed, because no row can yet carry a value other than the default. It
does **not** hold in reverse: roll the migration back, or run an older image after narrow values
exist, and every one of them silently reads as the default — for `api_keys.grant` that means every
Quick Router key becomes a full-API key. So the accessor is not a licence to treat the migration as
optional; it buys the window between the code landing and the migration applying, and nothing after
it. Say so wherever the reverse is plausible, and prefer an irreversible `down` on a migration whose
column carries a privilege.

There is no guard for any of this: the discipline is to route every read of a new column through a
single accessor in the deploy that adds it — including the ones that do not look like reads, such as
an Administrate dashboard, which renders `ATTRIBUTE_TYPES` by `public_send` and will raise on the
raw attribute exactly as application code does.

## One-time post-deploy tasks

**If the step runs once and then never again, write a post-deploy task.** This is Zimmer's
equivalent of the `after_party` gem, and it is the mechanism the rule above points at: you should
not have to invent the apparatus each time, and you should not have to reach for a shell.

A task is one file in `db/post_deploy/`, named like a migration:

```sh
bin/rails generate post_deploy_task prune_orphaned_widgets
# => db/post_deploy/20260830100500_prune_orphaned_widgets.rb
```

```ruby
class PruneOrphanedWidgets < PostDeployTask
  def up
    Widget.where(owner_id: nil).delete_all
  end
end
```

That is the whole authoring surface. Nothing registers it, nothing else has to be edited, and
`PostDeployTaskJob` — a two-minute cron entry on the `default` queue — picks it up within a couple
of minutes of the deploy. It runs at priority `-100`, ahead of ordinary default-queue work. A
database migration also promotes any safe, inherited runner row to that priority: Active Job stores
priority when it enqueues a row, so changing the job class alone cannot update a singleton row left
by the previous release. Together those safeguards keep a default backlog from blocking the task
that must migrate that backlog.

### What it guarantees, and what it does not

| | |
| --- | --- |
| **Runs once** | `succeeded` is terminal in `post_deploy_task_runs`, keyed on the file's timestamp. Renaming the class does not re-run it. |
| **Never runs twice at once** | The ledger row is claimed with a conditional `UPDATE`, so two containers coming up together produce one winner and one no-op. |
| **Never wedges the deploy** | Nothing in the deploy waits on it. It is a cron job in the worker, not an entrypoint step or a Kamal hook, precisely so that a task which is slow or raises cannot hold the cutover. |
| **Never wedges the next task** | Each task is worked inside its own rescue. A failure is recorded and the task behind it still runs. |
| **Does *not* guarantee idempotency** | The mechanism cannot know whether a task that died halfway half-applied. Write `up` so that running it twice is harmless — an upsert, a `delete_all` of a shrinking set, a `WHERE … IS NULL` guard — exactly as you would a data migration. |

### Long-running work

**This is for the hour-long case as well as the ten-millisecond one.** Each task is handed a
90-second budget (`PostDeployTaskJob::SLICE_BUDGET`). A task that cannot finish inside it returns
`PostDeployTask::CONTINUE` and is resumed on the next tick from the `cursor` it saved. `sweep` is
that loop packaged — it walks a relation in key order, checkpoints after each batch, and yields the
worker when the budget runs out:

```ruby
class PruneOrphanedWidgets < PostDeployTask
  def up
    sweep(Widget.where(owner_id: nil), batch_size: 500) do |batch|
      Widget.where(id: batch.map(&:id)).delete_all
      checkpoint!(deleted: stats.fetch("deleted", 0) + batch.size)
    end
  end
end
```

The token-usage backfill's hour of wall clock is exactly this shape; it predates the mechanism and
keeps its own apparatus, but a new task of that size does not need one.

Two things to know about the budget. It is checked **between** batches, not inside one, so a single
batch query runs to completion however long it takes — pass `sweep` a relation the database can
serve from an index, or the last query of the sweep (the one that proves nothing is left) is a full
scan. And version order is honoured, but only a *failure* is not a barrier: a task that keeps
yielding is still the earliest due task on the next tick, so one written to run for hours delays the
tasks behind it by hours.

### When it fails

A task that raises is recorded on its row and retried with backoff — 1m, 5m, 15m, 30m, 1h — and
then **stops**, so a durably broken task is not burning a worker slice every two minutes. At that
point it reads as `blocked`, and the health page turns critical. "Raises" is wide on purpose: it
covers `ScriptError` as well as `StandardError`, because a task file that will not load
(`SyntaxError`, `LoadError`) and one generated but not yet filled in (`NotImplementedError`) are
both the former. A worker killed mid-task (a deploy, an OOM) leaves its claim behind; the lease
expires after 20 minutes and the abandoned claim is converted into an ordinary failure, so it
retries down the same path.

### A worked example: the gate decision backfill

`ImportGateDecisionLedgers` is the shape most non-trivial tasks take. It has to move 1,469 entries
across 19 JSON files in a *different* repository into `gate_decisions`, which means fetching a few
megabytes over the network — so it slices by file, checkpoints the names of the ones it finished
into the cursor, and returns `CONTINUE` when the budget runs out. It is idempotent because it only
ever inserts, keyed on each entry's identity; a second pass finds every row already present and
writes nothing. Its `stats` carry the per-file counts, which is what makes "did it import
everything?" a question the health panel answers rather than one somebody has to take on trust. See
[the gate decision ledger](/operate/gate-decisions/).

`ImportWorkBacklog` is the small end of the same shape: one ~100 KB file, 117 items, one slice, keyed
on each item's `id` so a second pass writes nothing, with the counts on its `stats`. See
[the work backlog](/operate/work-backlog/).

`ImportGateDecisionsAppendedAfterTheLedgerImport` is the same importer run over a **pinned** set,
which is the shape a task takes when the source has changed since the first import and the table
cannot be corrected. The archive grew by 52 entries after the first import read it. Two of them
were also recorded live under a different key, and `gate_decisions` is append-only. So the task
names the 50 it imports by key and verdict and inserts nothing else. A pinned entry that has since
been recorded live is skipped, and one it cannot find fails the run rather than letting it report
`succeeded`. See [the appends the first import missed](/operate/gate-decisions/#the-appends-the-first-import-missed).

`ScopeExistingCloneEnvFiles` is the shape a task takes when a change alters what the app writes to
**disk** rather than to the database. Scoping a clone's `.env` to its session's artifacts
([what reaches a session clone's `.env`](/operate/provisioning/#what-reaches-a-session-clones-env))
applies from the next prepare, so a clone sitting idle, parked or archived would have kept the whole
bundle until its session next ran. The task walks every session with a recorded clone, rewrites the
`.env` of each one still on disk through the same `SessionEnvFile` the prepare path uses, and leaves
clones without a `.env` alone. It is idempotent because the rewrite is a pure function of the
session's selection, so a second pass writes the same bytes; its `stats` count the files it
rewrote, the sessions it found with no `.env` on disk, and the ones that failed, by id.

`RearmWakesBrickedByUnresolvableAgentRoot` is the other shape a one-time task takes: not an import
but a **repair of live rows**, where selecting one row too many is as bad as selecting one too few.
Two things follow from that. Its idempotency is structural rather than keyed — re-enabling a trigger
moves it off `failed`, which is the first term of its own predicate, so a second pass matches
nothing and it can never re-arm a row a human has since cleared. And because the write itself
destroys the evidence (`Trigger#clear_failure_state_when_leaving_failed` sheds `failed_at` and
`last_error` on the way out of `failed`), it logs each row whole *before* mutating it and puts a
bounded digest in `stats`. A task whose effect is one-way owes a reader that much: the log is the
durable copy, `stats` is the copy reachable without a shell, and neither is the row it changed. See
[re-arming bricked wakes](/sessions/triggers/#re-arming-the-wakes-that-were-already-bricked).

`SweepMisrecordedAgentPostedGithubComments` is that repair shape taken to its sharpest: it
**deletes** rows, one-way, from a table nothing else can reconstruct. What makes that safe to run
unattended is not care, it is asymmetry. Deleting a row that was correct hands an agent's own
GitHub comment back to every session tracking the PR; leaving a wrong one costs exactly what the
status quo already costs. So the task is written to be **too narrow rather than too broad**: a row
is deleted only when the fixed classifier says it is not a post *and* the permalink is still in the
output of a command that names a posting invocation, which is the only kind of result the old
classifier could have read it from — and every row the signal cannot reach — no
session, no transcript, a transcript that parses to nothing — is kept and counted under its own
reason. That counting is the other half of the design: a sweep with nothing to do and a sweep that
silently reached nothing look identical from outside, so `stats` carries `rows_examined`,
`rows_reachable`, `rows_unreachable`, `rows_deleted` and a `kept_by_reason` histogram, and each
deletion is logged whole — with the command whose output was misread — before the row goes.

`BackfillSessionTranscriptChunks` is the third shape: a **storage move**, where the task is copying
data it is then going to free. Every session's transcript has to leave `sessions.transcript` for
`session_transcript_chunks` ([#110](https://github.com/tadasant/zimmer/issues/110)), and the whole
risk is in the order of those two steps. So the copy is verified before the source is released: per
row, in one transaction, it writes the chunks, reads them back, and requires the concatenation to
equal the source byte for byte — and, for the legacy Array format, to re-parse to the same events —
before it NULLs the column. A row that fails verification has its chunks deleted and its column left
alone, so it goes on reading exactly as it did, and is named individually in
`unmigrated_session_ids` alongside the `verification_failures` count. **That list is what phase 2
gates on, not this task's `succeeded`** — a skipped row leaves the run green with its column still
full, and `sweep` never revisits it, so treating green as "the column is empty" would drop exactly
the transcripts the verification saved. Its idempotency is structural for the same reason as the
repair above: every row it *migrates* ends with `transcript` NULL, which is the negation of its own
predicate. And nothing waits on it —
`Session#transcript` reads the legacy column for any row it has not reached yet, so the system is
whole from the moment the deploy lands and only gets cheaper as the task walks the table. A read path
that is correct only *after* a backfill finishes is a half-migrated read path. See
[Where a transcript is stored](/sessions/transcripts/#where-a-transcript-is-stored).

### Seeing it without a shell

One object, `PostDeployTaskRun.summary`, rendered four ways so they cannot disagree:

| Surface | Where |
| --- | --- |
| **Health page panel** | `/health` → **Post-Deploy Tasks** — status per task, counters, the error text, and a **Re-arm and run now** button. Like the rest of the web UI, neither the panel nor the button asks for a credential |
| **REST** | `GET /api/v1/health` → `health_report.post_deploy_task_health`; `POST /api/v1/health/run_post_deploy_tasks` to re-arm |
| **MCP** | `get_system_health` reports it; `action_health` with `action: "run_post_deploy_tasks"` re-arms |
| **Supervisor** | `/supervisor/post_deploy_task_runs` — read-only, row-level: cursor, stats, lease holder, backtrace |

Re-arming is the answer to "the task failed for a reason I have now fixed". It clears the failure
count and queues a pass; it will not re-open a task that already succeeded, because re-running one
of those is what writing a new task file is for.

## The database connection budget

Managed Postgres hands out a hard, small number of connection slots, and an ActiveRecord pool is a
*promise* to use up to that many. The promise is lazy — an overcommitted app looks perfectly healthy
until real traffic calls it in, and then Postgres refuses with `FATAL: remaining connection slots are
reserved for roles with the SUPERUSER attribute`, which Rails serves as a 500. Nothing in a Rails boot
compares the promise against the server, so Zimmer does it in two places instead.

**`config/connection_budget.rb`** is the single source of truth. Two roles times two databases is four
ActiveRecord pools, and they have four different right answers — a flat number is correct for at most
one of them:

| Pool | Sized for | Why |
| --- | --- | --- |
| `web` → `primary` | Puma's threads (`RAILS_MAX_THREADS`, 3) | A request holds a connection for the request. |
| `worker` → `primary` | **every** GoodJob scheduler thread | An executing job holds its connection for the *whole job*: GoodJob's advisory lock is session-scoped, so it leases the connection stickily. Zimmer's agent jobs run for hours. |
| both → `cable` | concurrent in-flight broadcasts | `solid_cable` takes no advisory lock, so Rails leases per `INSERT` and hands the connection straight back. A broadcast from an hours-long agent job holds one for the write, not for the job. |

The same file derives GoodJob's queue string (`config/environments/*.rb` read it), so raising
`GOOD_JOB_AGENTS_THREADS` moves the pool that has to serve those threads along with it. They cannot
drift apart.

**A deploy is the peak, not the steady state.** kamal-proxy health-gates the cutover by running the
old and new containers *together* until the new one answers `/up` — so for that window every
connection exists twice. The budget multiplies by two for exactly this reason; a configuration that
only fits at steady state turns each deploy into a coin flip.

`ConnectionBudget.required_backends` is the resulting number. `infra/terraform/main.tf` refuses to
plan against a managed cluster whose **plan** cannot serve it (DigitalOcean allots 25 connections per
GiB of RAM, minus 3 reserved, and the ceiling is not otherwise tunable), and
`test/config/connection_budget_test.rb` asserts the Terraform default still equals the Ruby
derivation. To see the whole picture against a live server:

```bash
bin/rails db:connection_budget
```

It prints both halves — what the app commits to, what the server can serve — and exits non-zero when
the first exceeds the second.

## The Docker images

**`Dockerfile.base` → `ghcr.io/tadasant/zimmer-base`** — the heavy one. Two different workflows
publish it, and confusing them is a live trap — see
[Two paths rebuild the base image](#two-paths-rebuild-the-base-image). From `ruby:3.4.13-slim`, it
bakes in:

- Gems, pre-bundled to `/usr/local/bundle` with bootsnap precompiled
- Node.js 22, the Docker CLI, `gh`, the 1Password CLI
- `uv`/`uvx` and `flyctl`, by version and SHA-256
- Deno, by version and SHA-256 (`bin/install-deno`), which runs the TypeScript of
  [script triggers](/sessions/script-triggers/#what-the-code-can-reach)
- Playwright + Chromium and Puppeteer + Chrome (for browser-automation MCP servers)
- The npm and Python MCP packages listed in `mcp.json` (`bin/preinstall-mcp-packages`)
- The AIR CLI `@pulsemcp/air-cli@0.13.0` + adapters → `/opt/air-cli`
- The Codex CLI `@openai/codex@0.178.0` and Claude Code (via `bin/install-claude-code`)
- The Pi CLI `@earendil-works/pi-coding-agent@0.84.4`, and the three Pi extensions Zimmer
  loads into every Pi session, from `config/pi-extensions` → `/opt/pi-extensions` (see
  [Agent harness](/extend/agent-harness/))

**`Dockerfile` → `ghcr.io/tadasant/zimmer`** — the app image. Copies the app onto the base, re-runs
`bundle install` (which catches Gemfile drift against the base), precompiles assets, drops to
`USER 1000:1000`, and runs `bin/thrust bin/rails server`.

The build also closes `/usr/local/bundle`, which the upstream ruby image ships world-writable with a
missing `bin` on `PATH`, and then runs `scripts/assert-path-closed.sh`. That fails the build if any uid
but root and the app could write to a directory on `PATH`, to a file in one, or to the place a missing
entry would be created. It is what lets the app start `git` or `docker` by name while sessions run as
[uids of their own](#running-agent-sessions-as-their-own-uid).

### The app image knows which commit it is

The app image carries the commit it was built from, so a log record can say which deploy it came
from without anyone cross-referencing this workflow's job timings. `release-image.yml` (all three
build attempts) and `deploy-staging.yml` pass `GIT_SHA=<commit>` to `docker/build-push-action`;
`ARG GIT_SHA` / `ENV ZIMMER_GIT_SHA=${GIT_SHA}` in the `Dockerfile` carries it into the container;
`OtelLogsExporter` ships it as the `service.version` resource attribute on every exported log
record ([Observability](/operate/observability/#serviceversion-says-which-deploy-a-record-came-from)).

Two details are deliberate. The `ENV` sits at the very **end** of the final stage: an `ARG` produces
no layer, so a changed value invalidates the cache at its first *use* rather than at its
declaration — and this value changes on every commit, so an `ENV` placed above the `RUN` steps would
rebuild all of them on every build. And the `ARG`'s default is the **empty string**, not a
placeholder — a hand-run `docker build` bakes in nothing, and the exporter then omits
`service.version` rather than shipping a blank one.
`test/config/image_build_workflows_test.rb` asserts both ends of that wire and the `ENV`'s position,
because renaming either end alone — or hoisting the `ENV` — leaves every build green while doing
real damage silently.

### Two paths rebuild the base image

Nothing depends on a human remembering to rebuild the base, and a base image is not stale merely
because the "Build base image" workflow has not run since a `Dockerfile.base` change. The two paths
answer different questions. (A third, `deploy-staging.yml`, builds its own `zimmer-base:staging` and
never touches either of these tags.)

**`release-image.yml` — the repo declared something new.** On every push to main it hashes the
repo inputs `Dockerfile.base` consumes — `Dockerfile.base`, `Gemfile`, `Gemfile.lock`, `mcp.json`,
`config/pi-extensions`, and the scripts and key it runs from `bin/` and `config/claude_code` — into a content key, and looks for `zimmer-base:content-<key>`. Absent
means that exact declaration has never been published, so it builds and pushes the base itself before
building the app image FROM that tag. Present means reuse. So a `Dockerfile.base` change reaches
production on the merge that lands it, automatically, and a base build that *failed* cannot be skipped
by a later commit — the content tag is still absent.

**`build-base-image.yml` — the world outside the repo changed.** A patched `ruby:3.4.13-slim`, an apt
security update, a newer Claude Code on the stable channel. None of that moves the content key, so
`release-image.yml` cannot see it; the monthly cron (`0 6 1 * *`) and manual dispatch exist for exactly
this. It computes the key the same way `release-image.yml` does and promotes to `content-<key>` **and**
`:latest`, because a refresh published anywhere else is one the app image never picks up. It builds
uncached for the same reason: the layers a refresh exists to renew are precisely the ones whose cache
keys have not moved, so a cache hit replays the image it was meant to replace.

**Build, verify, then promote — in that order.** The refresh pushes first to a scratch tag
(`zimmer-base:unverified`) that nothing resolves. Only after the image has been pulled back from the
registry and checked does a manifest copy promote it onto `content-<key>` and `:latest`. The ordering
is load-bearing rather than tidy: `release-image.yml` treats the presence of a content tag as proof
that declaration built successfully and will not rebuild it, so an unverified image written there
would be served to every app image until a repo input happened to change.

The check itself (`.github/scripts/verify-base-image.sh`) runs inside the pulled image and asserts two
things — that every `name@version` pinned in `Dockerfile.base` or `config/pi-extensions` resolves at
that version, and that every path in the Dockerfile's `test -f` smoke checks exists. `test -f` at build time says a layer was produced;
only this says the tag the release path resolves actually serves it. It refuses an empty expectation
list, so it cannot pass by checking nothing.

Promotion is gated on `refs/heads/main`. A dispatch from any other ref builds and verifies and then
stops, leaving the shared tags alone — which is what makes the workflow safe to exercise from a
feature branch, and a base image built from unreviewed code is worse than a stale one.

### A PR that touches the images builds them

When a PR changes what the images are built from, `image_builds` in `ci.yml` builds the base image, then the
app image on top of it, and starts the tools sessions depend on inside the result. It publishes nothing,
and `all-checks-pass` waits for it. Such a PR's CI takes several minutes longer.

Without it, a change that only fails when both images are built is found on `main`, and no release can
be published until it is fixed.

`.github/scripts/image-inputs-changed.sh` holds the list of files that count: both Dockerfiles, everything
`Dockerfile.base` copies (so `Gemfile.lock` and `mcp.json` too), the scripts `Dockerfile` runs, and `ci.yml`.
`test/config/image_build_check_test.rb` fails when a new one is missing. The app image also copies the rest of the
repository, and a change there can still break its build on `main`, for example in `assets:precompile`.

The check always builds a new base image. A release reuses the published one when no base input changed, so
the two can differ in what is not pinned, such as apt packages.

### The docs never ship in the image

This documentation site is single-source. The only copy that exists is `docs/` in the repository,
built by Cloudflare Pages and served at [docs.zimmer.tadasant.com](https://docs.zimmer.tadasant.com).
A second copy bundled into `ghcr.io/tadasant/zimmer` would be one nobody deploys, nobody reads, and
nobody keeps true — the app never serves it, so nothing would ever surface the drift.

Nothing in `Dockerfile` is selective about this: the build stage does a blanket `COPY . .` and the
final stage a `COPY --from=build /rails /rails`. The docs stay out because of a single `/docs` line
in `.dockerignore`. That is a fragile place for an invariant to live — reorganize the file, or move
the docs to another path, and the second copy comes back silently.

So two checks assert the outcome instead of trusting that line. Both run
`scripts/assert-docs-excluded.sh`, which fails if it finds a top-level `docs/` directory, or —
anywhere under the tree it is pointed at — an `astro.config.*` or an `@astrojs/starlight` dependency
in a package manifest (skipping `node_modules`, where a vendored Starlight belongs to somebody else's
dependency tree). A scan it could not run exits non-zero too: a guardrail that reports OK when its own
machinery is broken looks exactly like a passing check, which is worse than no check at all.

The scan also skips the top-level `tmp/` and `log/` — anchored to the root it was pointed at, not
matched by name, so a `docs/tmp/` further down is still walked. Those are the two directories a
running test suite scribbles scratch directories into, and a directory that vanishes between
`find`'s readdir and its stat makes `find` exit non-zero, which reddens the guardrail over a race
with whatever else is running rather than over the invariant. What the prune costs differs by
caller: `.dockerignore` excludes `/tmp/*` and `/log/*` (keeping only the `.keep` placeholders), so
for the build-context audit the prune skips ground that is provably empty, while against the built
image `/rails/tmp` holds whatever the build's own `RUN` steps left there — see
[the docs guardrail does not look in the image's `tmp/`](/limitations/#the-docs-guardrail-does-not-look-in-the-images-tmp).
For churn anywhere else, the two reasons a scan can fail are told apart by retrying it: a tree that
changed underneath the walk clears on the next attempt, while a `find` that genuinely cannot run
fails every attempt and still exits 2, saying how many it took.

| Where | Against what | When it fires |
| --- | --- | --- |
| `Dockerfile`, final stage | `/rails` — the published image's own filesystem | during the release build, so an image carrying the docs is never pushed |
| `image_excludes_docs` in `ci.yml` | the real build context, via `Dockerfile.docs-audit` (busybox + `COPY . /ctx`) | on every PR, before merge |

The second is a proxy for the first, and a tight one: `COPY` can only read from the build context, so
docs absent from the context cannot reach the image. It exists because PR CI builds the app image only
[for a change to what the images are built from](#a-pr-that-touches-the-images-builds-them) — doing it on
every PR for a one-line assertion is not worth it — and catching the regression after merge is worse than catching it for a few megabytes of
busybox. The gap between them (an `ADD` from a URL, a `COPY --from` an outside image, a `RUN` that
fetches the docs over the network) is what the `Dockerfile`-side assertion is there to close.

Because the check is content-based rather than path-based, moving `docs/` to a new directory without
moving the `.dockerignore` line with it still fails. What it does **not** do is read `.dockerignore`
and look for a line — a check like that passes happily while a `COPY` reintroduces the docs by
another route.

:::caution[It matches the docs by their source, not their output]
`docs/dist/` — the *rendered* HTML Astro emits — carries no `astro.config.*` and no package manifest.
A copy of the built site at some path other than `docs/` would therefore slip past all three checks.
`docs/dist/` is gitignored and doubly excluded today, so this is a gap in what the guardrail proves,
not a hole anything currently walks through.
:::

Separately, `release-image.yml` carries `paths-ignore: ["**/*.md", "docs/**"]`, so a docs-only push to
`main` does not build an image at all.

### Extensions do ship in the image

The mirror image of the rule above, and it is the one that regressed. An
[extension](/extend/extensions/) is a Ruby object that changes how Zimmer itself drives a runtime —
which CLI adapter it spawns, which print-inference backend it uses, what environment it hands the
child process. It only does any of that in the container that runs it.

`.dockerignore` used to carry `/app/extensions/*/`, and that one line made the whole seam unreachable
in production. The failure was completely silent, by construction: `ExtensionRegistry` resolves
builtins with `safe_constantize` and skips the ones that no longer resolve — the mechanism that makes
deleting an extension safe — so the app booted, every seam fell back to native, and nothing anywhere
reported that an extension had been asked for and not found. It stayed that way long enough for the
only extension that ever shipped, `mcp_tool_search`, to be rewritten as a plain `AppSetting` column
instead. That is [#91](https://github.com/tadasant/zimmer/issues/91).

The exclusion was there to demonstrate removability, and it conflated two different things.
Removability is a property of the **source tree**: `rm -rf app/extensions/<id>/` drops the feature,
and the `safe_constantize` skip is what lets it drop with no core edit. Stripping the directory at
*image-build* time proves nothing about that, and it guarantees that the one build meant to carry an
internal-only feature never carries it.

The line is gone, and the opt-in mechanism it implied — `scripts/install-extension.sh`, a `docker cp`
into a running container plus a restart — is deleted with it. It wanted a shell on the production
host, which [Ops actions ship with the deploy](#ops-actions-ship-with-the-deploy) calls a defect to
design out; and whatever it installed vanished at the next deploy. An extension merged to `main` is
now in the next image, and an operator turns it on from Settings → Experimental. Nothing else. (One
extension is not merged to `main` and never will be — see
[An extension can also arrive from outside the image](#an-extension-can-also-arrive-from-outside-the-image).)

Enablement, not presence, is the safety property. A directory in `app/extensions/` does nothing
unless its class name is also in `Zimmer::ExtensionRegistry::BUILTIN_EXTENSION_CLASSES` — a core edit
that goes through review — and `Zimmer::Extension#default_enabled?` is `false`, so even then it is off
until somebody turns it on.

An absence is a hard thing to notice going missing, so two checks assert the outcome rather than the
text of `.dockerignore`. Both run `scripts/assert-extensions-shipped.sh`, which fails if
`app/extensions/` is absent, if `app/extensions/image_canary/IMAGE_CANARY.md` is missing, or if any
directory under `app/extensions/` arrived empty. A scan it could not run exits 2 rather than reporting OK, for
the same reason the docs guardrail does.

| Where | Against what | When it fires |
| --- | --- | --- |
| `Dockerfile`, final stage | `/rails` — the published image's own filesystem | during the release build, so an image with the seam stripped out is never pushed |
| `image_includes_extensions` in `ci.yml` | the real build context, via `Dockerfile.extensions-audit` (busybox + `COPY . /ctx`) | on every PR, before merge |

`app/extensions/image_canary/` is not an extension: it holds no Ruby, so Zeitwerk's
`collapse("app/extensions/*")` loads nothing from it, and it registers nothing. It exists only so the
check has something positive to find. The marker has to be one level down — the old rule excluded
subdirectories and left `app/extensions/CLAUDE.md` sitting at the top of the tree throughout, so a
marker there would have passed the whole time.

The empty-directory check is what covers the exclusions a single canary would not: a pattern like
`app/extensions/**/*.rb` leaves every directory standing and hollows out the ones that carry code,
and the canary, which holds no Ruby, would arrive intact. It is not depth-limited, because the code
an exclusion strips is routinely one level further down than the extension directory —
`app/extensions/CLAUDE.md` blesses a `lib/` driver script inside an extension, and a scan capped at
depth 1 would see `pty_transport/` still holding `lib/` and call the tree healthy.

`test/infra/extensions_shipped_in_image_test.rb` covers the half of this that needs no Docker daemon —
that the detector detects (including the exact tree the old rule produced, so it cannot pass
vacuously), that it does not fire on a healthy tree, that the canary is where the script looks, that
`.dockerignore` carries no pattern naming the path, and that both callers are still wired up.

### An extension can also arrive from outside the image

The rule above is about extensions whose code is *in the repository*. One is not:
`PtyTransportExtension` (id `pty_transport`) depends on internal-only techniques that are
deliberately not published, so `BUILTIN_EXTENSION_CLASSES` names the class and this repository
carries none of its code. Production gets it as a read-only bind mount, from a host directory the
private companion repo delivers alongside the catalog:

```yaml
# config/deploy.production.yml
volumes:
  - /opt/zimmer/extensions/pty_transport:/rails/app/extensions/pty_transport:ro
```

Mount **the extension's own subdirectory**, never `/rails/app/extensions`. Mounting the parent
replaces the in-image tree with the host's, which hides `app/extensions/CLAUDE.md` and
`app/extensions/image_canary/` — and the canary is the one thing the build guardrail above looks
for, so the guardrail would go on passing (it runs at build time, against a tree no mount has
touched) while the directory it protects was invisible at runtime.

A **missing or empty** host directory is inert: Docker creates the path, Zeitwerk's
`collapse("app/extensions/*")` finds no files, `safe_constantize` returns `nil`, the registry skips
the name, and headless inference stays on native `claude -p`. So the mount is safe to declare on a
host where nothing has been delivered yet — a fresh droplet, or a staging box that never gets the
extension at all.

Production eager-loads, so the code has to be on disk when the container **boots** — a container
already running when the files land does not pick them up. What reboots it is the delivery path
everything else here uses: a health-gated `kamal deploy` cutover, which needs no shell on the box
and holds the old container serving until the new one answers.

`test/config/kamal_deploy_config_test.rb` asserts the merged mount on both roles, and that nothing
mounts over `/rails/app/extensions` itself. `test/services/zimmer/extension_registry_test.rb`
asserts the other half: in this repository no built-in name resolves, so `register_builtins!`
registers nothing and every seam is native.

### Static files in `public/` are not digest stamped

`config.public_file_server.headers` in `production.rb` and `staging.rb` sets the cache header for
everything `ActionDispatch::Static` serves out of `public/` — `manifest.json`, `service-worker.js`,
`404.html`, the icons, and the precompiled asset bundle under `public/assets`.

The asset bundle is the exception that gets a year. Its filenames carry a content digest
(`tailwind-153f0432.css`), so a deploy that changes one changes its URL.
`DigestedAssetCacheHeaders` (`lib/middleware/`) wraps Static and rewrites `Cache-Control` on any
digest-stamped `/assets` response to `public, max-age=31536000, immutable`, so a returning browser
makes no asset requests at all. Under the one-hour header, a browser returning after an hour would
revalidate every one of the ~110 files the layout loads — two render-blocking stylesheets and each
importmap module Turbo and Stimulus need before the dashboard's board frame can start fetching —
before it showed anything. Propshaft's own dev server sets the same header, so this is
only visible in a deployed environment.

Nothing else in `public/` is digest stamped. Each of those files lives at a URL that never changes, so a far-future
`max-age` there pins whatever a browser fetched first — replace an icon or edit the manifest and the
change reaches nobody who already loaded the old one. The header is therefore one hour, not one year.

An hour still leaves already-cached copies stale for an hour, and copies fetched under an older,
longer header stale for as long as that header said. When you replace a file at a URL that has
already shipped, bump its `?v=` query in whatever references it — that is what the `?v=2` on
`/manifest.json` and the two reused icon `src`s is for.

:::caution[The AIR CLI version is pinned in two places]
`Dockerfile.base` bakes `@pulsemcp/air-cli@0.13.0`, and `AirPrepareService::AIR_CLI_VERSION` must
match. Nothing enforces that they agree. If they drift, the pre-baked CLI is ignored and every
worker `npm install`s a different version at runtime.
:::

### Which Claude Code version runs

In the production image, `bin/install-claude-code` is the only thing that installs one. It runs in the base image build, at
container boot, and daily from `ClaudeCodeUpdateJob`. The CLI's own background updater is off
(`DISABLE_AUTOUPDATER`).

It follows Anthropic's `stable` channel, which is about a week behind the newest release and skips
releases with major regressions. It never moves to an older version than the one installed.
`ZIMMER_CLAUDE_CODE_VERSION` in the deploy's environment changes that. Both `config/deploy.*.yml` files pass
it to the containers, and the workflow that runs the deploy exports it to Kamal from a repository variable,
as it does `ZIMMER_RELEASE_AGE_DAYS`. In the repository that deploys production, the variables have those same
names, and a malformed value stops the deploy. Staging's are `STAGING_CLAUDE_CODE_VERSION` and
`STAGING_RELEASE_AGE_DAYS` in this one. Set the variable, then run the deploy. Unset or empty means the default:

| Value | What is installed |
| --- | --- |
| unset or `stable` | the stable channel |
| `latest` | the newest release |
| `2.1.357` | exactly that release, newer or older |

To take a release early, for a fix or a new model, deploy with its number, then remove the variable.
The version stays until `stable` passes it.

A release is downloaded only after its checksum manifest verifies against Anthropic's signing key, kept in
`config/claude_code/release-key.asc`, and installed only if it matches the manifest. If either check fails, or
the download does, the installed version stays as it was. The boot marker records a failure at boot, and
the job logs one at WARN, or at ERROR if the signature is what failed.

#### When the signing key changes

The key is Anthropic's Claude Code release key, `31DD DE24 DDFA B679 F42D 7BD2 BAA9 29FF 1A7E CACE`,
created on 30 March 2026. It has no expiry date. Zimmer uses the copy in the repository and does not
look for a newer one, so it learns that the key was revoked or given an expiry only when somebody
updates that copy. If Anthropic starts signing with a new key, releases signed with it are refused
until then.

What a refusal does depends on where it happens:

- **A running worker or web container** keeps the version it has, and sessions keep starting on it.
  `ClaudeCodeUpdateJob` logs the reason at ERROR each day, which pages #alerts. After a restart, each session's
  log also says that the Claude Code update failed. If the installed version is already the one wanted,
  nothing is checked and nothing is logged.
- **A base image build** installs the release recorded in `config/claude_code/last-verified` instead, so
  images keep publishing. The record holds the SHA-256 values from a manifest whose signature was verified
  when it was written, and the download has to match. The build stays green, so the page from the daily job is
  what tells you. There is no page while the containers already have the version they want, such as a pinned
  one; the build's log then has the only record. Containers keep their own installed version; the recorded one is only what a new, empty
  volume starts with.

Only a refused signature uses the recorded release. A damaged signature file counts as one. If the
download fails or does not match its checksum, the base image build fails, and so does every later merge
until a build succeeds: rerun it, or revert the change that made a new base image necessary. If the recorded
release is no longer hosted, record a newer one. You can do that at any time, with steps 4 to 6 below.

To update the key:

1. Download it: `curl -fsSL https://downloads.claude.ai/keys/claude-code.asc -o config/claude_code/release-key.asc`
2. Run `gpg --show-keys config/claude_code/release-key.asc` and compare the fingerprint with the one on
   [Anthropic's setup page](https://code.claude.com/docs/en/setup). If they differ, stop.
3. If the fingerprint is new, change `FINGERPRINT` in `bin/install-claude-code` and the one above.
4. On Linux, check it against the real release:

   ```bash
   T=$(mktemp -d)
   env -u ZIMMER_CLAUDE_CODE_VERSION HOME=$T bin/install-claude-code
   ```

   Only one key is accepted at a time, so this fails until the channel's current release is signed with the
   new key. If it fails, wait.
5. Record that release, using a manifest whose signature you have checked:

   ```bash
   V=$(ls $T/.local/share/claude/versions)
   URL=https://downloads.claude.ai/claude-code-releases/$V
   curl -fsS $URL/manifest.json -o $T/manifest.json
   curl -fsS $URL/manifest.json.sig -o $T/manifest.json.sig
   mkdir -m 700 $T/gpg
   gpg --homedir $T/gpg --import config/claude_code/release-key.asc
   gpg --homedir $T/gpg --verify $T/manifest.json.sig $T/manifest.json
   jq -r '.version as $v | .platforms | to_entries[] | select(.key == "linux-x64" or .key == "linux-arm64")
     | "\($v) \(.key) \(.value.checksum)"' $T/manifest.json
   ```

   `gpg --verify` has to say "Good signature" and show the fingerprint from step 2. Its warning that the key is
   not certified is expected. Put the two lines `jq` prints into `config/claude_code/last-verified` in place of
   the old ones, then delete `$T`, which holds a download of about 300 MB.
6. Open a PR. Merging it builds a new base image, and the deploy brings the new key to the containers.

Do not work around a refusal by removing the check. A tampered release looks the same.

:::caution[`bin/docker-entrypoint` backgrounds the Claude Code installer]
It also backgrounds the Playwright browser install, so Rails can answer the health check instead of
waiting behind a 30s+ network operation. The block writes a readiness marker when it finishes and
exports `ZIMMER_BOOT_TASKS_MARKER`; the spawn path
[waits on that marker](/sessions/spawning/#the-boot-tasks-readiness-gate) so a session started
seconds after a deploy does not silently run the old CLI. The wait is bounded by
`ZIMMER_BOOT_TASKS_TIMEOUT_SECONDS` (default 120) — a hung update degrades loudly rather than
wedging the worker.
:::

## The workflows

Every job runs on a **GitHub-hosted runner**: `ubuntu-24.04` for almost every Linux job,
`ubuntu-latest` for the three that install no toolchain, `xcode-27` for the iOS
archives (macOS with the Xcode that has the iOS 27 SDK; `macos-latest` has no Xcode 27), and `macos-26` for the jobs that
boot a simulator ([why](/limitations/#the-ui-tests-run-on-ios-26-and-testflight-ships-an-ios-27-sdk-build)). Hosted runners are free and unmetered on a public repository, and nobody has to
keep a runner box alive for CI to run. See [Where CI runs](#where-ci-runs) for what that
means for a job.

| Workflow | Trigger | What it does |
| --- | --- | --- |
| `ci.yml` | PR + push to main | rubocop · brakeman · `Gemfile.lock` freshness · `test-unit` (Postgres + Redis containers) · `test-system` (Chrome browser suite) · `schema_verify` (round-trips `db/schema.rb` against `db/migrate/` on its own scratch Postgres) · GHCR-retention logic · docs site build · `shellcheck` over every tracked `*.sh` · `image_excludes_docs` (see [The docs never ship in the image](#the-docs-never-ship-in-the-image)) · `image_includes_extensions` (see [Extensions do ship in the image](#extensions-do-ship-in-the-image)) · `image_builds` (see [A PR that touches the images builds them](#a-pr-that-touches-the-images-builds-them)) · `all-checks-pass` (the aggregate gate). Every job except the gate is guarded to run only on `push` and on same-repo PRs, so a fork PR never checks out or executes fork code with this repository's tokens and caches. The gate itself is unguarded — it must never skip, or it would block branch protection — but it has no checkout step and only reads the other jobs' results. |
| `pr-auto-close.yml` | push to main + schedule + manual | Zimmer does not accept pull requests: this comments on and closes open PRs from outsiders, pointing them at the issue tracker. See [Outside pull requests are closed](#outside-pull-requests-are-closed) |
| `alert-ci-failure.yml` | any other workflow completing + manual | posts to #alerts in Slack when a workflow **fails on `main`**. See [CI failure alerts](#ci-failure-alerts) |
| `release-image.yml` | push to main (ignores `**/*.md`, `docs/**`) | rebuilds `zimmer-base:content-<key>` first when any of the base inputs changed, then builds and pushes `zimmer:{version, latest, sha-…}`, [retrying up to three times](#the-release-build-retries-ghcr-on-the-way-in-and-on-the-way-out) at three of the four points it touches GHCR — the login, the base manifest read, and the app build's pull and push (the base build itself is still single-shot) |
| `build-base-image.yml` | manual + monthly cron | refreshes the base image for changes that move no repo input — base-OS/apt patches, Claude Code, npm packages under a pinned one. Builds uncached to a scratch tag, verifies the published image against `Dockerfile.base`'s declarations, then (from main only) promotes it onto `zimmer-base:{content-…, latest}`. See [Two paths rebuild the base image](#two-paths-rebuild-the-base-image) |
| `deploy-staging.yml` | manual only | see below |
| `teardown-staging.yml` | nightly cron + manual | `terraform destroy` of the staging droplet. The nightly run is **conditional** — it tears staging down only on the days nobody deployed to it (see [Staging is torn down on the days it is not used](#staging-is-torn-down-on-the-days-it-is-not-used)). A manual dispatch destroys unconditionally; a powered-off droplet still bills, so destroying is the only way to stop the charge. |
| `ghcr-retention.yml` | weekly cron + manual | prunes GHCR to ≤50 versions, plus those in `scripts/ghcr_protected_versions.txt` (see [Keeping an older image](#keeping-an-older-image)) |
| `open-transcripts-drift.yml` | daily cron + manual + PR/push touching the vendored files | re-fetches the upstream OpenTranscripts files pinned in `vendor/open_transcripts/UPSTREAM.json` and fails when the bytes have moved (see [Transcripts](/sessions/transcripts/)). Deliberately not on every PR — an upstream commit must not turn unrelated pull requests red. A scheduled failure reaches Slack through `alert-ci-failure.yml`. |
| `domain-cert-staging.yml` | weekly cron + manual + `workflow_call` | issues/renews the Let's Encrypt cert for `var.domain` via ACME DNS-01 and pushes it to the droplet (see [Custom-domain HTTPS](#custom-domain-https-over-the-tailnet)). The **scheduled** run is guarded by the same droplet check as the teardown: with staging down there is no box to push a cert to, so it skips the week rather than failing. |

### Dependency updates and the repository's security settings

`.github/dependabot.yml` asks Dependabot for version updates once a week. Minor and patch updates
arrive as one grouped PR per ecosystem, and one per directory for npm. A major arrives alone, so a
breaking one cannot hold up the rest.

| Ecosystem | What it covers |
| --- | --- |
| `bundler` | the app's gems |
| `npm` | the root, `docs/`, `config/pi-extensions/` (a bump there needs the [live Pi tests](/sessions/runtimes/#pi-brings-no-mcp-hooks-or-plugins-of-its-own), which CI cannot run), and `scripts/notes-editor/` (a bump there needs the [bundle rebuilt](https://github.com/tadasant/zimmer/blob/main/scripts/notes-editor/README.md)) |
| `github-actions` | the workflows |
| `docker` | the dev container's Ruby, patch releases only |
| `terraform` | the DigitalOcean provider, when a release falls outside `~> 2.43` |
| `swift` | the iOS app's packages, through the `Package.resolved` inside `Zimmer.xcodeproj` |

The file's header lists what is left out and why. The main gap is `Dockerfile.base`: Dependabot cannot
read its Ruby version or the Codex, Pi CLI and AIR CLI versions, so those move by hand. An update that would
break the app is held with an `ignore` entry whose comment gives the reason.
`test/config/dependabot_config_test.rb` fails when a lockfile is committed in a directory the file does
not name.

**A new release waits seven days.** Every entry sets `cooldown`, because CI runs a dependency's new code
as soon as its PR opens, and a malicious release is usually found and pulled within days. The cooldown
does not apply to security updates.

`pr-auto-close.yml` leaves `dependabot[bot]` PRs open. A Dependabot PR is a same-repo branch, so CI runs
on it, but GitHub gives it no Actions secrets. Nothing in this repository merges it automatically: it
goes through review like any other PR.

The repository's security settings are not in a file. They live under **Settings → Code security**.
Secret scanning, push protection, private vulnerability reporting, Dependabot alerts and Dependabot
security updates are on. A security update opens as soon as an advisory lands, grouped into one PR per
ecosystem and directory.

**An advisory Dependabot cannot patch is fixed with an npm `overrides` entry.** When a parent
package pins the vulnerable version, the security-update job fails with `security_update_not_possible`
and [pages #alerts](#ci-failure-alerts). Bumping the parent fixes it when a release allows the
patched version. When none does, add an `overrides` entry to that directory's `package.json` and
prove the build is unchanged. Three are in place:

| Directory | Override | Pinned by | Proof it is safe |
| --- | --- | --- | --- |
| `/` | `postcss-selector-parser` `^6.1.5` | `@tailwindcss/typography`, which pins `6.0.10` even at its latest release | `app/assets/builds/tailwind.css` is byte-identical with and without it |
| `docs/` | `css-select` `^7.0.0`, which brings in `domutils` 4 | `svgo@4` (under `astro`), which wants `^6`, and `css-select` 6 wants `domutils` 3 | `astro check && astro build` output is byte-identical, and `svgo`'s own plugin fixtures all pass on `css-select` 7 |
| `docs/` | `css-what` `^8.1.0` | `svgo@4` directly, which wants `^7` | same as the row above, since `css-select` 7 asks for `css-what` 8 itself |

**Override the package that asks for the vulnerable version when a newer major of it accepts the
patched one.** The `domutils` advisories are patched through `css-select`, not through `domutils`.
`domutils` 4 no longer exports `isTag` and its siblings, which `css-select` 5 calls through its
default adapter, so forcing `domutils` alone makes those calls throw. The docs build stays green
anyway, because `svgo` passes its own adapter. A passing build is not enough: call the overridden
package directly.

`css-select` 7 and `css-what` 8 are ESM-only. Astro imports them as ESM; loading `svgo` with `require`
needs a Node that can `require` ESM, which the 22.23 minimum in Astro 7.5 already guarantees. Remove an override once the
parent's own range allows the patched version.

**A transitive gem Dependabot cannot patch is fixed with a conservative lock update.** Dependabot's
bundler security job has failed with `security_update_not_possible` for gems the Gemfile does not
name: `rack`, `websocket-driver`, `crass`, `mail` and `json`. Each time it reported "Requirements to
unlock update_not_possible", an empty `conflicting-dependencies` list, and a "latest resolvable"
version that `bundle lock` resolves past without conflict. Why its resolver stops there is not
established. The job runs with `allowed-updates: direct` (no `allow:` in `dependabot.yml`), but the
npm security jobs run with the same setting and do patch transitive packages. The workaround is
`bundle lock --conservative --minor --update <gem>...`, then a PR for the lockfile. That moves only
the named gems and prefers minor and patch releases; add `--strict` to forbid anything larger. Check
first that the advisory lists a patched version.

### Outside pull requests are closed

Zimmer does not accept pull requests. `pr-auto-close.yml` lists the open ones and closes those from
outsiders, with a comment that points to the issue tracker. It runs on every push to `main`, and on a
schedule for days without one.

**An outsider's PR can stay open for hours.** The schedule asks for two runs an hour, but GitHub starts few of
them: from 25 to 27 December 2026 there were 11, between 3 and 7 hours apart. A push to `main` normally
starts one straight away.

It does not react to a PR being opened, because the event that would let it, `pull_request_target`, is
[blocked by default in public repositories](https://github.blog/changelog/2026-11-02-pull_request_target-blocked-by-default-december-2).
A push to `main` and the schedule need no exception to that policy. Both run the workflow file on `main`,
check nothing out, and run no code from a PR. Only one run works at a time, whatever started it.

A PR is closed only if all of the points below are true. Anything unclear leaves it open. The run fails, which
reaches #alerts, when a request to GitHub fails (after up to three retries for a temporary error) or GitHub
gives an answer the script does not know. Every run also asks for the repository owner's access first, and
fails if the answer is wrong, so a lookup that has stopped working shows at once.

- It comes from a fork. Opening a PR from a branch of this repository takes write access.
- GitHub does not list its author as the owner, a member or a collaborator.
- Its author is not `dependabot[bot]`, `tadasant-zimmer-agent[bot]`, or a login in the
  `AGENT_APP_BOT_LOGINS` repository variable.
- Its author has no write access to the repository.

To see what it would close, run the workflow by hand from the Actions tab: it only lists them unless you
tick **Close them**. It closes at most ten in a run. To keep an outsider's PR open, make its author a
collaborator; one that is just reopened is closed again.

GitHub turns off schedules in a public repository after 60 days without activity. If that happens,
enable the workflow again in the Actions tab.

### CI failure alerts

When **any** workflow in this repo fails on `main`, `alert-ci-failure.yml` posts the
repo, the workflow, the commit subject, the author and a link to the run into **#alerts**
in the Tadasant Slack workspace. A failed Dependabot update job counts. GitHub reports it as a run
on `main` named `<ecosystem> in <dir> for <package> - Update #<n>`, with the path
`dynamic/dependabot/…`. It still pages, under its own headline: "Dependabot could not complete an
update on `main`". The message links to the open Dependabot alerts and carries no commit line,
because the commit at the head of `main` did not cause it. The automatic re-run below skips these
runs, so nothing holds the page back. A failed security update means an advisory is still
unpatched, so it is never silenced. Any of your other repos can carry the identical
listener under the identical secret names; if so, keep them symmetric and change them
together.

It listens with `workflows: ["*"]`, which matches every workflow in the repo — so a
workflow added later is covered the day it lands, with nobody having to remember to wire
it up.

It needs two repo secrets — `SLACK_BOT_TOKEN` and `SLACK_ALERTS_CHANNEL_ID`
([Provisioning and secrets](/operate/provisioning/#slack-ci-failure-alerts)). Without
them it logs a warning and exits 0: a missing alert secret must not turn into a second
red X on `main`. With them, a Slack rejection *does* fail the job, because a rejected
alert is a silently broken alert and this is the only place it can surface.

**A job GitHub never gave a runner is re-run before anyone is paged.** A hosted job
that waits about 15 minutes without a runner ends with the annotation "The job was not acquired
by Runner of type hosted even after multiple attempts". GitHub gives it up, not this repo, and no
setting here changes that. A shortage of macOS arm64 runners does this to the iOS jobs in
`ci.yml`, the jobs of `ios-ui-tests.yml` and the `upload` job in `testflight.yml`; GitHub marks
such a job "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer
queue times". It applies to any workflow, though. When a failed attempt-1 run has such a job,
`.github/scripts/rerun-unacquired-jobs.sh` re-runs its failed jobs and waits for the result. If the
re-run loses its runner again, and nothing else failed, it re-runs again, up to six re-runs inside
170 minutes. A shortage outlasted two 15-minute waits on
[run 44137247444](https://github.com/tadasant/zimmer/actions/runs/44137247444) on 2026-11-17. It
stays quiet if a re-run passes. It pages, with a *Note:* line saying what happened, if a re-run gets
a runner and fails, never finishes or could not be started, or if the shortage outlasts the budget.

**A job whose runner GitHub lost mid-job gets one re-run too.** Such a job concludes `failure`
with the annotation "The hosted runner lost communication with the server": no step finishes, and
no log or artifact survives. It took the `operations` shard of `ios-ui-tests.yml` 62 minutes into
[run 47758280816](https://github.com/tadasant/zimmer/actions/runs/47758280816), inside its
75-minute timeout. It counts only when that annotation is the job's only failure-level one, so a
step that failed for real before the runner went still pages. The same script re-runs it on the
same terms as a job with no runner, but a runner lost mid-job is a reason to re-run only on
attempt 1: one lost on any automatic re-run pages. The annotation also covers a job that starves
its own runner of memory or CPU, and a second loss in a row points there.

**A lone failed job of `ios-ui-tests.yml` gets one re-run too.** A simulator on GitHub's Mac can freeze
for a minute just after it boots, and then whichever test is running fails
([Limitations](/limitations/#one-failed-ios-ui-job-on-main-is-re-run-before-anyone-is-paged)). The re-run
gets another Mac. It stays quiet if that passes, and pages, naming the job, if it fails. Two or more
failed jobs in one run page at once, unless a lost runner beside them earns the run its re-run. A job that
failed with an app crash always pages at once: `ios/bin/ui-test` marks one with an error annotation titled
"The app crashed", which the script reads. It looks for a crash report and for XCTest's line that the app
ended unexpectedly, because either can be missing. The step's `RETRY_LONE_FAILURE` names the workflow. The bullets
below apply to this re-run as well, and a superseded run pages if the same job also failed on the first
attempt of the newest run.

- It waits in the same job rather than letting each attempt report for itself. Whether a re-run
  requested with `GITHUB_TOKEN` fires a `workflow_run` event when it completes has varied: none
  did on 2026-10-29, and one did on 2026-11-17, which paged `#alerts` twice for one run. So the
  listener that re-ran a run owns its answer. A listener woken by a later attempt that
  `github-actions[bot]` triggered stays quiet, but only while another `CI failure alert` run is
  still in progress to answer for it; a later attempt anyone else re-ran pages. A later re-run is
  not started with under 30 minutes of the budget left, because it could not finish in time.
- It re-runs only a run that is still the newest of its workflow on `main`. A re-run joins the
  workflow's concurrency group, so re-running an older commit would cancel the newer commit's
  run, and a cancelled run never pages.
- A superseded run waits for the newest run of the same trigger to finish, inside the same 170
  minutes, and so does a re-run that was cancelled. Nothing needs a human while that answer is
  coming: a failed newest run reaches this same listener, where a lost runner gets its re-runs
  and anything else pages. It stays quiet once that run has finished with `success` or a failure
  the listener hears, having not skipped any job the older run left unfinished. It pages if that
  run ends any other way (`cancelled` with nothing newer is the usual one), does not contain the
  older commit, skipped one of those jobs, or has not finished when the wait runs out. That last
  one can page for a run that goes on to pass, which is the safe way round.
- A dispatched run always pages on this path, because its inputs are its own and no other run
  answers for them.
- A job that really failed beside the lost one, and is not a lone iOS UI failure, pages at once on the
  superseded path. Otherwise it gets the one re-run it shares with the lost runner, and pages if it
  fails again. `all-checks-pass`
  does not count: it fails because the lost job did not pass.
- Any answer the script cannot reach pages.
- `rerun-unacquired-jobs_test.sh`, in `ci.yml`'s `shellcheck` job, drives every verdict
  against a stub `gh` and prints each one's `page=` and `note=`.

Four details worth knowing before you touch it:

- It fires on an **allowlist** of conclusions — `failure`, `startup_failure`,
  `timed_out` — never on "not success". `ci.yml` sets `cancel-in-progress`, so two
  pushes to `main` in quick succession cancel the first run, and a *cancelled* run must
  not page anyone. The corollary is that a run which never starts is never alerted on:
  if no runner ever picks a job up, the run **queues**, and GitHub cancels it after
  ~24h as `cancelled`, which is indistinguishable from a deliberate cancel
  ([Limitations](/limitations/#a-queued-run-that-never-starts-is-never-alerted-on)).
- `["*"]` matches the alert **itself**, and `workflow_run` chains several levels deep, so
  the job excludes itself by comparing against the literal name `'CI failure alert'`.
  **Rename the workflow and you must update that literal**, or it starts alerting on its
  own runs ([Limitations](/limitations/#the-ci-failure-alert-cant-be-exercised-from-a-pr)).
- `workflow_run` only ever triggers from the copy of the file on the **default branch**,
  so editing it on a PR branch changes nothing until it merges. To prove Slack delivery
  works, run the workflow's `workflow_dispatch` trigger by hand — it posts a smoke-test
  message instead of an alert.
- The re-run step has a 180-minute `timeout-minutes`, the Slack step 5, and the job 195.
  A step timeout fails that step and the alert still posts; a job timeout would post
  nothing. Keep the script's `WAIT_MINUTES` below the step limit, and the step limits below
  the job's.

### Where CI runs

Every job's `runs-on` is a hosted label written out literally — never `self-hosted`, and
never an expression a variable or input could point elsewhere. The repository is public,
and a self-hosted runner executes whatever a pull request's workflow tells it to.
`test/config/github_hosted_runners_test.rb` fails the build on any other `runs-on`, on a
job with no `timeout-minutes` (GitHub's default is six hours), and on a `ruby/setup-ruby`
step that asks for a self-hosted toolcache.

Linux jobs pin `ubuntu-24.04` rather than following `ubuntu-latest`, because
`ruby/setup-ruby` builds only the then-newest patch of each Ruby series for a newly added
image, so older patches never exist on it: a pin that ubuntu-26.04 lacks fails every Ruby job
in its setup step. Moving to a newer image goes with checking that it has the pinned patch.

A hosted runner starts empty every time, so a job installs or configures everything it
needs in-job:

- **Ruby and gems come from `ruby/setup-ruby` with `bundler-cache: true`.** It installs
  Ruby 3.4.13 (the `ruby-version` pin) and restores the bundle from the Actions cache keyed
  on `Gemfile.lock`.
  `verify_lockfile` alone sets `bundler-cache: false`, because it only runs `bundle lock`.
- **Postgres and Redis are containers on dynamic host ports.**
  `.github/scripts/start-test-services.sh` starts them and writes the assigned ports into
  `DATABASE_PORT` / `REDIS_URL`. They are not `services:` entries, so that a pull Docker Hub refuses
  can [come from a mirror](/operate/testing/#a-refused-image-pull-does-not-fail-ci).
- **`test-unit` is four matrix shards, each `PARALLEL_WORKERS=4`**, the vCPU count of a
  standard hosted Linux runner, and **`test-system` is five, each `PARALLEL_WORKERS=1`**,
  which keeps it to one Chrome per runner. How a shard picks its tests is on
  [Testing philosophy](/operate/testing/#the-suites-are-sharded-by-test). The browser is the
  Google Chrome the hosted image ships, named through `CHROME_BIN`.
- **Deploy jobs bring their own access.** SSH keys are written from secrets into `~/.ssh`
  in the job, Terraform comes from `hashicorp/setup-terraform`, Kamal is `gem install`ed at
  the locked version, and the tailnet is joined with `tailscale/github-action` and a
  single-use `tag:zimmer-ci` key minted per job from the `TS_CI_OAUTH_CLIENT_ID` OAuth
  client (`.github/scripts/tailnet-authkey.sh`). The static `TS_CI_AUTHKEY` is only a
  warned fallback. A check after the join fails the job if the runner did not authenticate.
- **Image builds free disk first.** A hosted runner guarantees about 14 GB free, and a
  base-image build wants more, so the three image-building jobs delete the .NET, Android,
  GHC and CodeQL toolchains the image ships before the first layer lands.
- **Image builds get a private `DOCKER_CONFIG` and name their builder explicitly.**
  Every job that runs `docker/build-push-action` exports a fresh
  `DOCKER_CONFIG` under `$RUNNER_TEMP` before its first `docker/*` step, and passes
  `builder: ${{ steps.buildx.outputs.name }}` to each build. See
  [Why image builds isolate their Docker config](#why-image-builds-isolate-their-docker-config).
  `test/config/image_build_workflows_test.rb` fails the build if a workflow adds a
  `build-push-action` step without both.

### Why image builds isolate their Docker config

A hosted runner is single-tenant, so on it this guard costs nothing. It exists for any
runner host whose workers execute as the same OS user with no per-job `DOCKER_CONFIG`,
which share one `~/.docker` — one `config.json` and one `buildx/current`. Both are then
mutable state that any job can overwrite at any moment, which produces the failure below.

`docker/setup-buildx-action` creates a builder with `docker buildx create --use`, and
`--use` writes the *shared* current-builder file. `docker/build-push-action` reads that
same file to decide which builder to build on — it does not remember which builder its
own job created. So a build step that starts after a co-tenant job's `--use` lands
silently builds on **that job's** buildkit container. When the co-tenant finishes,
`setup-buildx-action`'s post step runs `docker buildx rm`, which stops the container
and deletes its instance file. The victim's in-flight build sees:

```
ERROR: failed to build: failed to receive status: rpc error: code = Unavailable
desc = closing transport due to: ... received prior goaway: ... debug data: "graceful_stop"
ERROR: no builder "builder-<some-other-jobs-uuid>" found
```

The tell is that the UUID in the error is **not** the one the job's own "Set up Buildx"
step printed. The shared `config.json` has the matching hazard: a `docker logout ghcr.io`
against it strips GHCR credentials out from under a concurrent job's push. In
`build-base-image.yml` that logout is `docker/login-action`'s post step; in
`release-image.yml` it is an explicit final step, and it is guarded — see
[The login and the base resolve retry too](#the-login-and-the-base-resolve-retry-too).

A per-job `DOCKER_CONFIG` under `$RUNNER_TEMP` gives each job its own current-builder
file and its own credential store, which removes both races; the explicit `builder:`
input makes the binding unambiguous even if that state is ever shared again.

It is exported from a step rather than declared in job-level `env:`:

```yaml
- name: Isolate Docker client state for this job
  run: |
    cfg="${RUNNER_TEMP}/docker-config"
    rm -rf "$cfg"
    mkdir -p "$cfg"
    echo "DOCKER_CONFIG=$cfg" >> "$GITHUB_ENV"
```

The `runner` context is [not available in `jobs.<job_id>.env`](https://docs.github.com/en/actions/reference/workflows-and-actions/contexts#context-availability),
so `DOCKER_CONFIG: ${{ runner.temp }}/docker-config` there expands to the empty string
and silently points every build at `/docker-config`. A step's `run:` always has
`$RUNNER_TEMP`. `image_build_workflows_test.rb` asserts both the step form and that it
precedes every `docker/*` step.

### The release build retries GHCR, on the way in and on the way out

`release-image.yml` talks to GHCR at both ends of one step. It builds `FROM
ghcr.io/tadasant/zimmer-base:latest`, so buildkit **pulls** that image's layers for the length of the
build, and it **pushes** the finished image at the end. When GitHub applies a secondary rate limit to
the account — which it does across the whole account, not per workflow — either end starts failing.

Three shapes observed so far, one cause:

```
#10 ERROR: failed to copy: httpReadSeeker: failed open: unexpected status from GET request to
https://ghcr.io/v2/tadasant/zimmer-base/blobs/sha256:…: 403 Forbidden
denied: permission_denied: … "You have exceeded a secondary rate limit."
```

```
ERROR: failed to solve: failed to copy: httpReadSeeker: failed open:
content at https://ghcr.io/v2/tadasant/zimmer-base/manifests/sha256:… not found: not found
```

```
#19 ERROR: failed to push ghcr.io/tadasant/zimmer:sha-…: unexpected status from HEAD request to
https://ghcr.io/v2/tadasant/zimmer/blobs/sha256:…: 403 Forbidden
```

The middle one is a lie worth recognizing: it reads as a missing manifest, but under throttling GHCR
returns 404 for content it is simply refusing to serve — the same digest pulls fine minutes later. The
third is the push side, and it is the reason the retry wraps the whole step rather than the pull: by
the time it fires, the image is built and the only thing left to fail is the upload.

None of the three means the images are damaged or the credentials are wrong. On 2026-08-06 the same
throttle took out this workflow and the production deploy in a different repo inside the same two
minutes, and `docker login` had succeeded seconds before the deploy's pull was refused.

`Resolve base image` is not what failed in any of them. It resolves the manifest through
`docker buildx imagetools inspect` for real, and in the red runs it passed *correctly* — the image
genuinely existed. What fails is the layer traffic after it, once the build is already underway.

#### Three attempts, escalating backoff, and a probe that says which side broke

The app build runs up to three times: `Build and push`, `Build and push (retry)` after 90 seconds,
`Build and push (final attempt)` after a further 240 seconds. Every attempt but the last carries
`continue-on-error`, and each is gated on *all* the attempts before it having failed. Only the last
one can fail the job.

The backoff escalates rather than repeating because the throttle is account-wide and has outlasted a
single 90-second wait. `continue-on-error` on the earlier attempts is load-bearing twice over: it
swallows their failure, and it keeps the job green so that the implicit `success()` on the later
attempts' `if` lets them run at all. The two backoff steps between them carry it for the second reason
only — a probe that exits non-zero would otherwise fail the job, and every later step, including the
remaining attempts and the production notify, would skip on its own implicit `success()`. The retry
chain would sit there intact and unreachable.

The retry is **blind** — it does not inspect the error. That is deliberate. The same throttle has
already worn three different HTTP shapes, and gating on an error signature would trade a rare wasted
rebuild for a missed retry the next time GitHub picks a fourth. Instead the gap between attempts runs
`.github/scripts/await-ghcr.sh`, which reads a manifest from each package the build touches — the base
image it pulls `FROM` and the app repository it pushes to, since a throttle need not hit both — and
reports the result as a workflow annotation:

- **Either probe refused** — GHCR was refusing this account, and the annotation says which package.
  The registry is the suspect.
- **Both answered** — the build itself is the likelier suspect, so read the build log. Note this is
  evidence, not a verdict: both probes are *reads*, so they cannot clear a write-side throttle, which
  is the exact shape the 2026-08-06 push failure took. Check whether the build died on the pull or the
  push before concluding.

That is the line to look for on a run that exhausted its attempts, because the attempts themselves are
unhelpful to read: a step that failed under `continue-on-error` renders with a red ✗ against a green
job, since GitHub has no separate rendering for it.

The retry is not free, and the cost is lopsided in a useful direction. Every attempt runs on the same
buildkit instance — `builder:` names the one this job created, and it lives for the whole job — so a
retry resumes from that builder's local cache rather than starting cold. A **push**-side failure is
therefore cheap to retry: the image is already built, and the second attempt re-does little more than
the export. A base-**pull** failure early in the graph is the expensive one, because there is nothing
cached to resume from yet. (The GHA cache is no help either way on a retry: `cache-to` exports nothing
from a failed build.)

The floor is the backoff itself. A genuinely broken build — one that fails for an ordinary reason and
will fail three times — now takes 330 seconds of waiting plus three builds to go red, and
`concurrency: release-image` with `cancel-in-progress: false` makes the next push queue behind all of
it. That is the trade: slower bad news, in exchange for not paging anyone over a registry hiccup.

Every attempt takes its tag list from the `tags` output of `Compute version` rather than spelling it
out three times, and `image_build_workflows_test.rb` asserts the chain stays wired: attempts in order,
each gated on every prior one failing, identical build inputs, `continue-on-error` on all but the
last, and a probing backoff step in every gap. Each of those, alone, is enough to produce a workflow
that publishes nothing and reports the release green.

#### The login and the base resolve retry too

The build attempts are not the only place this job touches GHCR, and for a while they were the only
place that survived it touching back.

**`Log in to GHCR`** was a plain `docker/login-action` step, which tries once. On 2026-09-02 that cost
a release outright: 48 seconds in, ghcr.io failed to complete a TLS handshake, and every step after
the login — buildx, the base resolve, all three build attempts, the production notify — skipped.

```
Error response from daemon: Get "https://ghcr.io/v2/": Get "https://ghcr.io/token?…":
net/http: TLS handshake timeout
```

Nothing about that commit caused it. The step now runs `.github/scripts/ghcr-login.sh`, which does the
same `docker login --password-stdin` the action does — same registry, same `github.actor`, same
`GITHUB_TOKEN` — up to three times, backing off 90 then 240 seconds, on the same reasoning and the same
numbers as the build attempts. It is blind for the same reason too: this registry's failures have worn
a 403, two different 404s, and now a transport error with no HTTP status at all.

Two things it deliberately does not do. It does not retry an **empty** `REGISTRY_PASSWORD` — a missing
credential is a configuration fault, and three attempts at it only delay the diagnosis by 330 seconds.
And it does not carry `continue-on-error`: once the attempts are spent the login must fail the job,
because an unauthenticated build fails later and less legibly. Registry output is fenced with
`::stop-commands::` before being echoed, since a daemon error line beginning with `::` would otherwise
be read as a workflow command.

Because the login is a `run:` step rather than an action, there is no post step to log out. A final
`Log out of GHCR` step with `if: always() && env.DOCKER_CONFIG != ''` replaces it. The logout itself is
belt and braces — the credential lands in this job's private `$DOCKER_CONFIG` and holds a
`GITHUB_TOKEN` that expires with the job — but the guard is not. `always()` also fires on the runs
where `checkout` or the isolation step itself failed, and `DOCKER_CONFIG` is empty on exactly those, so
an unguarded logout would write to the **shared** `~/.docker` above and strip a co-tenant job's GHCR
credentials. A post step could not reach that state, because it runs only if its own step did.

**`Resolve base image`** retries its `imagetools inspect` three times, 5 then 15 seconds apart. That
read does not fail the job — it fails *closed* into `need_base=true`, which is worse in its own way: a
hiccup escalates into a *full base rebuild and push* against a registry that may already be refusing
the account. It cannot read the error to decide, because the one shape that would look like "genuinely
absent" is a 404, and a 404 on a manifest is exactly what this throttle has already impersonated. The
backoffs are seconds rather than 90/240 because the wait is paid on the ordinary path too: a base
declaration that genuinely changed is absent, so it exhausts the retries every time. 20 seconds is a
rounding error against the base build that follows; 5.5 minutes on every base bump would not be. When
all three reads come back empty the step says so in a `::notice::`, so a base build that then fails on
registry errors reads as a throttle rather than as a broken `Dockerfile.base`.

`Build & push base image` is still single-shot. A throttle that survives the resolve's retries and
then kills the base build fails the job before the app build's first attempt is ever reached. That
path has not bitten yet; all the observed failures were the app build and the login.

`build-base-image.yml` also still logs in with a plain `docker/login-action`, and that is the
deliberate half of the same line. It runs monthly and on `workflow_dispatch`, so a failed login is
already in front of a human who can press re-run; `release-image.yml` is the one that fires unattended
on every push to `main`, where nobody is watching and the next push queues behind it.

`ghcr_login_test.rb` drives the login script with `docker` stubbed on PATH and `sleep` stubbed out —
succeed-first-time, fail-twice-then-succeed, never-succeed, empty token, and a forged `::error::` line
from the registry — because a retry whose failure path has never run is not a retry, and ghcr.io
cannot be asked for a TLS timeout on demand. `image_build_workflows_test.rb` holds the wiring: that
the login runs the script rather than the single-shot action, that its backoff list is non-empty and
numeric, that it runs after the `DOCKER_CONFIG` isolation and before the first build attempt, and that
the base resolve's read sits inside a loop with a backoff.

### Keeping an older image

Retention goes by version number alone and cannot see what is running, so an installation that pins an
older image can lose it. List the image's digest (or a tag) in `scripts/ghcr_protected_versions.txt`.
Retention then keeps it, with its child manifests, on top of its normal selection of at most 50. If a listed image is not in the
registry, the run fails before deleting anything.

If an image you still need was already deleted, GitHub can undelete it for 30 days, with the same tags
and digest. Find its version id in the log of the retention run that deleted it, then run the
`GHCR retention` workflow by hand with `restore` set to that id. List the image as above before the next
scheduled run, or that run can delete it again. Do not rebuild it: a rebuild has a different digest.

### Staging deploys are Kamal container swaps onto a persistent droplet

The droplet is no longer cattle *within* a run of use. Terraform provisions it **once** and then
leaves it alone; Kamal deploys the app onto it. (It is torn down between runs of use, on a nightly
cron — see [Staging is torn down on the days it is not
used](#staging-is-torn-down-on-the-days-it-is-not-used).) `deploy-staging.yml`:

1. Builds the base image (`:staging`) and app image (`:staging-<sha>`).
2. Chooses the droplet size (see [The droplet size is chosen before the
   apply](#the-droplet-size-is-chosen-before-the-apply)), then `terraform apply` — reconciles the
   **existing** droplet through remote state. It does not reap anything, and a re-run updates in
   place rather than recreating.
3. Joins the tailnet, resolves `zimmer-staging`'s peer IP from `tailscale status --json`, and loads
   the Kamal deploy key.
4. `kamal accessory boot all -d staging`, then `kamal accessory reboot devdb -d staging`, then
   `kamal deploy -d staging --version=<tag> --skip-push`. The boot line is unconditional, because
   `kamal deploy` on its own does not boot accessories and a newly declared one would otherwise never
   appear; it costs nothing to repeat, since `accessory boot` skips a host that already has the
   container. That skip is by *existence*, though, and a **stopped** container exists — so `devdb`,
   and only `devdb`, is rebooted rather than booted, making a deploy the way to recover a stopped one
   ([#419](https://github.com/tadasant/zimmer/issues/419)). `reboot` stops and prunes the container
   before re-creating it, which is safe here only because `devdb` declares no volume;
   `test/config/devdb_accessory_test.rb` fails the build if that line ever names an accessory that
   does. Production's pipeline, in the companion repo, runs **both** lines before its own deploy —
   `accessory boot all` and then the same single-accessory reboot — so a deploy is the recovery path
   on both destinations. Nothing else is: neither destination health-checks or alerts on that
   accessory, so recovery happens at deploy time and nowhere else
   ([Limitations](/limitations/#nothing-notices-a-stopped-devdb-until-the-next-deploy)).
   Then the app rolls: kamal-proxy boots the new **app** container
   alongside the old one, health-checks it on `/up`, and only then flips traffic. A container that
   never goes healthy leaves the old one serving.
5. Re-verifies `/up` over the tailnet and asserts the **worker** container is running too — the
   worker is where agent sessions actually execute.
6. Smoke-tests the app it just deployed: `/up/deep`, a real page render, a CSRF round trip, and an
   Action Cable upgrade. See below — this is the step that decides whether the deploy is called
   healthy.

If the rebuild path (`recreate_droplet`) runs without `TS_API_CLIENT_ID` / `TS_API_CLIENT_SECRET`,
`scripts/tailnet-reap-node.sh` still skips the stale-node cleanup — a fork that never configured a
Tailscale OAuth client must not have its rebuild fail over it — but it now says so as a GitHub
Actions **warning** rather than an info line nobody reads. The consequence of a silent skip surfaces
much later and somewhere else: the rebuilt droplet registers as `zimmer-staging-1` and the MagicDNS
name drifts off the box you deployed.

### The droplet size is chosen before the apply

DigitalOcean's stock is per size and per region, and it moves. On 2026-11-23 nyc3 created an
`s-2vcpu-4gb` droplet at 00:50 UTC and refused one at 18:43 with `422 Size is not available in this
region`, while still selling the AMD and Intel variants of the same shape. Staging is
[torn down between uses](#staging-is-torn-down-on-the-days-it-is-not-used), so most deploys create a
droplet and are exposed to that.

`scripts/select-staging-droplet-size.sh` decides what the apply asks for, from the workflow's own
commit rather than the deployed ref:

| The apply is about to… | The size is… |
| --- | --- |
| keep an existing droplet | the size that droplet has right now, read from DigitalOcean. A different value would be an in-place resize, which powers the box off and grows its disk for good. If the size cannot be read, the run fails. |
| create a droplet — first deploy, `recreate_droplet`, a tainted droplet, or one deleted out of band | `droplet_size` from `staging.tfvars.example` if the region sells it, otherwise the first of `SIZE_FALLBACKS` (in `deploy-staging.yml`) that it does. A fallback is announced as a warning and on the run summary. |
| create one, and the region sells none of them | none. The run fails and names every size it tried. This is before the tailnet reap and the apply, so a `recreate_droplet` leaves the live box alone. |

A fallback is never below `MIN_MEMORY_MB` (4096, because the worker's `memory: 2g` cap is tuned to a
4 GB droplet) nor below the preferred size's own memory. The region never changes: the reserved IP is
regional.

If the catalog cannot be read at all, a fresh create asks for the preferred size with a warning, and
a refusal still fails the apply. A replacement does not get that benefit of the doubt: it fails
rather than destroy a droplet it may not be able to recreate.

**Changing `droplet_size` therefore does not resize a live staging droplet.** Dispatch with
`recreate_droplet` to apply it. Only this workflow has this behaviour: the Terraform module is
unchanged, and a `terraform apply` by hand asks for exactly what the tfvars say.

### Staging is torn down on the days it is not used

`Deploy staging` is manual, so between deploys the droplet just sat there. `staging.tfvars.example`
sizes it `s-2vcpu-4gb` — $24/month at DigitalOcean list price, billed hourly — and staging was up for
about thirty continuous days with deploys on a handful of them. A powered-off droplet still bills, so
destroying it is the only way to stop the charge.

`teardown-staging.yml` therefore runs on a nightly cron (06:23 UTC) as well as on demand. **The
nightly run is conditional, and that is the whole design.** The Kamal migration removed the old
destroy-and-recreate-every-day churn for a good reason, and this does not bring it back: the cron
tears staging down only on the nights nobody deployed to it. On a day staging is used, the run skips
and the box stays warm for the next container swap.

`scripts/staging-lifecycle-guard.sh` is the decision, and both scheduled workflows ask it:

| It checks | Because |
| --- | --- |
| Are there Spaces credentials? | A fork that never configured staging must not get a red X every night for a credential its owner never set — the same posture `tailnet-reap-node.sh` takes. |
| Is `digitalocean_droplet.zimmer` in the Terraform state? | State is what `terraform destroy` acts on, so "state manages no droplet" is exactly "destroy would do nothing". |
| Did `Deploy staging` succeed within `RECENT_DEPLOY_HOURS`? | A day's work keeps its box. |

Both knobs live at the top of `teardown-staging.yml`, next to each other, because they are one
decision: the cron says how often the question is asked, and `RECENT_DEPLOY_HOURS` (24) says how long
a deploy protects the droplet for. At 24h against a daily run, staging outlives its last successful
deploy by between one and two days. A deploy on any given day normally keeps the box through the next
day's run as well; the exception is one made in the ~20 minutes before the cron hour, which is already
older than the window by the time that run fires.

**A state with leftovers but no droplet is skipped, and says so.** The guard looks for the droplet
specifically, so a half-finished destroy — or a droplet deleted out of band — leaves resources the
schedule will never clean up, including `digitalocean_reserved_ip.zimmer`, which DigitalOcean bills
while it is *unassigned*. The guard prints them as GitHub Actions warnings rather than skipping
silently; clearing them takes a manual `Teardown staging` dispatch.

**A window shorter than the cron period is the trap.** Set it to 18h and a run falls in the gap: on
this repo's real history that would have destroyed the droplet at 06:23 on 2026-08-16, thirty-four
minutes before that morning's deploy. `test/config/staging_lifecycle_workflows_test.rb` fails if the
window drops below the interval between two runs.

Only the **schedule** is guarded. A `workflow_dispatch` skips the guard job entirely and destroys
unconditionally — dispatching `Teardown staging` means tear staging down, including to clean up state
after a droplet was removed some other way.

:::caution[This is a trade, not a free win]
The first deploy after a teardown is a full `terraform apply` + cloud-init bootstrap + fresh cert,
not a fast Kamal swap onto a warm box — precisely the thing the Kamal migration was optimising away.
Every teardown/deploy cycle also spends one of Let's Encrypt's five certificates per 168 hours for
`staging.zimmer.tadasant.com`
([Limitations](/limitations/#rebuilding-staging-costs-a-lets-encrypt-issuance-and-there-are-only-five-a-week)).
The generous 24h window exists to keep the number of cycles low. If you are about to spend a week
living in staging, either widen the window or dispatch `Deploy staging` each morning and let the
guard hold the box.
:::

#### Why "nothing to do" has to be green

`alert-ci-failure.yml` pages **#alerts** on every main-branch workflow failure. A cron that reddened
on the nights staging is already down would page nightly, forever, which is how an alert channel stops
being read. So the guard exits 0 on every answer it can reach, including "no, skip", and reserves a
non-zero exit for the one case that genuinely needs a human: a Terraform backend it could not read at
all. It never guesses "absent" from a broken backend — that would silently stop the teardown from ever
running again, and look green while doing it.

The same bias runs through the deploy-history check. If the GitHub API will not answer — or answers
`200` with a body that is not run history, which is what a truncated response looks like — the verdict
is **do not destroy**: keeping a droplet nobody wanted costs about $0.80 for the day, and destroying
one somebody is working on costs them a cold rebuild. Unknown is read as "in use".

The one place the guard deliberately does *not* skip quietly is a repository that has staging and has
lost the keys to its own remote state. A fork that never configured staging skips green — the posture
`tailnet-reap-node.sh` already takes — but here that would switch the nightly teardown off for good,
with the run still going green and the droplet billing round the clock again. `STAGING_IS_CONFIGURED`
(set from whether a DigitalOcean token exists at all, a boolean about the secret and never the secret)
is what tells the two apart without naming a repository.

`domain-cert-staging.yml` carries the same guard for the same reason. It upserts the
`staging.zimmer.tadasant.com -> tailnet IP` A record and pushes the cert **onto the box**, so with
staging routinely absent its own weekly cron would fail on a schedule of its own. Nothing is lost by
skipping a week: `deploy-staging` chains that workflow after a fresh droplet comes up, so the cert is
re-issued the moment there is somewhere to put it.

### The `ref` input is resolved before anything is checked out

`Deploy staging` takes a `ref` — a branch, a tag, or a commit SHA — and pinning a deploy to a
known-good commit is how a rollback is driven. `actions/checkout` only special-cases a **full
40-character SHA**, though; anything shorter it treats as a branch or tag name. An abbreviated
SHA (`9e95b4d`) therefore had it fetch `refs/heads/9e95b4d*` and `refs/tags/9e95b4d*`, match
nothing, retry three times, and fail sixty seconds in with

```text
The process '/usr/bin/git' failed with exit code 1
```

which never mentions the ref. An abbreviated SHA is exactly what `git log --oneline` prints and
what gets pasted into a pinned redeploy, and the input's own description said "SHA", so the trap
was baited.

The job now checks itself out once to get `scripts/` on disk, runs
`scripts/resolve-deploy-ref.sh`, and checks out whatever that returns:

- **Empty** — the exact commit the run was dispatched from (`github.sha`), so the two checkouts
  cannot land on different commits if someone pushes to the branch in between. No request made.
- **A full SHA** — passed through untouched. Checkout already handles it, and asking the API
  about it could only *narrow* what the workflow accepts.
- **Anything else** — one `GET /repos/{owner}/{repo}/commits/{ref}`, sent with the `.sha` media
  type so the answer is the forty characters and nothing else. That endpoint resolves branches,
  tags, and abbreviated SHAs alike.

Because the ref is interpolated into a URL path, it is first held to a deliberately narrow shape
— `[A-Za-z0-9._/@+-]`, never containing `..`. That is *narrower* than `git check-ref-format`: a
branch legitimately named `fix#123` is refused, and the message says so in those words rather
than claiming the branch is invalid. Its full SHA is always a way through.

A ref that does not exist now fails in about a second, names itself, and quotes GitHub's own
sentence (`No commit found for SHA: 9e95b4d`). A ref that could not be resolved *because the API
was unreachable* says that instead — with curl's own reason attached — because those send an
operator to two different places. So a 4xx is never retried, while a transport failure gets three
attempts with a backoff between them.

### `/up` is a liveness ping; `/up/deep` is the health check

`/up` is Rails' built-in endpoint, and it answers 200 for any process that finished booting. A
container with a dead database, an unreachable Redis, or a cache store that silently drops every
write answers it 200 all the same. A deploy gate that asks only `/up` therefore declares a fully
broken deploy healthy — which is what happened.

`GET /up/deep` (`app/services/deep_health_check.rb`) answers 200 only when every backing service the
app cannot serve a page without has answered a real round trip, and `503` naming the one that did
not:

| Check | What it does | What only it catches |
| --- | --- | --- |
| `database` | `SELECT 1`, then one indexed row from a real application table | A Postgres that connects but has none of the app's tables — wrong database, unmigrated volume |
| `cache` | Writes a per-request canary and **reads it back** | `:redis_cache_store`'s `error_handler` swallows connection errors, so a dead Redis makes `write` and `read` return `nil` instead of raising. Reading the value back is the only way to tell a working store from one quietly discarding everything |
| `redis` | `PING` on the connection the cache store actually holds | Turns "the cache is not storing anything" into "Redis is unreachable, and here is what it said". Reported as `skipped` where no Redis is configured (development, test), which is not a failure |

```json
{
  "status": "error",
  "failed": ["cache"],
  "checks": {
    "database": { "status": "ok", "adapter": "PostgreSQL" },
    "cache": { "status": "error", "error": "the cache store did not return the value it just wrote (read back nil)" },
    "redis": { "status": "error", "error": "Redis::CannotConnectError: Error connecting to redis://[redacted]@…" }
  },
  "checked_at": "2026-08-01T20:13:38Z"
}
```

Two deliberate properties. It is **unauthenticated**, like `/up`, so a deploy gate and an uptime
monitor can reach it — which is why anything it echoes from a backing service is scrubbed of
`scheme://user:password@` credentials and truncated. And it is **not** behind
`HealthActionCooldown`: that limiter guards the destructive maintenance actions and fails closed, so
it would answer "rate limited" for precisely the broken-cache case this endpoint exists to report,
and a health endpoint that refuses a monitor's second poll in 30 seconds is not a health endpoint.
What makes that safe is that the probe is cheap and fixed-cost — one `SELECT 1`, one single-row
indexed read, one cache round trip, one `PING`, less work than any page the same visitor could
request instead.

The post-deploy smoke step asserts four things, and every one of them fails the run (unlike the
telemetry probe, which warns — broken telemetry is not a reason to withhold a working deploy):

| Assertion | A failure means |
| --- | --- |
| `GET /up/deep` → 200 | A backing service is down; the body names which |
| `GET /` → 200 | The app is serving errors on its own root page |
| `POST` without a CSRF token → 422, then with the page's token → 404 | The session cookie or `secret_key_base` did not survive the deploy: every GET looks perfect while every form in the UI 422s. The target is a session id that cannot exist, so the authorized request 404s having changed nothing |
| …with [web sign-in](/auth/web-sign-in/) on | `GET /` is a 302 to `/login`, so the step renders `/login` instead (→ 200) and takes its CSRF token and cookie from there. The authorized `POST` then meets the login wall and answers 401 rather than 404. A 422 still means the token did not verify |
| `GET /cable` upgrades to a WebSocket | Turbo Streams cannot connect — every live update in the UI (timelines, status badges, notification counts) is dead |

Two things follow from this that did not used to be true:

- **Rollback is one command.** `kamal rollback <version> -d staging` (the host retains the last 5
  images).
- **State survives a deploy.** `web` and `worker` share durable named volumes (`zimmer_data`,
  `claude_home`, `codex_home`, `pi_home`, `gh_config`, `claude_local`), declared once in
  `config/deploy.yml` and re-attached to each new container instead of being destroyed with the
  droplet.

### `CanaryJob` is what the post-deploy drain gate enqueues

`/up/deep` proves the web process can reach its backing services. It says nothing about whether the
`worker` container is claiming jobs — and on 2026-08-13 a deploy passed every automated check while
production processed zero background jobs for ten hours. The post-deploy drain gate closes that hole:
it enqueues a canary onto all six scheduler lanes at negative priority. `default`, `inference`,
`pollers` and `triggers` are gated; `agents` and `auth` are advisory because their threads can
legitimately be held for an entire agent turn or interactive login.

The job it enqueues is `app/jobs/canary_job.rb` — a no-op that logs its token and returns. Everything
about it is a constraint rather than a feature:

- **It touches no database, no network and no shell.** Anything it starts touching is a way for a
  liveness gate to fail for a non-liveness reason, on every production cutover.
- **It declares no concurrency control.** A `total_limit`/`enqueue_limit` rule makes GoodJob
  `throw :abort` at enqueue time, so no row is ever written; a `perform_limit` writes a row that is
  deferred rather than run. The gate cannot tell either from a dead queue — it would fail deploys of
  a healthy fleet.
- **It is not dead code, and its name is load-bearing.** The gate resolves the class by name and
  falls back to a business job if it is absent. That fallback was
  `CleanupExpiredElicitationsJob`, which is a singleton sweep
  (`include SingletonSweep` → `total_limit: 1`) that runs every five minutes — so a canary enqueued
  onto it during a tick it was already running produces no row at all, and the gate reds a healthy
  deploy. Renaming or deleting `CanaryJob` reinstates exactly that.

One thing the gate still cannot see:
[queue recovery mode](/operate/background-jobs/#queue-recovery-mode) pauses `default`, `inference`,
`maintenance`, `pollers` and `triggers` via `GoodJob.pause`, and that pause is persisted in `good_job_settings`, so it
survives a deploy. A cutover that lands while recovery mode is active fails the drain check on all
four gated queues with a perfectly healthy worker. The gate is the piece that has to learn to read
`GoodJob.paused(:queues)` and skip rather than fail; nothing in this repo can do it for it.

`test/jobs/canary_job_test.rb` holds each of those lines, including a round trip through a real
GoodJob row on all seven queues.

### needrestart is told to leave sysbox alone, on every deploy

`Keep needrestart from restarting sysbox (converge)` runs
`scripts/install-needrestart-sysbox-dropin.sh` against the staging droplet, before the sysbox
preflight and before the cutover.

It exists because a host can wedge its own worker without anyone deploying anything.
`apt-daily-upgrade` upgrades a library sysbox links against, `needrestart` restarts the sysbox
units, and the daemons come back with an empty container registry — which orphans every sysbox
container already running, permanently, while leaving their processes alive. Both hosts went
that way on 2026-09-02, twelve minutes apart
([#774](https://github.com/tadasant/zimmer/issues/774)). The step drops one snippet into
`/etc/needrestart/conf.d` that declines the restart. The snippet is validated **before** it is
published, not after: it is staged under a name needrestart's `*.conf` glob cannot pick up,
asserted against there, and only then moved into place — a file needrestart cannot parse
aborts every upgrade run on the box, which is worse than the exposure it was meant to close.
The assertions are that it compiles, that it deselects a real sysbox unit name while leaving a
*seeded* stand-in entry intact (it does not read the host's own `needrestart.conf` to check
that), and that `needrestart.conf` is still somewhere the snippet gets read from. The mechanism and the one line it writes are in
[The host must not restart sysbox on its own](/operate/nested-docker/#the-host-must-not-restart-sysbox-on-its-own).

Ordering is the point of putting it *before* the preflight: a droplet whose sysbox is broken
enough to fail the preflight still gets the drop-in on the way past, and the worker container
this run is about to create is covered from the moment it exists. Like the watchdog it runs
unconditionally rather than gated on `nested_docker`, and it is a converge — the droplet is
persistent, cloud-init runs only at first boot, and `ignore_changes = [user_data]` means a
snippet written there would never reach a box that already exists.

Production is not on this path: its sysbox provisioning lives in the private companion repo
and already converges the same override on every production deploy. Staging had no equivalent,
which is what [#775](https://github.com/tadasant/zimmer/issues/775) was about.

### sysbox itself is converged on every deploy

`Converge sysbox (install or repair)` runs `scripts/converge-sysbox.sh` against the staging
droplet when `nested_docker` is on, right before the sysbox preflight. On a healthy host it is
a no-op. On a host where sysbox is missing it installs the pinned, checksum-verified `.deb` and
restarts Docker, so the preflight that follows checks a repaired box instead of failing on a
fresh droplet whose best-effort cloud-init install broke. That is how staging failed on
2026-12-12. The preflight is unchanged and still refuses the deploy if a sysbox container
cannot start. Details in
[Staging installs or repairs sysbox on every deploy](/operate/nested-docker/#staging-installs-or-repairs-sysbox-on-every-deploy).

### The worker watchdog is converged on every deploy

Everything above proves the deploy is healthy *at the moment it finishes*. `Install the worker
watchdog (converge)` installs the thing that keeps asking: `scripts/install-worker-watchdog.sh`
drops `scripts/worker-watchdog.sh` on the host as `/usr/local/sbin/zimmer-worker-watchdog` and
drives it from a 60-second systemd timer.

It exists because a container can pass every check in this document while running nothing. A
cgroup OOM under `sysbox-runc` can leave the worker reporting `Status=running, Restarts=0` with
`docker exec` permanently broken ([#502](https://github.com/tadasant/zimmer/issues/502)), so the
probe is a real `docker exec` rather than a status read. What it does on a confirmed wedge, and the
manual ladder for the rung it will not take on its own, are in
[When the worker wedges](/operate/nested-docker/#when-the-worker-wedges).

Two properties of the step itself. It runs **unconditionally**, not gated on `nested_docker`: an
unexecable worker is worth catching under plain `runc` too, and a deploy that disarms sysbox should
not silently disarm its watchdog. And it is a **converge**, not a one-off install — the droplet is
persistent and cloud-init only ever runs at first boot, so re-running is how a changed script
reaches a box that already exists. Same shape as `Clear forced root-password expiry (converge)`.

#### Calling it from a deploy that is not this one

Production's deploy lives in the private companion repo, and it does not reach its droplet the way
the step above does: it goes over the tailnet with a generated ssh config, because its runner
hygiene check forbids the key and the `Host *` stanza in the shared runner `$HOME` that a bare `ssh
root@host` depends on. Three environment variables are the whole interface for that, and all are
inert when unset — staging's `bash scripts/install-worker-watchdog.sh "$STAGING_HOST"` above is
unaffected by their existence.

| Variable | What it does |
| --- | --- |
| `ZIMMER_WATCHDOG_SSH_EXTRA` | Extra arguments for every `ssh` the installer runs, split on whitespace. `-F <config>` is the motivating case. They go *first*, ahead of the installer's own options, because ssh takes the first value it obtains for an option — so a caller can override `ConnectTimeout` or the host-key policy and cannot be overridden by them. |
| `ZIMMER_WATCHDOG_RECOVER` | `0` or `1`, rewritten into `/etc/default/zimmer-worker-watchdog` on **every** run. Unset — staging, and any host nobody has declared a value for — keeps the old behaviour: seed the commented template if the file is absent, then never touch it again, so an operator's edit survives a deploy. |
| `ZIMMER_WATCHDOG_FS_RECOVER` | `1` lets the watchdog [recover a hung sysbox-fs](/operate/nested-docker/#letting-the-watchdog-do-it), which ends every live session on the worker. Needs `ZIMMER_WATCHDOG_RECOVER` declared too, and is written as `0` whenever that is declared without it. |

Recovery is the setting production cares about. It restarts the worker container, and on a host
running real agent sessions that kills every one of them, so production runs detect-and-alert only.
A hung `sysbox-fs` is a separate decision with its own switch, because there the worker cannot start
new turns until it is restarted.
A value that merely *starts* right is not enough — it has to be re-asserted, including on a droplet
rebuilt from scratch and on one somebody edited by hand:

```bash
ZIMMER_WATCHDOG_SSH_EXTRA="-F ${SSH_CONFIG}" \
  ZIMMER_WATCHDOG_RECOVER=0 \
  bash scripts/install-worker-watchdog.sh "$PROD_HOST"
```

### The web watchdog travels with it

The same installer puts a second watchdog on the host, for the web container:
`scripts/install-web-watchdog.sh` drops `scripts/web-watchdog.sh` as
`/usr/local/sbin/zimmer-web-watchdog` and runs it from a 30-second systemd timer. A deploy path that
converges the worker watchdog needs no extra step.

It exists because a web process can stay alive and stop answering
([#1818](https://github.com/tadasant/zimmer/issues/1818)). Docker's restart policy acts on a
container that exits, and kamal-proxy does not restart an unhealthy one. After five failed checks of
`/up` in a row, about two to three minutes, the watchdog:

1. **Collects evidence from outside the process.** It records every thread's kernel state from
   `/proc`, then the native stacks with `gdb`, then the Ruby stacks, by having `gdb` call the
   function Ruby prints them with when it crashes. Stack arguments and command lines are left out,
   because they can hold request data or secrets.
2. **Restarts the container** and waits for `/up`.
3. **Pages.** `bin/rails zimmer:web_freeze_report` runs in the worker, or in web if that fails. It
   sends one ERROR record, which pages, and the evidence as WARN records from `zimmer-web-watchdog`
   in the log store. An undelivered report is kept on the host and tried again every five minutes.

When it holds back:

| Situation | What it does |
| --- | --- |
| A container is booting | Not counted until it has answered `/up` once, or has been up for 15 minutes without answering |
| A deploy cutover | Only the newest web container is checked, and a new container starts its own count. If the container is replaced or restarted while evidence is collected, the watchdog does not restart it |
| One slow request | Any answer resets the count, and a 500 from Rails is an answer. A 502, 503 or 504 is not: that is Thruster saying Puma did not answer |
| The process wakes up while it is examined | Paged at most hourly, not restarted |
| Three restarts in six hours on this host | Evidence and a page, repeated hourly, and no restart |

`ZIMMER_WEB_WATCHDOG_RESTART=0`, set where the installer runs, turns restarts off and keeps the
evidence and the page. The installer also installs `gdb` on the host. If that fails the deploy
warns, and a freeze is still recovered, with only the `/proc` evidence.

The `web-watchdog-freeze` CI job runs the script against a real Ruby process frozen while it holds
the interpreter lock.

### What changed, and why

The old flow re-rendered the whole app stack into cloud-init's `user_data` — a **replace-forcing**
attribute on `digitalocean_droplet`. Any change to the image or an env var therefore destroyed and
rebuilt the droplet (and everything on its disk). Combined with ephemeral Terraform state, which
forced the workflow to hand-reap the droplet and firewall through the DigitalOcean API before every
`apply`, staging was torn down and rebuilt constantly.

Now: the app stack lives in Kamal (`config/deploy.*.yml`), `user_data` is only a bootstrap, and the
droplet carries `lifecycle { ignore_changes = [user_data] }` (deliberately *not*
`create_before_destroy` — the tailnet hostname is fixed). A config or app change can no longer replace
the box. The cost of freezing `user_data` is that the deploy key and Caddyfile can't be updated in
place — see [Known limitations](/limitations/#user_data-is-frozen-so-the-deploy-key-and-the-caddyfile-cant-be-updated-in-place).

`monitoring` is in that same `ignore_changes` list, for the same reason from the other direction. The
droplet asks for DigitalOcean's metrics agent (`monitoring = var.monitoring`, defaulting to `true`) so
a newly created box gets host CPU/memory/disk/load history for free, but the attribute is `ForceNew`
in the provider — setting it on
a droplet that already exists is a replace, not an update, and both environments apply with
`-auto-approve`. Ignoring it keeps a routine `apply` from destroying the host over a metrics agent.
The trade is that Terraform never gives the agent to an existing droplet, and DigitalOcean offers no
API action to enable it, so an existing droplet has to get it from a deploy-time converge step. That
step belongs in the production deploy, in the companion repository. Staging needs none, because no
staging droplet in state predates `monitoring` and each new one is created with it set. See
[Known limitations](/limitations/#terraform-cannot-give-the-digitalocean-metrics-agent-to-a-droplet-that-already-exists).

`ignore_changes = [user_data]` now gates a second create-time-only feature the same way.
`var.node_exporter_enabled` puts a tailnet-bound Prometheus `node_exporter` in cloud-init, so setting
it produces no plan diff and installs nothing on a running box — a rebuild is what delivers it. See
[Known limitations](/limitations/#node_exporter-is-opt-in-and-reaches-only-a-rebuilt-droplet).

## Terraform, briefly

```bash
cd infra/terraform
cp staging.tfvars.example staging.tfvars
export TF_VAR_do_token=… TF_VAR_tailscale_auth_key=… TF_VAR_deploy_ssh_pubkey="$(cat ~/.ssh/kamal.pub)"
export AWS_ACCESS_KEY_ID=… AWS_SECRET_ACCESS_KEY=…   # DO Spaces keys, for the state backend
# Operator keys, if you want the publickey door on :2222. In CI this comes from the
# ADMIN_SSH_PUBKEYS Actions variable; it is never committed. Unset means [].
export TF_VAR_admin_ssh_pubkeys='["ssh-ed25519 AAAA… you@laptop"]'
terraform init -input=false -backend-config=backend.staging.hcl
terraform apply -input=false -auto-approve -var-file=staging.tfvars
```

Creates: the droplet, the firewall, and a reserved IP (a stable public address across rebuilds).
`manage_project` stays **`false`** by default — a project name is account-unique and a pre-existing
one 409s, so a DO Project (just a console folder) isn't worth the failure mode; flip it on with a
one-time `terraform import` if you want one.

Terraform no longer knows anything about the app: no image ref, no secrets, no database wiring. Those
are Kamal's. It also does **not** create a DNS record — when `var.domain` is set, the `domain-cert`
workflow owns the A record (pointing at the tailnet IP), which keeps the Cloudflare credential out of
Terraform.

Staging runs a Postgres accessory container on the droplet, wired by Kamal — nothing external to
provision. A self-hosted production deployment would instead point at its own database (Terraform can
reference one as a read-only data source rather than creating it), but that lives in your own private
infrastructure, not here.

→ [Provisioning and secrets](/operate/provisioning/)
