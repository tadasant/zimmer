---
title: MCP server OAuth
description: Discovery, dynamic client registration, PKCE, and the credential-key algorithm Zimmer had to reverse-engineer from Claude Code's internals.
sidebar:
  order: 3
---

When an MCP server needs OAuth, Zimmer runs the whole flow itself (discovery, registration, PKCE,
token exchange, refresh) and then writes the tokens into the agent CLI's own credential file so
the agent's MCP client finds them.

That last step is why this is harder than it sounds: Zimmer has to produce a file in a format that
another vendor's private code will read.

## The gate

Before spawning, `McpOauthCredentialInjector#check_credentials_status` looks at every remote MCP
server on the session (`http` / `streamable-http` / `sse`):

```mermaid
flowchart TD
    S["Remote MCP server on the session"] --> H{"static Authorization<br/>header in mcp.json?"}
    H -->|yes| OK["skip — no OAuth needed"]
    H -->|no| K["compute credential_key"]
    K --> E{"credential exists?"}
    E -->|"yes, valid"| OK
    E -->|"yes, expired + refreshable"| R["refresh! under row lock"]
    R --> OK
    E -->|"no / refresh_failed / requires_reauth"| P["probe the server<br/>(RFC 9728 + RFC 8414 discovery)"]
    P -->|"OAuth required"| GATE["session.fail!<br/>failure_reason = oauth_required<br/>metadata.oauth_required_servers = [...]"]
    P -->|"not required"| OK
    GATE --> UI["UI renders 'Authorize' buttons"]
```

A session that needs OAuth fails fast: it goes to `failed` with
`failure_reason: oauth_required` instead of hanging or prompting, and the UI turns that into Authorize buttons. Completing the flow
resumes it — with the turn it was blocked on, which is not always its first
([which prompt the resume delivers](#which-prompt-the-resume-delivers)).

The **post-spawn** MCP-failure classifier (`AgentSessionJob#check_and_handle_mcp_failure`)
applies the same rule. An auth-shaped error (`401`, `Unauthorized`, `Supported scopes`,
`invalid_token`, …) only becomes `oauth_required` when the server is actually
OAuth-capable — `McpOauthCredentialInjector.oauth_capable_server?`: in the catalog, remote
transport, and **no** static credential header.

A "static credential header" is decided by the header's *name*, matched against a word list
(`CREDENTIAL_HEADER_PATTERN`): `authorization`, `auth`, `api-key`/`apikey`, `token`, `secret`,
`password`, `credential(s)`, as whole `-`/`_`-delimited parts. Vendors spell that header
however they like — `X-API-Key`, `X-Goog-Api-Key`, `X-Figma-Token`, `PRIVATE-TOKEN` — and the
spelling says nothing about whether an OAuth flow exists, so matching words beats matching
names. The list stays narrow on purpose: `key` counts only within `api-key`, so
`Idempotency-Key` is not a credential, and `auth` must be a whole part, so `X-Author` is not
one either. Reading a routine header as a credential would hide the Authorize button on a
server that genuinely needs one, which is the worse failure of the two.

A static-header server (e.g. Zimmer's own
`zimmer*` entries, which send `X-API-Key: ${ZIMMER_PROD_API_KEY}`) returns the same 401 when
its token is invalid or under-scoped, but no OAuth flow can mint a valid API token, so it is
never routed to a dead-end Authorize button. It is **left out and the session keeps running**,
with the raw error and the credential to check written into the session log — see
[When a server cannot connect](/air/mcp-servers/#when-a-server-cannot-connect-the-server-is-left-out-not-the-session).
This is the single predicate shared with the pre-spawn gate above.

That split is the whole fatality policy: `oauth_required` is the one failure class that still
stops a session, because it is the one a human can resolve by clicking Authorize. Every other
class is definitive — no amount of waiting or authorizing changes it — so stopping buys
nothing and costs the transcript.

There is a second dead-end the classifier avoids: a server Zimmer **already holds a valid
credential for** that still returns `401`. That is not a missing authorization — it is the
runtime failing to honor the token Zimmer injected, most often because Claude Code's
negative-auth cache (`mcp-needs-auth-cache.json`, beside the session's credentials file) short-circuited the
connection (`Skipping connection (cached needs-auth)`) before it ever reached the network.
Routing it to `oauth_required` is pointless: `McpOauthController#initiate` short-circuits on
the existing credential, so the Authorize button can only redirect straight back — which reads
to the user as "the button does nothing". So the classifier (and the OAuth banner, and the
initiate controller) all consult `McpOauthServerAuthorization.authorized?`, and a failure for
an already-authorized server instead **clears the runtime needs-auth cache and retries**, so
the next spawn reconnects with the token already on hand. That retry survives a *different*
server in the same handshake failing definitively: the classifier degrades and retries per
server, so a co-failing static-credential rejection no longer writes off the server whose cache
was just cleared before the retry the clear exists to enable ever happens
([#689](https://github.com/tadasant/zimmer/issues/689)). Injecting a credential
(`McpOauthCredentialInjector#inject_credentials!`) always clears that cache entry for the same
reason, and the OAuth banner filters `oauth_required_servers` through the same predicate so a
stale entry (e.g. a recovery job cleared `failure_reason` but left the list behind) never
renders an Authorize button that cannot resolve.

That "we already hold a credential" check asks whether a row exists and is unexpired — which
is not the same question as "the provider still honors it". So one class of failure is carved
out ahead of it: when the error says the **provider rejected Zimmer's refresh grant** — Claude
Code reports `Token refresh failed with invalid_grant: Invalid refresh token` — the stored
credential is permanently dead no matter how unexpired the row looks. Retrying can never revive
it; without the carve-out the server was filed as "already authorized" and rode the retry ladder
into a terminal `mcp_connection_failed`, orphaning the session with no Authorize button
([#222](https://github.com/tadasant/zimmer/issues/222)). Instead the credential is **retired** and
the server is routed to `oauth_required` — which now resolves, because the short-circuit in
`initiate` no longer sees an active credential. Only cache- and transport-shaped auth failures
keep the clear-cache-and-retry path.

Retiring takes two stores, not one. `McpOauthServerAuthorization.invalidate!` drops the revoked
refresh token and force-expires the DB row — force-expiring the access token too, deliberately:
a runtime refreshes ahead of expiry, so the paired access token may have minutes of TTL left, and
those minutes buy nothing once the credential is terminal while leaving the row `active` is
exactly what re-shadows the Authorize button. But the **runtime's** copy still carries its
original future expiry, so [`McpOauthRuntimeReconciler`](#capturing-the-token-the-runtime-rotates-write-back)
would read it as a strictly newer pair and adopt the dead tokens back into the DB on the next
spawn. So the classifier also calls `delete_credentials` on the runtime credential writer, leaving
nothing to adopt.

`REFRESH_TOKEN_REJECTED_PATTERN` keys on the refresh-failure phrasing (`Token refresh failed
with <grant error>`, or `Invalid refresh token`) rather than on a bare `invalid_grant` anywhere in
the text. A server that brokers a downstream OAuth of its own can report *its* provider's
`invalid_grant` while Zimmer's credential for that server is healthy, and retiring it there would
force a re-auth that cannot fix anything. An unrecognized phrasing costs nothing — it falls
through to the retry path.

### Which prompt the resume delivers

`oauth_required` is not exclusively a first-turn failure, so a resume is not exclusively "replay the
stored prompt". Three doors reach `failed` + `oauth_required`, and two of them can do it to a session
that is already owed a message a human sent:

| Door | What it fails | What the session is owed |
| --- | --- | --- |
| `AgentSessionJob`'s pre-spawn gate on a **first turn** | a session whose prompt was never delivered | nothing — the stored prompt is the turn |
| `AgentSessionJob`'s pre-spawn gate on a **follow-up** (*"Follow-up blocked: OAuth authorization required for MCP servers"*) | the turn carrying a human's message | that message |
| **Edit MCP servers** / **Edit plugins** (`Sessions::UpdateCatalogSelection`) | an idle session, never a `running` one | whatever undelivered turn it was already holding |

A follow-up exists only as its `AgentSessionJob`'s argument. The job returns when the gate blocks,
nothing re-queues it, and the resume builds a job of its own — so before failing the session the gate
hands the prompt back as `pending_follow_up_prompt`, the marker every recovery path already reads as
"handed to a job, not yet delivered", and says in the session's timeline that the message has **not**
been delivered yet. A *nudge* is the exception and is deliberately dropped: `AutomatedPrompts.nudge?`
is the class of prompt that says nothing the session does not already know — the heartbeat beat,
*"you may have been interrupted, carry on"* — and `HeartbeatSweepJob` refuses to stamp its own beat
for the same reason, that a beat delivered for a moment which has already passed is worse than one
not delivered. `McpOauthResumeService#resume!` then asks that marker first:

- **owed a turn** → `Session#deliver_follow_up!` — the session resumes to `running` and the job
  carries that prompt;
- **owed nothing** → `AgentSessionJob.enqueue_new_session` — the session goes back to `waiting` and
  the stored prompt is replayed, exactly as it always did.

Before [#887](https://github.com/tadasant/zimmer/issues/887) the resume always took the second
branch, so a human who sent a follow-up, saw the Authorize banner, and authorized got their session
back running its *original* prompt, with the message dropped and nothing in the log saying so — and
on a session with a clone that meant re-running work it had already done.

The one case the resume cannot honour is a session with **no runtime `session_id`**: there is no
conversation for a follow-up to continue, and `AgentSessionJob` would reclassify it as a fresh start
and run the stored prompt anyway. It resumes the first turn and writes a warning into the session's
own timeline quoting the text so it can be re-sent. Saying so is the point — a silent substitution is
the defect this closes. It also gives up custody of the marker in the same breath, moving the text to
`oauth_undelivered_follow_up_prompt`, a key the service owns and nothing consumes: a standing
`pending_follow_up_prompt` promises a delivery, and `CleanupOrphanedSessionsJob` reads that promise as
a delivery in flight and stops reaping the session while it waits for one that is not coming.

## What the server advertised, recorded

Two places actually ask a remote server whether it requires OAuth: the spawn gate above, and
`McpOauthProbe`, which re-checks a session's servers whenever its MCP-server or plugin selection
changes. Both run RFC 9728 / RFC 8414 discovery and an unauthenticated `GET` against the server
URL. The Connectors page cannot afford a network call, and used to fall back to a guess: a remote
server with no static credential header and no stored token *might* need OAuth, so assume it does.

`McpServerOauthRequirement` is where the answer is kept, so the surfaces that cannot ask read a
recorded fact instead. One row per server *config* — keyed on the same `{type, url, headers}`
digest as the credential, so a catalog edit that invalidates the credential key invalidates the
determination with it — carrying one of three values:

| Determination | What it means | Recorded when |
| --- | --- | --- |
| `advertised_required` | The server advertises OAuth | Discovery resolved an authorization server, or the unauthenticated `GET` came back `401` with a `Bearer` challenge |
| `advertised_not_required` | The server served us without a token | The unauthenticated `GET` returned **2xx** *and* answered in `application/json` or `text/event-stream` |
| `undetermined` | We asked and could not tell | A connection error, a timeout, a `401` whose challenge is not `Bearer`, or **any other status** |

`undetermined` still means what the guess used to mean: assume OAuth might be required. That
fallback is deliberate and load-bearing in the other direction. Deciding "this server does not
need OAuth" and being wrong is the worse failure, because it is silent — the server never gets
credentials and fails at the point of use, where an over-eager assumption merely offers an
Authorize button nobody needed. Two rules keep the quiet direction narrow:

- **Only an MCP-shaped 2xx records `advertised_not_required`.** A `400`, `404`, `405` or `5xx` is
  `undetermined` — a streamable-HTTP server that answers a bare `GET` with `400 missing session id`
  before it ever looks at a token has told us nothing about authorization. Neither does a `200` in
  `text/html`: the probe sends a bare `GET` with `Accept: application/json`, which is not a
  well-formed MCP request, so a 2xx is at least as likely to be a CDN interstitial or a landing page
  sharing the origin as it is to be the MCP endpoint. The content type is what makes the 2xx
  evidence rather than coincidence.
- **`advertised_not_required` expires** after seven days and degrades back to `undetermined`, so a
  server that starts requiring OAuth cannot be permanently believed not to. `advertised_required`
  does not expire; the failure it causes is a visible button, not a silent one.

Nothing about *which* servers block a spawn changes: the gate still probes live and acts on its own
answer, and the Connectors page still offers the Authorize button on every OAuth-capable server
with no credential. What the record buys is that the state is inspectable. "The agent says it needs
to authorize this server" has three distinct causes — this guess,
[a credential key that stopped matching](#the-credential-key-is-a-copy-of-claude-codes-private-algorithm),
and [a server that issues no refresh token](#known-problems) — and a **Needs authorization** row now
says which branch it took: silent when the server advertised the requirement, and explicit that
Zimmer is assuming when nothing has come back. The spawn log says the same thing, naming
*"advertised: not required"* apart from *"could not determine whether OAuth is required"* rather
than reporting both as "does not require OAuth".

## The authorization flow

```mermaid
sequenceDiagram
    autonumber
    participant U as You
    participant Z as Zimmer (McpOauthController)
    participant AS as MCP server / its auth server
    participant S as Session

    U->>Z: POST /mcp_oauth/initiate (server_name, session_id?)
    Note over U,Z: session_id is present from a session's OAuth banner and absent<br/>from the Connectors page Authorize button — that is the only difference
    alt a PreregisteredOauthConfig exists
        Note over Z: Rails credentials: mcp_oauth_clients.{name}<br/>client_id, endpoints, scopes — wins outright<br/>client_secret optional (public client), a non-hosted redirect_uri (or manual: true) means paste-back<br/>client_identity: cimd swaps in Zimmer's own CIMD client (where configured)
    else discovery
        Z->>AS: GET /.well-known/oauth-protected-resource (RFC 9728)
        AS-->>Z: { resource, authorization_servers }
        Z->>AS: GET /.well-known/oauth-authorization-server (RFC 8414)
        Note over Z,AS: falls back to /.well-known/openid-configuration,<br/>then to a bare GET looking for<br/>401 + WWW-Authenticate: Bearer resource_metadata=…
        AS-->>Z: { authorization_endpoint, token_endpoint,<br/>registration_endpoint?, scopes_supported }
        alt catalog oauth.clientIdentity "cimd", and the identity is configured
            Note over Z: client_id = Zimmer's own CIMD URL — DCR skipped<br/>no secret, the token exchange signs a private_key_jwt assertion
        else catalog oauth.clientId configured
            Note over Z: use the server's configured client_id<br/>(catalog oauth block) — DCR skipped<br/>oauth.redirectUri, when set, wins over the hosted callback
        else registration_endpoint advertised
            Z->>AS: POST (RFC 7591 Dynamic Client Registration)<br/>client_name: "Claude Code (Zimmer)"
            AS-->>Z: { client_id, client_secret? }
        else neither
            Note over Z: client_id = "zimmer" literal
        end
    end
    Z->>Z: McpOauthPendingFlow.start!<br/>state (32B) + PKCE code_verifier → S256 challenge<br/>expires in 24h<br/>session_id null for a Connectors-page flow
    Z-->>U: 302 to authorization_url<br/>plus resource per RFC 8707<br/>Google additionally gets access_type=offline and prompt=consent
    Note over Z,U: this is the hosted-callback path — a flow whose redirect_uri<br/>is not Zimmer's own callback renders the paste-back page instead (below)
    U->>AS: authorize
    AS-->>Z: GET /mcp_oauth/callback?code=…&state=…
    Z->>Z: look up flow by state (THIS IS THE CSRF CHECK)
    Z->>AS: POST token endpoint (code + code_verifier + redirect_uri,<br/>plus client_secret, or a signed client_assertion for the hosted identity)
    AS-->>Z: { access_token, refresh_token?, expires_in }
    Z->>Z: upsert McpOauthCredential by credential_key
    Z->>S: McpOauthResumeService — all servers satisfied?<br/>(skipped entirely when the flow has no session,<br/>and Zimmer redirects back to /connectors instead)
    alt yes
        S->>S: status = waiting, clear oauth_required_servers
        S->>S: re-enqueue AgentSessionJob (replays the original prompt)
    else partial
        Note over S: trim the list, wait for the rest
    end
```

## Public clients and manual (paste-back) completion

Two capabilities let Zimmer authorize against servers that expose a **public OAuth client**
(no client secret) and only permit a **localhost / out-of-band redirect** — the motivating case
being the official hosted Slack MCP server (`https://mcp.slack.com/mcp`), which is designed to be
used with Slack's own app `client_id` + a localhost redirect + PKCE, and which deliberately does
not support DCR.

### Public clients (no client_secret)

A `mcp_oauth_clients` entry — or a catalog `oauth` block naming only a `clientId` — may omit the
client secret entirely. Such a client is a public client (RFC 6749 §2.1) that proves possession with
PKCE alone (RFC 7636). The token exchange omits the `client_secret` parameter when the flow has no
secret and relies on the persisted `code_verifier`; when a secret *is* configured, the previous
`client_secret_post` behavior is preserved.

Every outbound call `McpOauthService` makes — probe, discovery, DCR, and the token exchange itself —
sets `open_timeout` and `read_timeout` to `REQUEST_TIMEOUT` (30 seconds). `McpOauthCredential#refresh!`
posts its refresh grant through the same helper, so the unattended path carries the same bound as the
interactive one. An auth server that accepts the connection and then never answers fails the exchange
rather than holding a request thread — or, on the cron path, a GoodJob thread.

### The token endpoint must be https

`token_endpoint` decides two things at once: where the grant goes, and whether it is encrypted —
`McpOauthService#post_form` derives `use_ssl` from that same string. Both grants posted through it
carry the `client_secret` as a form parameter, alongside the authorization code (initial exchange)
or the refresh token (renewal). So an `http://` value publishes long-lived credentials in a
cleartext POST body, and the endpoint answers `200`, so the refresh reports success and nothing
surfaces.

Zimmer refuses it, and the rule is exceptionless — **loopback included**. That matters more here
than for the X credential, because this endpoint is *discovered*: it comes out of the MCP server's
own RFC 8414 metadata. An exception would be triggerable by the one party outside Zimmer's control,
and a remote server naming Zimmer's own loopback has no honest meaning — it would aim a POST
carrying an operator-supplied client secret at whatever answers on this host's port. A local MCP
server on `http://localhost` is refused too, with a message saying why, rather than quietly putting
the secret on the wire.

Where it is enforced:

- **`McpOauthController#initiate`** — refuses before the consent redirect, with a flash naming the
  endpoint, so no authorization code is minted for an endpoint Zimmer will not talk to.
- **`McpOauthPendingFlow`** — refuses to store one, so the initial exchange cannot leak it.
- **`McpOauthCredential`** — refuses to save one. Blank stays legal: it means "this credential
  cannot be renewed, re-authorize it", which is what `#can_refresh?` and the Connectors page read.
- **`McpOauthCredential#can_refresh?`** — false for a cleartext endpoint, so `RefreshMcpOauthTokensJob`
  and `McpOauthCredentialInjector` never call `refresh!` on one. This is the anti-brick guarantee:
  `refresh!` POSTs *before* it saves, so a row that reached it would leak the secret, let the provider
  rotate the single-use refresh token, and only then fail validation on the way to persisting it.
- **`McpOauthService#post_form`** — raises `InsecureEndpoint` rather than opening a cleartext
  connection, covering any caller holding a bare URI.
- **`McpOauthService#post_json`** — the same rule on the *registration* endpoint. Dynamic Client
  Registration is the same hole one request earlier: the endpoint comes from the same discovery
  document, and the DCR *response* carries a freshly minted `client_id` and `client_secret`. It runs
  inside `check_oauth_requirement`, i.e. before `initiate`'s check, so the guard has to be in the
  transport. A refusal degrades to the existing "Dynamic Client Registration failed" message.

`ClearNonHttpsMcpOauthTokenEndpoints` clears any row that predates the rule. It clears to `NULL`
rather than to a default, because an MCP token endpoint has no default — re-authorizing the
connector rediscovers it.

Userinfo is deliberately *permitted* (`https://id:secret@host/token`): `post_form` reads it as basic
auth on purpose, because some providers document `client_secret_basic` that way, and over TLS it is
as confidential as any other header. That is where this rule differs from `XOauthCredential`'s,
whose transport overwrites the `Authorization` header and would silently ignore it.

### Manual (paste-back) completion

Some public clients only permit a redirect URI they already whitelisted — for the official Slack
client that is `http://localhost:3118/callback`, the loopback redirect the Claude Code Slack plugin
uses. Zimmer's hosted callback (`https://<host>/mcp_oauth/callback`) cannot be added to someone
else's app, so those flows complete **out-of-band**:

1. `redirect_uri` comes from the statically-configured redirect — the catalog `oauth.redirectUri`
   or a `mcp_oauth_clients` entry, whichever configures the server — rather than the hosted
   callback. Because Zimmer cannot receive that redirect, the flow is marked manual.
2. `initiate` renders a **paste-back page** instead of redirecting: it shows the authorize link and
   an input for the redirect URL.
3. You open the authorize link, consent in your own browser, and land on the localhost redirect
   with nothing listening — that failed page load is expected; the value you need is in the address
   bar (`?code=…&state=…`).
4. You paste that full URL (or the bare `code`) back. `complete` extracts the `code`, validates
   `state` against the persisted flow (the same CSRF check the hosted callback does), and finishes
   the exchange using the persisted PKCE `code_verifier` and `redirect_uri`.

```mermaid
sequenceDiagram
    autonumber
    participant U as You
    participant Z as Zimmer
    participant B as Your browser
    participant AS as Slack (auth + token)

    U->>Z: POST /mcp_oauth/initiate (manual-mode server)
    Z->>Z: create pending flow (localhost redirect_uri, manual=true)
    Z-->>U: render paste-back page (authorize link + input)
    U->>B: open authorize link
    B->>AS: authorize (PKCE, public client_id)
    AS-->>B: 302 http://localhost:3118/callback?code=…&state=…
    Note over B: nothing is listening — page fails to load (expected)
    U->>Z: POST /mcp_oauth/complete (paste full URL / bare code)
    Z->>Z: extract code, validate state
    Z->>AS: POST oauth.v2.user.access (code + code_verifier, no secret)
    AS-->>Z: { authed_user: { access_token, scope } }
    Z->>Z: unwrap authed_user.access_token, store credential, resume
```

### Configuring the official Slack MCP

The official Slack app is a public client. Wire it up entirely through credentials — no code change
per server:

```yaml
mcp_oauth_clients:
  slack:
    client_id: "1601185624273.8899143856786"        # official Slack app (public; not a secret)
    authorization_endpoint: "https://slack.com/oauth/v2_user/authorize"
    token_endpoint: "https://slack.com/api/oauth.v2.user.access"
    scopes: "channels:history,groups:history,search:read.public,users:read"
    redirect_uri: "http://localhost:3118/callback"    # the loopback redirect the Slack app permits
    manual: true
    resource: ""                                      # Slack OAuth is not RFC 8707 — suppress the indicator
```

The key (`slack`) must match the MCP server name in the catalog, whose URL is `https://mcp.slack.com/mcp`.
Slack returns the *user* token nested under `authed_user.access_token` (a top-level `access_token`, when
present, is the bot token); Zimmer unwraps it on both the initial exchange and the cron token refresh, so
a rotation-enabled credential survives past its first expiry. `resource: ""` is set because Slack's OAuth endpoints are
not the RFC 8707 audience-binding kind — for a genuine MCP auth server, omit the key instead and the
pre-registered path derives the resource indicator from the server URL automatically.

:::note[The Slack `client_id` is public; wiring it into prod is a human step]
`1601185624273.8899143856786` and the `3118` loopback redirect are taken from the distributed Claude
Code Slack plugin — they are public identifiers, not secrets. Writing the entry into
`config/credentials/production.yml.enc` still requires the prod master key, so it is a one-time human
step. The code path and its tests do not depend on live Slack.
:::

## Zimmer's own client identity (CIMD and `private_key_jwt`)

By default Zimmer identifies itself to an MCP server's authorization server with whatever the
server gives it: a client id from the catalog or from Rails credentials, a registration made on the
spot (DCR), or the literal `zimmer`. With the **hosted client identity** it can also present an
identity of its own, one that every authorization server can check without a registration step:

- a **Client ID Metadata Document** (CIMD) at a fixed public URL. That URL *is* the `client_id`, as
  the MCP authorization spec's client-registration rules (revision 2026-07-28) and
  draft-ietf-oauth-client-id-metadata-document describe;
- a **JWK Set** with the public keys;
- **`private_key_jwt`** at the token endpoint (RFC 7523): no client secret, but a signed assertion,
  fresh for every request. In production the signing key is a GCP KMS key, which cannot be exported.
  Zimmer's backend can ask KMS for a signature, and nothing in Zimmer holds the key itself.

It is **off unless configured, and opt-in per server**. With nothing configured, or for any server
that does not opt in, the flow is exactly the one above.

| Path (no auth) | Serves |
| --- | --- |
| `GET /oauth-client/metadata.json` | the CIMD: `client_id` (its own URL), `client_name`, `client_uri`, `redirect_uris`, `grant_types`, `response_types`, `token_endpoint_auth_method: "private_key_jwt"`, `jwks_uri` |
| `GET /oauth-client/jwks.json` | `{keys: [JWK]}`, the active key first. Each key has `kid` (its RFC 7638 thumbprint), `alg` and `use: "sig"`. Public parameters only |

Both answer `404` until the identity is configured. They sit outside `/oauth/*` on purpose: that
prefix is Zimmer's own [authorization server](/auth/mcp-authorization-server/), consent page
included, so an edge rule that opens these two paths cannot open anything else by accident. Behind
Cloudflare Access they are blocked like any other path, so an authorization server cannot fetch them
until the edge opens both. That is a Terraform change in the edge configuration, not in this repo.

### Turning it on

| Variable | Value |
| --- | --- |
| `ZIMMER_OAUTH_CLIENT_BASE_URL` | The public origin, e.g. `https://zimmer.tadasant.com`. The `client_id`, `jwks_uri` and the redirect URI are built from it, **never from the request's `Host`**. It must be `https` (`http` only for `localhost`) and must not have a path. Set it to the origin `APP_HOST` names: the document lists `<base>/mcp_oauth/callback` as its only redirect, and if that is not the callback `APP_HOST` produces, the flow falls back to paste-back. |
| `ZIMMER_OAUTH_CLIENT_KMS_KEY_VERSIONS` | Production. Comma-separated KMS `cryptoKeyVersion` resource names (`projects/P/locations/L/keyRings/R/cryptoKeys/K/cryptoKeyVersions/N`). The first one signs; all of them are published. Zimmer calls KMS as the [Parameter Store resolver's service account](/operate/secrets-parameter-store/) (`ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON`), which therefore needs `roles/cloudkms.signer` and `roles/cloudkms.publicKeyViewer` on that one key. Agent sessions never inherit this variable (`CliSpawnEnv`). |
| `ZIMMER_OAUTH_CLIENT_SIGNING_KEYS` | Development, tests and the open-source build. Comma-separated private keys, each a PEM or base64 of a PEM: RSA of 2048 bits or more, or EC P-256. `openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 \| base64 -w0`. If both are set, KMS wins. Agent sessions never inherit this variable (`CliSpawnEnv`). |
| `ZIMMER_OAUTH_CLIENT_NAME` | Optional `client_name`; defaults to `Zimmer`. |

The Tadasant production deployment sets both in `config/deploy.production.yml`, with an ES256 key
in project `zimmer-secrets-prod` (key ring `zimmer-oauth-client`, key `client-assertion`).

Supported KMS algorithms are `RSA_SIGN_PKCS1_{2048,3072,4096}_SHA256` (RS256) and
`EC_SIGN_P256_SHA256` (ES256). Zimmer reads the public key once per process and asks KMS for one
`asymmetricSign` per token request. A failed read is remembered for 30 seconds, so while the key or
the service account is wrong, the public JWKS answers `503` without calling KMS on every request.

Then opt a server in. In its catalog `oauth` block:

```json
"oauth": { "clientIdentity": "cimd" }
```

or in its Rails-credentials entry, where `client_id` may then be left out:

```yaml
mcp_oauth_clients:
  strad:
    client_identity: cimd
    authorization_endpoint: "https://strad.example.com/oauth/authorize"
    token_endpoint: "https://strad.example.com/oauth/token"
```

A server that opts in on a deployment where the identity is not configured gets the ordinary flow and
a warning in the log, because the catalog is shared between deployments and an open-source build has
no key. A Rails-credentials entry without a `client_id` is skipped there.

### What changes for a server that opts in

- **The client is the document's URL.** It replaces any `clientId`/`clientSecret` in the same block,
  DCR is never attempted, and the redirect is the one the document lists.
- **The code exchange** sends `client_id`, `client_assertion_type` =
  `urn:ietf:params:oauth:client-assertion-type:jwt-bearer` and `client_assertion`, and never a
  `client_secret`. The assertion is a JWT with `iss` = `sub` = the client id, `aud` = the token
  endpoint (with any userinfo removed), `iat`, `exp` 60 seconds later, a random `jti`, and a `kid`
  header naming the key that signed it.
- **Every refresh** does the same, with a new assertion. The signature is made before anything goes
  out, so a signer that fails never spends the code or the refresh token.
- **The refresh token stays in Zimmer.** The runtime gets the access token only, because the agent
  CLI cannot sign an assertion. If it tried to refresh on its own, the authorization server would
  turn it away. Zimmer refreshes the credential itself at spawn and from `RefreshMcpOauthTokensJob`.
- **Switching the identity off does not destroy anything.** A credential issued to a hosted identity
  this deployment no longer presents (the variables are gone, or the base URL changed) is not
  refreshed at all. Sending the refresh without an assertion would get `invalid_client` back, and
  that answer discards the refresh token. So the credential lapses into "needs authorizing" when its
  access token runs out, and turning the identity back on makes it refreshable again.

### Rotating the key

1. Create the new key version and add it **after** the current one in
   `ZIMMER_OAUTH_CLIENT_KMS_KEY_VERSIONS`. Both are published, and the old one still signs.
2. Once the authorization servers have re-read the JWKS (it is served with `max-age=300`), move the
   new one first. It signs from then on.
3. Remove the old one. An assertion is valid for a minute, so nothing signed by the old key is still
   in flight a few minutes later.

### For whatever builds on it

`OauthClientIdentity` is the interface: `enabled?`, `client_id`, `client_assertion(audience:)` (a
fresh signed JWT), `assertion_params(audience:)` (the two form fields), `owns_client_id?(id)`, and
`hosted_client_id?(id)`. A signer is any `OauthClientIdentity::Signer` with `alg`, `public_key` and
`sign(signing_input)`. `LocalKeySigner` and `GcpKmsSigner` are the two there are.

The [session token broker](/auth/token-broker/) is built on it. It holds one parent grant per
authorization server as this identity, and exchanges it for a short-lived child token per session
turn.

## The credential key is a copy of Claude Code's private algorithm

To make the agent's MCP client find the token, Zimmer must key it exactly the way Claude Code keys
it. `McpOauthCredential.compute_credential_key`:

```
"#{server_name}|#{SHA256(compact_json({type, url, headers}))[0,16]}"
```

...where "compact JSON" is faked by string-munging `": "` → `":"` and `", "` → `","`, and
`streamable-http` is normalized to `http`. A canary test pins the literal key for two fixed configs —
`notion|3fad03f7abd02b9c` for `{"type":"http","url":"https://mcp.notion.com/v1/mcp","headers":{}}` —
so that a change on Zimmer's side of the algorithm fails a test instead of silently missing every
credential lookup.

:::danger[This is a reimplementation of another project's internals]
It is a hash algorithm reverse-engineered from Claude Code so the two agree on a dictionary key, with
no documented format and no API behind it. If Claude Code changes how it computes that key,
every MCP OAuth credential Zimmer holds becomes unfindable — and the failure mode is silent: the agent
just says it needs authorization.

Codex is worse. `CodexMcpCredentialWriter`'s format was read out of
`codex-rs/rmcp-client/src/oauth.rs @ rust-v0.133.0`, and it writes two different, mutually
incompatible schemas — the file uses `server_url` + a `scopes` array + millisecond epochs, while
the macOS Keychain path uses `url` + a nested `token_response` + a space-delimited `scope`. The
Keychain path has never been runtime-verified ("Zimmer's CI/staging/production workers are all
Linux").
:::

### And it only exists because of two open Codex bugs

`CodexMcpCredentialWriter`'s header explains why Zimmer rewrites Codex's entire MCP credential store
on every session spawn:

- [`openai/codex#15122`](https://github.com/openai/codex/issues/15122) — credentials from `codex mcp
  login` don't persist across restarts.
- [`openai/codex#17265`](https://github.com/openai/codex/issues/17265) — older Codex releases won't use the stored
  refresh token, so MCP calls fail with "Authorization required."

So Zimmer refreshes the tokens itself every 30 minutes and re-writes them at spawn, so a session starts
with a current one. It's a workaround for someone else's bugs, and it will need to be removed when they're fixed.

### Pi is handed an access token, and Zimmer keeps the refresh token

`PiMcpCredentialWriter` is the third writer, and it exists because an OAuth-credentialed MCP server
was otherwise unusable on Pi. `pi-mcp-adapter` answers a connect to one with an instruction to run
`mcp({ action: "auth-start" })` or `/mcp-auth <server>` — and neither route exists in an unattended
session, where there is no browser and nobody to click.

The adapter has a documented ingest path, so Zimmer writes into it: a plaintext entry at
`$MCP_OAUTH_DIR/sha256-<server-hash>/tokens.json`, or under `<Pi agent dir>/mcp-oauth/` when that
variable is unset, where `<server-hash>` is SHA-256 of the `.mcp.json` server key. On the next read
the adapter imports it into the OS credential store and deletes the file, which is the intended
lifecycle rather than a leftover. Every field comes from `ResolvedMcpCredential`; nothing is
synthesized.

The handoff goes one way, and it carries the **access token only**. The refresh token stays in
Zimmer, which is the only party that refreshes a Pi session's credential: at every spawn and
follow-up for a token within fifteen minutes of expiry, and from the job below. Pi could not
use one dependably anyway: `pi-mcp-adapter` cannot refresh as the client Zimmer registered, and a
provider that binds a refresh token to the client it was issued to refuses any other. It also means Pi cannot rotate the credential, so
`PiMcpCredentialWriter#read_runtime_credentials` reads nothing back.

The cost is that a token which expires **in the middle of a turn** is not replaced until the next
one. The server answers `Re-authentication required` for the rest of that turn, and works again from
the next prompt. See
[limitations](/limitations/#a-refreshed-mcp-oauth-token-does-not-reach-a-session-that-is-already-running).

## Refresh

`RefreshMcpOauthTokensJob`, every 30 minutes. It refreshes credentials expiring within an hour — but
throttled by `PROACTIVE_REFRESH_MIN_INTERVAL` (won't touch anything updated in the last 4 hours),
deliberately, to reduce exposure to rotating-refresh-token reuse detection.

It splits network errors carefully:

- **Retryable** — the connection was never established, so the server never saw the request. Safe to
  retry in-band.
- **Ambiguous** — the request went out and the response was lost. Never retried in-band; deferred
  to the next cron run. Retrying could burn a single-use refresh token. The first such failure logs
  at `INFO`; a second on the next run, and every run after it, logs at `ERROR`. Consecutive failures
  are counted per credential in the Rails cache, a success resets the count, and if the cache can't
  be read the failure logs at `ERROR`.

That distinction is the kind of care that's easy to skip and expensive to skip.

A refresh is treated as **permanent** when the token endpoint rejects the `refresh_token` grant with
any `4xx` — the refresh token is dead and re-auth is required. Most servers signal this with a
spec-compliant JSON body (`{"error": "invalid_grant" | "invalid_client" | "unauthorized_client"}`),
but some return a bare HTML `400 Bad Request`, so the `4xx` status code — not the body — is what
classifies it. On a permanent failure it nulls the refresh token but keeps a still-valid access token
instead of force-expiring it. **Transient** failures — `429` rate-limits and `5xx` outages — are
excluded first: the refresh token itself is not implicated, so it is left intact. This transient /
permanent split matches `XOauthCredential`.

The cron gives a transient answer the same two treatments it gives network errors, so a one-off
upstream blip does not page `#alerts` (zimmer#1427):

- **`429` and `503`** — normally the provider declining the work, so the refresh token was not
  consumed. Retried in-band on the same ladder as a connection that never opened (2, 4, 8 minutes),
  logged at `INFO` until the last retry fails, then at `ERROR`.
- **Any other `5xx`** (`500`, `502`, `504`) — the provider may have minted a new token and revoked
  ours before the error came back, so it is ambiguous, like a lost response: never re-sent in-band,
  `INFO` the first time, `ERROR` from the second consecutive run on. A provider that stays down still
  pages, about 30 minutes in.

A refresh from anywhere else — the injector at spawn, the MCP endpoint proxy — has no retry ladder,
so a `429` or `5xx` there still logs at `ERROR` on the first attempt.

## Which runtime is handed a refresh token

Zimmer refreshes every credential at spawn when it is within fifteen minutes of expiry, whatever the
runtime. What differs is whether the session also gets the refresh token, so that it can renew a token
that expires in the middle of a turn.

| Runtime | Refresh token | A token that expires mid-turn |
| --- | --- | --- |
| Claude Code | Yes, when Zimmer has pinned the authorization server | Claude Code renews it |
| Claude Code, no pin | No | The server is lost until the next prompt |
| Codex | No ([why](#why-codex-is-not-handed-one)) | The server is lost until the next prompt |
| Any, on [Zimmer's hosted client identity](#zimmers-own-client-identity-cimd-and-private_key_jwt) | No | The server is lost until the next prompt |
| Pi | No ([why](#pi-is-handed-an-access-token-and-zimmer-keeps-the-refresh-token)) | The server is lost until the next prompt |

**The pin** is `oauth.authServerMetadataUrl` in the session's `.mcp.json`, [Claude Code's
setting](https://code.claude.com/docs/en/mcp#override-oauth-metadata-discovery) for which
authorization server metadata to use. `ClaudeMcpCredentialWriter` writes it whenever the config has been
prepared for a spawn, in the same step that stages the credential, and stages the refresh token only if
the pin is in the file. That step also drops a refresh token the session holds for any other server. A
credential re-staged into a session that may be running (after **Authorize**) adds no pin, because that
process has already read its config.

`OauthMetadataPin` finds the URL from the credential's own `token_endpoint`: it reads the two
well-known documents on that endpoint's origin and accepts one only if it names exactly that endpoint.
Each request gets three seconds. A hit is cached for 30 days and a miss for ten minutes. An authorization server that publishes its
metadata under a path, or on another origin than its token endpoint, cannot be pinned this way. When a
server goes without, the log says which one: `No authorization server pin for: <server>`.

### Why Codex is not handed one

Every Codex session on a deployment shares one credential file, `~/.codex/.credentials.json`. With a
refresh token in it, Zimmer and Codex would both renew it and both write it. With a provider that
rotates refresh tokens, two writers that miss each other leave one of them presenting a spent token, and
a provider that treats that as reuse signs the server out for every runtime until somebody authorizes it
again. An access token alone cannot cause that. The cost is small: a Codex turn that outlasts its access
token loses the server until the next prompt.

Staging the refresh token for Codex needs all of these first. How Codex behaves here was read from the
0.178.0 source.

- **The issuer beside it.** Codex renews a token only when the stored `issuer` is exactly the one the
  server's metadata names. Stage both or neither.
- **A Codex release shown to renew with the right authorization server and refuse any other.**
  `mcp_oauth_refresh_live_test.rb` asserts that Codex sends no refresh request at all, so its Codex cases
  have to be rewritten first.
- **That release already deployed.** The file is on a volume, so during a deploy the outgoing container
  reads what the incoming one writes. The release ships first and the staging in a later deploy.
- **Both of Codex's locks**, under `mcp-oauth-locks/` in `CODEX_HOME`. `file-store.lock` goes around
  every read, merge, and write Zimmer makes, deletes included. The per-credential lock is held from
  before Zimmer reads the entry until the pair it renewed is written back.
- **No write when the file does not parse.** Codex rewrites it in place, so a read can catch it half
  written.
- **A keep-the-newer rule that holds after the access token has lapsed**, as
  `McpOauthRuntimeReconciler`'s does. `ClaudeMcpCredentialWriter#merge_preserving_fresher!` is not
  enough on its own.
- **Zimmer's own renewals written back to the file.** Codex re-reads it before it renews, so a running
  session picks the new pair up.
- **The stored issuer kept when Zimmer cannot look it up again.** Rewriting a running session's entry
  without it makes Codex ask for authorization.

## Capturing the token the runtime rotates (write-back)

Zimmer is not the only party that refreshes these tokens, and it cannot become the only one.
**Claude Code ships its own MCP OAuth client**: when an access token lapses mid-session it refreshes
it and writes the new pair back to the `.credentials.json` inside its session's `CLAUDE_CONFIG_DIR`.
Notion (and other OAuth 2.1 servers) **rotate**
refresh tokens — every refresh mints a new refresh token and revokes the prior one — so once
Claude Code refreshes, the refresh token in Zimmer's DB is already dead.

Zimmer has no switch that tells it to *stop*, so while a session holds a refresh token, "Zimmer is the
sole authority" is not a configuration that exists — **adopt-back is the design, not a
workaround for one.** The ordering it needs is supplied by the adoption rule below rather than by a
lock: only a strictly later access-token expiry is adopted, so the chain advances in one direction and
a re-stamp of an older pair can never win. Codex and Pi are outside all of this, because they are
[handed no refresh token](#which-runtime-is-handed-a-refresh-token).

`ClaudeMcpCredentialWriter#merge_preserving_fresher!` protects that fresher on-disk entry only while
its paired access token is still valid. Across an idle gap longer than the access token's TTL (~1h
for Notion) the on-disk access token lapses, so on the next spawn Zimmer's stale DB entry wins and
clobbers the good on-disk refresh token. The next refresh — Claude Code's at connect time, or
`RefreshMcpOauthTokensJob`'s from cron — then presents the revoked token and gets
`invalid_grant: Invalid refresh token`, and the server drops offline until a human re-authorizes.

`McpOauthRuntimeReconciler` closes that loop. Before Zimmer refreshes or injects a credential it reads
the runtime's on-disk store (`RuntimeMcpCredentialWriter#read_runtime_credentials`) and, if the
runtime holds a strictly newer token pair — a later access-token expiry means the runtime refreshed
after Zimmer last wrote the row — adopts that pair into the DB. Crucially it adopts even when the
on-disk access token has already expired: a rotated refresh token is the live head of the chain
regardless of its paired access token's TTL, which is the exact case `merge_preserving_fresher!`
drops. The runtime's own subscription tokens need no equivalent: a Claude session is handed an access
token and no refresh token, so it cannot rotate that chain at all
([the DB owns the chain](/auth/harness/#session-scoped-credentials-the-db-owns-the-chain)).

The reconciler runs in two places:

- **`McpOauthCredentialInjector`**, on every spawn, before it decides whether to refresh or gate the
  session — so a session never injects (or re-auth-prompts against) a rotated-away token. It reads
  the store of *that session's* runtime.
- **`RefreshMcpOauthTokensJob`**, before the cron refreshes each credential — so the cron adopts a
  rotation instead of burning the stale DB token against the provider's reuse detection. Host-global
  stores only, which in practice means Codex's. Claude Code's is per session, and a session-less sweep
  has no single file to read (`ClaudeMcpCredentialWriter.session_scoped_store?` is how it knows), so
  the injector's per-spawn pass is what captures a Claude session's rotation.
  The cron has no session and therefore no runtime, so it reads every registered runtime's
  host-global store (`RuntimeRegistry.mcp_credential_writer_classes`, minus the session-scoped
  ones). Reading only one is how a rotation performed on another runtime got burned. Order does not
  matter: each store is compared against the row as it stands after the previous one, so the newest
  pair wins whichever order they are read in.

**Which key each store uses is the runtime's own**, and all three differ. Claude Code keys by the
protocol-level `credential_key` (`server_name|hash`), because its `#credential_key_for` *is*
`McpOauthCredential.compute_credential_key`. Codex uses the same shape over a different hash — it
forces `type: "http"` and empty headers where the protocol key hashes the server's real type and
headers, so the two coincide only for a headerless `streamable-http` server and diverge for an `sse`
one or one carrying a header. Pi keys by the bare server name in its config. A caller holding a server
config asks `#credential_key_for`; the cron, which holds only a DB row, asks `#runtime_key_for`, and
each writer answers in its own shape. The shared contract test asserts the two agree per writer,
because a writer whose key shapes disagree probes its store for something it never wrote and misses
in silence.

**How the store gets read** is part of the contract too. `#enumerable_store?` is true for a runtime
that keeps one readable file (Claude Code, Codex): the reconciler reads it once and serves every
credential from that snapshot. A store that could only be addressed by key would answer false and be
probed one key at a time; no registered runtime does. A store that cannot be reached is "nothing to
adopt", never an error.

**Two things are refused rather than adopted**, both of which would otherwise overwrite a live token
with a dead one. A DB row with **no expiry** is not adopted over: a nil `expires_at` means the
provider issued no `expires_in`, the access token does not expire, and a non-expiring token is one no
runtime ever refreshes — so reading "the runtime recorded an expiry and we did not" as newer would
let a stale on-disk pair land on top of a freshly authorized one. And an entry recorded against a
**different server URL** is not this credential's, however its key matched: `server_name` is not
unique across `McpOauthCredential` rows, so in a name-keyed store a server whose URL changed
leaves an old row probing the same entry.

**Which store it reads**, for Claude Code, is the session's own. `ClaudeMcpCredentialWriter.for_session`
points the writer at that session's `CLAUDE_CONFIG_DIR` — same keys, same adoption rule, one writer
per file — and there is no host-global mode to fall back to: `~/.claude/.credentials.json` was the
store while every session on the worker shared one, and nothing reads or writes it now
([the DB owns the chain](/auth/harness/#session-scoped-credentials-the-db-owns-the-chain)). The
revocation path reaches the revoking session's own store; a *different* session already running
keeps its copy until it ends, and gets a fresh directory next time. One gap remains and is named
under [Limitations](/limitations/#an-mcp-token-rotated-on-a-claude-sessions-last-turn-is-not-captured).

Codex and Pi are given nothing to rotate. Pi's writer answers an empty hash. A Codex entry carries no
refresh token and is not adopted, unless it is one staged before Zimmer withheld it, which still is.

**What adoption is not is a push.** Credentials are injected at spawn, and nothing writes a
refreshed token into a session that is already running — and Pi would not
see one if it did.
`pi-mcp-adapter`, for one, memoizes each server's auth entry in a process-local cache. Adoption
is therefore periodic: every spawn, and every 30 minutes from cron. That is early enough that
nothing goes stale, because the cron never presents a rotated-away token; it is not a push. See
[limitations](/limitations/#a-refreshed-mcp-oauth-token-does-not-reach-a-session-that-is-already-running).

This is also what makes an OAuth MCP connection **survive a worker/clone recreation**. When a session
is recovered after a deploy or restart, the relaunch goes through the follow-up spawn path, which
re-injects credentials and re-writes `.mcp.json` before spawning `claude --resume`. Before the
write-back existed, that relaunch re-injected the *stale* DB refresh token, so Claude Code's reconnect
refreshed against a rotated-away token, got `invalid_grant`, and the server came back with all its
tools reporting `No such tool available`. The restart didn't break the token — it forced the
reconnect that exposed an already-stale one. With the reconciler, the relaunch injects the token the
previous run rotated to, and the server reconnects.

## Seeing where every connector stands

`/connectors` — **Connectors** in the left-hand nav — lists every MCP server in the
catalog with its current auth status, one lazily-loaded Turbo Frame per server so
the list renders before any status resolves. It replaced the older "OAuth Status"
page, which could only show servers that already had a credential row and so was
silent about precisely the servers that needed attention.

`ConnectorStatusProbe` reads the same three inputs a spawn reads, in the same
order, so a connector reported **Ready** is one that will actually connect:

| State | Meaning |
| --- | --- |
| **Ready** | OAuth is complete and the credential saved, or every required `${VAR}` resolves |
| **Needs authorization** | An OAuth-capable server with no stored credential. The row carries an **Authorize** button, and says whether the requirement was [advertised or assumed](#what-the-server-advertised-recorded) |
| **Token expired** | Expired, but has a refresh token — `RefreshMcpOauthTokensJob` will renew it |
| **Needs re-auth** | Expired with no refresh token; the row carries a **Re-authorize** button that replaces the credential in place |
| **Missing configuration** | A required `${VAR}` has no value. The row says where it goes — see [The Secrets Console](/operate/secrets-parameter-store/#the-secrets-console-and-which-project-it-administers) |
| **Unavailable** | The catalog entry carries an [`unavailable` declaration](/air/mcp-servers/#unavailable-the-breakage-zimmer-cannot-detect) — breakage no local check can infer. Nothing on the page fixes it; the entry has to change |
| **Secret store unreachable** | The store did not answer. Deliberately *not* "missing" — see [Secrets in the Parameter Store](/operate/secrets-parameter-store/) |
| **No credential required** | The catalog entry configures no credential at all |
| **Probe failed** | Anything unexpected, isolated to that one row |

One line cuts across the states rather than being one of them: a credential whose
server issued **no refresh token** carries an amber note on its row saying so, in
every state including **Ready**. Nothing can renew that credential, so the
re-authorization is permanent and periodic — see
[Servers without `offline_access`](#known-problems) below.

A credential filed under a *different* credential key than the catalog currently
computes is deliberately not matched — the injector would not find it either, so
counting it would report Ready for a server that cannot connect. Those show up
instead under "Unclaimed credentials" at the bottom of the page, where they can
be deleted.

The page never contacts the MCP server itself and never displays a secret value;
it reports presence and where to set what is absent.

The same probe decides what anyone is offered. **Missing configuration**, **Needs
authorization**, **Needs re-auth** and **Unavailable** block a spawn, so `get_configs` leaves those
servers out of its MCP-server list and names them in a trailing **Unavailable** roster instead —
one line and a compact reason each. **Token expired** does not block, because the refresh job
resolves it.

The human surfaces read the same four states through `McpServerOptions`: the MCP-server pickers on
the new-session form, the trigger form and the session detail page show such a server with an
**Unavailable** badge and its reason, sorted below the ones that work, and `GET /api/v1/configs` and
`GET /api/v1/mcp_servers` carry `unavailable` and `unavailable_reason` per server. They flag rather
than omit because a human, unlike an agent, is usually one click on this page away from fixing the
reason. → [Availability, and what an agent is offered](/air/mcp-servers/#availability-and-what-an-agent-is-offered)

A page load builds that list fresh. A session page that is already open is redrawn whenever the session
changes, and those redraws reuse the last list built, refreshing one older than a minute in the background.
So a badge on a page left open can be out of date until a later redraw. Reloading the page corrects it.

### How the list fills in, and why it re-orders itself

The rows ship as `loading="lazy"` frames and `connector_list_controller` then
promotes them to `eager` — six at a time, releasing a slot as each frame loads
(`turbo:frame-load`), comes back without a matching frame (`turbo:frame-missing`,
which is what a 404 or an error page produces), fails at the network level, or
hits a 15-second watchdog. All four matter: a row whose probe 404s never fires
`turbo:frame-load`, so without the second listener it would hold its slot for the
full watchdog and the sort would wait on it.

Each half of that is load-bearing:

- **Lazy in the markup** is the floor. Before the controller connects — and if it
  throws, or its bundle fails to load — the frames still resolve on appearance,
  which is what they did before. It is a floor, not a no-JavaScript fallback:
  Turbo's lazy loading is itself JavaScript, so with none the rows never resolve
  either way.
- **Promoting them** is the fix. Turbo's `lazy` defers a frame until it scrolls
  into view, so on a ~100-server catalog every badge below the fold stayed blank
  until you went looking for it.
- **Six at a time** is what keeps the fix from being a regression. Un-gating all
  ~100 frames at once fires ~100 requests at a Puma pool of a handful of threads,
  and the queueing makes the *first* badge slower than it was before.

Ordering follows from the same design. A server's state is computed **inside its
own frame**, so `ConnectorsController` does not know at index-render time which
servers have problems; sorting server-side would mean probing all ~100 up front
and holding the whole page on the slowest one — exactly what the frames exist to
avoid. So the sort happens in the browser, once, after the frames settle: rows
are alphabetical while they load, then re-order by severity with the problems
first and a `N need attention, listed first` count in the header. Sorting *during*
the load was rejected deliberately — it moves content under the reader for the
whole load.

Severity itself is not decided in JavaScript. `ConnectorsHelper::SEVERITY_RANKS`
maps each probe state to a rank, the resolved row carries it as
`data-connector-rank`, the attention threshold is passed in as a value, and the
controller only compares numbers. A test asserts the rank table covers
`ConnectorStatusProbe::STATES` exactly, so a new state cannot quietly default
into the healthy group.

Two edges are handled where they would otherwise be invisible. Turbo Drive's page
cache restores this list *as the controller left it* — resolved bodies, and the
`eager` the controller itself wrote — so on a back-navigation onto a half-loaded
page the controller pre-settles anything already carrying content and counts only
frames it started; otherwise the in-flight count goes negative, the window blows
open, and the list never sorts. And a reorder moves DOM nodes, which drops
keyboard focus, so the sort stands down while focus is inside the list and
retries once it leaves.

### Authorizing from the Connectors page

A row that needs a consent screen runs one: **Authorize** (or **Re-authorize** on a
`needs_reauth` row) POSTs to the same `/mcp_oauth/initiate` the session banner uses,
just without a `session_id`. Authorizing a connector is something you do to Zimmer,
not to one session, and it used to cost you a throwaway session to do it.

A session-less flow differs from an in-session one in exactly two places:

- **It returns to `/connectors`** rather than to a session — through the callback,
  through paste-back, and through every `initiate` error exit. (A callback that fails
  outright renders the shared OAuth error page, as an in-session one does.)
- **It resumes nothing**, because nothing is parked on it. `McpOauthResumeService`
  is skipped rather than called with no session.

Everything in between — discovery, DCR, PKCE, the hosted callback, the paste-back
page, the stored `McpOauthCredential` — is the same code on the same path. The
credential is keyed on the server config, not on who started the flow, so a
connector authorized here is a connector every future session inherits.

Only rows where a consent screen is actually the fix get the button:
`needs_authorization` and `needs_reauth`. A `token_expired` row does not — the
refresh job resolves it without you. A `missing_configuration` row does not either:
its credential is a `${VAR}` secret and no OAuth provider will ever set it. Nor does
a server authenticated by a static header, whatever the vendor named it: with its
`${VAR}` set it is `ready`, and with it unset it is `missing_configuration` — never
`needs_authorization`, because there is no OAuth flow behind that button to run.

The button offers only catalog servers, and the session-less `initiate` enforces
that server-side: the server must be in the catalog and pass
`McpOauthCredentialInjector.oauth_capable_server?`. Both paths now read the server
URL from the catalog whenever the catalog has the server, so a `server_url`
submitted alongside a session-less `initiate` is ignored outright.

A session-less flow has no session to be reaped with (`Session has_many
:mcp_oauth_pending_flows, dependent: :destroy` is what collects the in-session ones),
so `initiate` calls `McpOauthPendingFlow.sweep_expired_session_less!` each time it
starts a flow. An abandoned Connectors-page flow would otherwise sit indefinitely
holding a PKCE `code_verifier` and a client secret.

## X (Twitter) is minted from `/supervisor`

The X MCP server does not go through anything above. It runs in static access-token mode, and the
token comes from an `XOauthCredential` row that `XOauthTokenVendor` resolves as
`${X_OAUTH_ACCESS_TOKEN}` at prepare time and `RefreshXOauthTokensJob` keeps fresh. X rotates
refresh tokens single-use and expires them, so that row is not minted once and forgotten: a reused
token, a double exchange or an expiry breaks the chain, the refresh fails permanently, and the only
way back is a human consenting on X again.

That consent runs from the Supervisor panel (`Supervisor::XOauthAuthorizationsController`):

- **Re-authorize with X** on a credential's page (`/supervisor/x_oauth_credentials/:id`) re-runs
  consent for that credential's account and env var.
- **Connect an X account** on the index asks for an account key and env var, then does the same for
  an account with no row yet.

```mermaid
sequenceDiagram
    participant O as Operator's browser
    participant Z as Zimmer /supervisor
    participant X as x.com / api.x.com

    O->>Z: POST /supervisor/x_oauth/authorize
    Z->>Z: XOauthPendingFlow.start!<br/>state (16B) + PKCE verifier, expires in 30 min<br/>replaces any flow for the same env var
    alt redirect URI is Zimmer's callback
        Z-->>O: 302 to X consent
        O->>X: approve
        X-->>O: 302 /supervisor/x_oauth/callback?state&code
        O->>Z: GET callback
    else redirect URI is anywhere else (the default)
        Z-->>O: consent link + paste box
        O->>X: approve
        X-->>O: 302 http://localhost:8080/callback?state&code (nothing listens)
        O->>Z: POST /supervisor/x_oauth/complete (the pasted URL)
    end
    Z->>Z: XOauthPendingFlow.claim!(state)<br/>conditional DELETE, so it succeeds once
    Z->>X: POST /2/oauth2/token (Basic client auth, code + verifier)
    X-->>Z: access + refresh token
    Z->>Z: XOauthBootstrap.complete! writes XOauthCredential
    Z-->>O: 302 to the credential's page
```

Things that hold on every path:

- **No leg asks for a credential**, the callback included, like the rest of `/supervisor`. Anything
  that can reach the host, an agent session included, can start a flow. Finishing one needs someone
  signed in to an X account to approve X's consent screen, and it replaces the credential vended for
  the env var the flow was started with. That is the same boundary as the MCP flow's, which has
  [none beyond the perimeter](#known-problems).
- **The `state` X echoes back is the only way to a flow.** A missing, unknown, replaced or expired
  state stops the request before anything is sent to X. Claiming deletes the row, so a replayed
  callback, a double-submitted paste and a second tab all find nothing. An expired flow is deleted
  when it is refused, and every start sweeps expired flows.
- **The paste-back requires the whole redirect URL.** A bare code is refused, because the state is
  what ties the code to the verifier that can redeem it.
- **A failed exchange stores nothing.** The code is single-use at X, so the page says to start
  again, and the credential Zimmer already holds is untouched.

Which of the two completions a deployment gets is decided by `X_OAUTH_REDIRECT_URI`: the flow
finishes on its own only when that is byte-for-byte `XOauthBootstrap.hosted_redirect_uri`
(`https://<APP_HOST>/supervisor/x_oauth/callback`). The default is `http://localhost:8080/callback`,
the one URI the X app already has registered, which is why paste-back is what ships. To get the
hosted callback, register `https://<APP_HOST>/supervisor/x_oauth/callback` on the X app in X's
developer portal, then set `X_OAUTH_REDIRECT_URI` to it. Registering it is a step on X's side that
no API reaches.

Consents in progress are listed at `/supervisor/x_oauth_pending_flows` (verifier not shown), where
one can be cancelled. There is deliberately no MCP tool for any of this: consent is a browser
handshake that needs a human signed in to X.

## Known problems

:::danger[Anyone who can reach the host can start an OAuth flow]
`McpOauthController` has `skip_forgery_protection only: [:callback, :initiate, :complete]` — and unless a
deployment turns on [web sign-in](/auth/web-sign-in/), Zimmer has
[no user authentication at all](/auth/overview/#1-human--zimmer-optional-web-sign-in).

The `state` parameter is the *only* CSRF defense on the callback. On `initiate`, the
defense is that the request cannot freely invent its target: whenever the catalog has
the server, its URL is read from there rather than from the request, and a session-less
`initiate` additionally refuses a server the catalog does not have at all. The gap that
remains is an **in-session** `initiate` naming a server *outside* the catalog — that one
still falls back to the submitted `server_url`, and discovery will fetch it.
:::

:::note[The loopback check has no production caller]
`McpOauthPendingFlow#localhost_flow?` parses `redirect_uri` and compares the **host** exactly against
`localhost`, `127.0.0.1` and `::1`; a malformed or schemeless URI is not a loopback. Nothing in the
app calls it — the decision that actually matters, whether a flow can be completed automatically, is
made by comparing the redirect against `build_redirect_uri`, below. The predicate is correct so that
the first caller inherits a correct answer, not because it gates anything today.
:::

:::note[Servers without `offline_access` issue one-shot credentials — and Zimmer says so]
Scope acquisition just joins whatever the server advertises in `scopes_supported`. If a server
doesn't advertise `offline_access`, no refresh token is issued and the credential is single-use:
nothing can renew it, so it becomes `requires_reauth?` the moment it lapses.

That is a permanent property of the server, and it is knowable the instant the token response
arrives. A token exchange that leaves no refresh token on the credential sets
`refresh_token_unsupported`, and `McpOauthCredential#requires_periodic_reauth?` (the flag, plus a
still-absent refresh token — so one that arrives later settles the question) drives an amber line on
the Connectors row saying the credential cannot be renewed and will need authorizing again. It is
said while the row is still green, which is the only time saying it helps
([#64](https://github.com/tadasant/zimmer/issues/64)).

"Leaves no refresh token" is the test, not "this response carried none": plenty of servers mint a
refresh token on first consent and omit it when re-authorizing a grant that is still live. A
re-authorization that omits one keeps the stored token rather than nulling it, and the flag is
derived from what survives — so a token exchange can never leave the row claiming renewable on a
credential it just emptied, or one-shot on a server already seen to issue a refresh token
([#309](https://github.com/tadasant/zimmer/issues/309)).

What has *not* changed: Zimmer does not ask for `offline_access` a server did not advertise, and the
re-authorization is still manual. The fix is that a permanent limitation is stated once, up front,
instead of resurfacing as "the agent randomly needs me to authorize this server again".
:::

:::note[client_id resolution order]
`McpOauthService` resolves `client_id` in this order: (0) Zimmer's **own hosted identity**, when the
server opts in with `oauth.clientIdentity: "cimd"` and the identity is configured on this deployment
(see [Zimmer's own client identity](#zimmers-own-client-identity-cimd-and-private_key_jwt));
(1) a **statically-configured** client id from
the server's catalog `oauth` block (`oauth.clientId`, camelCase; `client_secret` optional) — used
verbatim and, when present, DCR is skipped entirely; (2) **Dynamic Client Registration** (RFC 7591)
when the auth server advertises a `registration_endpoint`; (3) the literal `"zimmer"`
fallback, used only when neither a configured client nor a DCR endpoint is available. The configured
path exists for servers that require a pre-registered client and expose no usable DCR endpoint (e.g.
Slack, whose `slack-reframe` catalog entry ships its `clientId`) — there, the `"zimmer"`
literal is rejected outright (`invalid_client_id`). This is distinct from the fully-static
`PreregisteredOauthConfig` (Rails credentials `mcp_oauth_clients`), which also supplies the
authorization/token endpoints and bypasses discovery; the `oauth.clientId` path supplies only the
client id and still discovers endpoints via RFC 8414/9728.

The catalog `oauth` block also configures the **redirect URI** (`oauth.redirectUri`, camelCase;
`redirect_uri` accepted). It is read on the same footing as the client id, by the same resolution
the `PreregisteredOauthConfig` path uses: when set it wins over Zimmer's hosted
`/mcp_oauth/callback`, and when absent the hosted callback stays the default — which is what every
ordinary server uses. A pre-registered client only accepts the redirects registered against it at
the provider, and for a public client Zimmer does not own that is a fixed URL it cannot change:
Slack's `slack-reframe` entry declares `http://localhost:3118/callback`, and handing Slack the
hosted callback instead fails at the consent screen with `redirect_uri did not match any configured
URIs`.
:::

:::note[Paste-back is derived from the redirect URI, not a per-server flag]
Zimmer can only finish a flow automatically when the provider redirects back to the callback Zimmer
itself serves. So `McpOauthService#manual_completion_required?` marks a flow manual whenever its
redirect URI is not `build_redirect_uri` — a third-party `localhost` URL or an `oob` URN lands
somewhere Zimmer never sees, and the user completes it by pasting the resulting URL into
`POST /mcp_oauth/complete` ([manual (paste-back) completion](#manual-paste-back-completion)).

The test is "is this our callback", not "does this look like localhost": with `APP_HOST` unset the
hosted callback is *itself* `http://localhost:3000/mcp_oauth/callback`, which must stay automatic.
A `mcp_oauth_clients` credentials entry can still force paste-back with `manual: true` regardless of
its redirect URI; catalog-configured servers need no flag, because the declared redirect already
says whether Zimmer can receive the callback.
:::

:::caution[Re-authorizing a server reaches a live session as a notice, not as a reconnect]
Claude Code reads its MCP servers once, at launch. A running agent process therefore cannot be handed
a connection it did not start with, and Zimmer does not pretend otherwise: the only mechanism that
would is killing the process and starting another one, which is the double-process hazard
[#400](https://github.com/tadasant/zimmer/issues/400) documents.

So `McpOauthResumeService` re-spawns only a session that was *blocked* on OAuth (`failed` with
`oauth_required`, or `waiting` with `oauth_required_servers`). For a session that is `running` or
`needs_input` and wires the server whose grant was just renewed, it does three other things
([#195](https://github.com/tadasant/zimmer/issues/195)) and returns `:reconnect_pending`:

- **injects the fresh credential into the runtime store immediately**, rather than leaving it to be
  discovered at the next spawn, and clears the runtime's needs-auth memo for it;
- **records the server** under `metadata["mcp_oauth_reconnect"]`, which renders the session page's
  *"Authorization complete — reconnects on the next turn"* notice with a button that sends (or, on a
  running session, queues) an ordinary follow-up message;
- **writes a line into the session's own timeline** saying the grant is back and that the next message
  is what reconnects it.

The reconnect itself is the next turn's `gate_and_inject_oauth!`, which is also where the notice is
cleared — that spawn has injected the credentials, so the statement about the previous process is
spent. The button is deliberately a follow-up on the ordinary path rather than a new resume path:
`enqueue_new_session` replays the session's original prompt, which is the wrong thing to say in the
middle of a conversation.

**The notice reaches the session the flow was started from, and only that one.** A grant is keyed by
credential key, not by session, so re-authorizing from the Connectors page renews it for every session
that wires the server — and notifies none of them, because a session-less flow has no session to run
the service against (see the Connectors caution below, which says the same thing about a *parked*
session).
:::

:::note[The replayed turn carries its attachments — when there is still a first turn to replay]
When `McpOauthResumeService` resumes by re-queuing the *original* run, `AgentSessionJob` receives
images and files exclusively as job arguments, so a bare re-queue replayed "here is the screenshot,
fix this" with the prompt and without the screenshot. The resume now reads them back off the durable
volume through `Sessions::FirstTurnAttachments`
([#789](https://github.com/tadasant/zimmer/issues/789)) — but only when the session's transcript is
empty, meaning no turn has reached an agent yet. `oauth_required` is not exclusively a first-turn
failure: **Edit MCP servers** and **Edit plugins** set it when a human adds an OAuth server to a live
session, `AgentSessionJob`'s follow-up branch sets it under *"Follow-up blocked"*, and the post-spawn
MCP-failure classifier sets it after the process has run. On a session that has already run,
everything on its volume includes attachments earlier turns consumed, so the resume carries none —
and the spawn it re-queues resumes the existing conversation rather than replaying the prompt, so
there is no turn there to put them on.

A resume that delivers a **held follow-up** rather than the first turn carries none either, for the
same reason read the other way: those attachments belong to the first turn, and this is not it. When
there were any to leave behind, the session's timeline says so.
:::

:::caution[Authorizing from the Connectors page does not release a session parked on that server]
A session-less flow has no session to resume, so it does not run `McpOauthResumeService` at
all — not even for a session that is `failed` with `oauth_required` on the very server you
just authorized. The credential is stored and every *future* spawn picks it up, but the
parked session stays parked until you click Authorize on its own banner (which then takes
the already-have-a-credential branch: re-inject, clear the runtime needs-auth cache, resume).
:::

:::note[A server that fails before it connects is listed as `pending`, not omitted]
`mcp_servers_status` is built by `McpLogPollerService` from the per-server log directories Claude Code
creates under `~/.cache/claude-cli-nodejs/<project>/mcp-logs-<name>/`. A server that never gets far
enough to create a log directory (e.g. an OAuth-blocked streamable-http server stripped from the
launch) produces no key of its own.

`McpStatusPersisting` seeds a `pending` placeholder for every server in `session.all_mcp_servers` that
the detector said nothing about, so such a server is at least *listed*. It used to be skipped outright.
The session views already read an absent key as pending, but the JSON consumers do not — the REST API
and the `get_session` MCP tool hand back `custom_metadata` verbatim, so a broken server simply was not
in it, and absent there reads as "not configured" when the truth was "configured and broken". The
placeholder is written only when the key is absent, so it is a floor and never a correction: a real
status, from this poll or any earlier one, is never overwritten by it. `pending` is still not `failed`
— the log directory is the only evidence there is, and it does not exist — but the server no longer
vanishes ([#196](https://github.com/tadasant/zimmer/issues/196)).

One consumer treats it specially: `McpServerBackfill#detect_lost_mcp_servers` skips `pending` entries
when it looks for servers a regenerated config dropped, since a placeholder is the absence of evidence
rather than a server the session ever connected to.

**The detector is not the only thing that applies that floor.** Seeding it per poll leaves the key
absent for as long as no poll has reached `McpStatusPersisting` — the whole clone-and-prepare phase of
every turn, and *forever* on a turn whose process died before it wrote a transcript, since
`TranscriptPollerService` returns early when there is no transcript file to read. Worse, `resume` used
to delete the key outright, so a session that had been reporting `connected` for days went back to
having no key at all on its next turn ([#465](https://github.com/tadasant/zimmer/issues/465)).
Two paths that run before any detector can therefore write the key themselves, and they are not the
same operation:

| Where | What it does |
| --- | --- |
| `AgentSessionJob`, immediately before the spawn | Calls `Session#seed_mcp_servers_status_floor!` — literally the floor above, `pending` **only where no entry exists**, so a status carried over from an earlier turn survives. It runs once `air prepare` has, so auto-injected servers are in `all_mcp_servers` and get an entry too. |
| `SessionStateMachine#clear_stale_mcp_failure_metadata` | **Resets** every entry to `pending` on each `resume`. This one deliberately overwrites a real status: a `connected` belongs to the process that just exited, not to the one about to start. |

Both skip the write when what is stored already equals what they would write — the job's floor when
every server has an entry, the resume when every entry is already `pending` — so neither adds an
`UPDATE` or a session-card broadcast to a steady-state turn. The resume spans the union of
`all_mcp_servers` and the names already in the hash, so a soft-failing catalog read (which makes
`plugin_mcp_servers` return `[]`) cannot empty the reset and delete the key.
:::

:::note[Claude Code's credential store is per session; Codex's and Pi's are host-global]
Claude Code reads `.credentials.json` and its negative-auth cache `mcp-needs-auth-cache.json` out
of `CLAUDE_CONFIG_DIR`, and every Zimmer session has its own. Two things the credential writer still
handles: (1) a session's spawn and its follow-ups both read-modify-write that file while the CLI
refreshes MCP tokens into it mid-session, so `ClaudeMcpCredentialWriter` serializes the read and
the write under a `flock` on a sibling lock file (`ClaudeCredentialStore`) — last writer wins
otherwise, silently dropping a freshly-authorized token; (2) an auth failure poisons the
needs-auth cache for that session's later spawns — the entry makes Claude Code skip the connection
outright, so a freshly-injected token stays invisible until the entry is removed. Injecting
credentials and completing an authorize both clear the relevant cache entries. Per-session
directories are also what stopped one session's failure from poisoning every other session on the
worker. Codex re-reads its store on every connection and keeps no such cache, so its writer's
`clear_needs_auth_cache` is a no-op.
:::
