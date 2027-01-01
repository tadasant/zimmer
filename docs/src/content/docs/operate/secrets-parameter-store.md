---
title: Secrets in the Parameter Store
description: How Zimmer resolves MCP ${VAR} secrets from Google Parameter Manager and Secret Manager, and the exact steps to provision the credential that lets it.
---

Zimmer resolves the `${VAR}` placeholders in its MCP catalog from a **chain** of
sources. This page covers the first link — Google Parameter Manager + Secret
Manager — what it is for, how to provision it, and how to prove the credential is
the shape it claims to be.

**Zimmer works fine without it.** With no resolver credential configured the
chain is exactly the two links it has always had, the Connectors page says so,
and nothing raises. Wiring the store up is an upgrade, not a prerequisite.

## Agents never read this store

This is a production invariant: **no agent session gets access to the store's secrets.** The store is
for Zimmer's backend. A session reaches what a store credential unlocks in one of two ways only:

- **A short-lived token minted from it.** Zimmer's backend holds the long-lived grant and pushes each
  session turn a short-lived, scoped token. This is the [session token broker](/auth/token-broker/), which is
  [off by default](/auth/token-broker/#the-switch).
- **Going through strad**, which holds the credential and never hands it over.

So the store is not a source for anything an agent can read:

| Agent surface | Reads from |
| --- | --- |
| `air prepare`'s environment (what AIR resolves into `.mcp.json` / `.codex/config.toml`) | encrypted `mcp_secrets`, then process `ENV` without the names sessions are scrubbed of |
| `${VAR}`s Zimmer resolves after AIR (injected Zimmer servers, anything AIR left) | `SecretsInterpolator.for_agent_surface`: X tokens, encrypted `mcp_secrets`, then `ENV` without those names (no store link) |
| The clone's `.env` | encrypted `mcp_secrets` only, narrowed by `SessionSecretScope` |

`SessionSecretScope` reads the files of every skill and hook a session carries, looking for the
variables they use. Each process reuses an artifact's scan until the catalog loads or updates, and for
up to 10 minutes. A `$VAR` edited into a skill on disk any other way can take that long to reach a
session's environment, and one edited out can keep granting its key for as long.

The backend chain below keeps the store first. Connector status, readiness probes, Slack,
Live Mode and Zimmer's own settings all read it there. A catalog `${VAR}` kept **only** in
the store therefore fails a session with `air_secret_unresolvable`, by design. Route that server
through strad, or put the value in `mcp_secrets` if a long-lived credential in the agent's reach is
acceptable for it.

Two paths still carry a store value into a session. Both are listed in
[Limitations](/limitations/#two-store-secrets-still-reach-agent-sessions): the GitHub tokens below,
and Pi's `OPENROUTER_API_KEY`. The second one can be closed by turning on
[short-lived keys for Pi](#short-lived-keys-for-pi). It is off by default.

## The chain, and its order

| Order | Source | Where it lives |
| --- | --- | --- |
| 0 | `XOauthTokenVendor` | X access tokens only; ahead of everything because they rotate at runtime |
| 1 | **Google Parameter Store** | `zimmer-secrets-prod`, namespace `/zimmer/{env}/secrets/static/` (and, until the migration finishes, `/zimmer/{env}/mcp/static/`) |
| 2 | Rails encrypted credentials | `mcp_secrets:` in `config/credentials/{env}.yml.enc` |
| 3 | Process `ENV` | the container's environment |

The store goes **first** so migration is one reversible step per secret: write the
value into the store and it takes effect; delete it from the store and the
encrypted-credentials copy is live again. With the order reversed, adding a
secret to the store would do nothing until someone also deleted it from the
credentials file — a change with no visible effect is a change people stop
trusting.

**A miss is not an error.** A provider returns "not here" only when it reached
its backend and the name was not there. A provider that could not reach its
backend *raises*, and the chain does not catch it. Silently falling through to
the encrypted-credentials copy during a store outage is how a rotated credential
comes back from the dead; the credentials link exists to carry secrets that have
not migrated yet, not to paper over an unreachable store.

The Connectors page reflects that distinction directly: a secret the store says
it does not hold is **Missing configuration**, and a secret the store could not
be asked about is **Secret store unreachable**. They are different words because
they call for different actions.

### Printing a provider never prints a value

Every object that holds a secret prints as its class and a few safe fields:
names, paths, counts. It never prints a value. That covers the chain and each
of its links, the Parameter Store client, its service account, snapshot cache and
snapshot, a `SecretsInterpolator` resolution, `SecretsLoader::Secret`, and the
OAuth value objects (`ResolvedMcpCredential`, `PreregisteredOauthConfig::OAuthClient`,
`McpOauthService::OAuthMetadata`). So `p`, `pp`, an exception message or a log line
that names one of them is safe:

```text
#<SecretProviders::Env (values redacted)>
#<ParameterStore::GcpClient::Snapshot names={"/zimmer/production/secrets/static/" => ["GH_TOKEN"]} (values redacted)>
```

Ruby's default `inspect` on `SecretProviders::Env` would print the whole
process environment. The `RedactedInspect` module replaces `inspect`, `to_s`
and `pretty_print`, and `as_json` on plain objects, and changes nothing that
reads a value.
ActiveRecord models get the same treatment from `filter_attributes`, which
inherits the `filter_parameters` list and matches top-level column names. A
column that holds tokens as nested JSON keys, like `claude_accounts.oauth_config`,
is named in its model's `filter_attributes`. `test/services/redacted_inspect_test.rb`
fails if a new `SecretProviders` class lacks the module, or if a
credential-shaped column is missing from a model's filter.

## Not only MCP secrets: `GH_TOKEN` and Slack

The chain serves Zimmer's backend. The `${VAR}` placeholders in an agent's MCP config resolve
without it; see [Agents never read this store](#agents-never-read-this-store). The exceptions below are the reason the
namespace is called `secrets` rather than `mcp` — see [The namespace
rename](#the-namespace-rename-from-mcp-to-secrets).

**`GH_TOKEN`** — the token the `gh` CLI authenticates with — and its per-owner siblings
**`GH_TOKEN__<OWNER>`** are read from this same chain by `GhTokenProvisioner`. It publishes them into the
container's **process environment** at boot and again on every GitHub poll tick, clocked to at most
one chain pass every five minutes. They have to be environment variables rather than resolved
placeholders because most of their consumers are not ours to hand an env hash to: git spawns its
credential helper itself, and spawned agent sessions start from the worker's environment. The
per-owner names are discovered by prefix, so seeding a new `GH_TOKEN__<OWNER>` adds an owner. See
[GitHub tokens: one per repository owner](/operate/provisioning/#github-tokens-one-per-repository-owner).

Two consequences follow from that, both deliberate:

- **It is readable by a session.** A session is handed its own repository owner's token, and anything
  running in it can recover that value with `gh auth token`. Sessions run as the worker's user, so a
  process that goes looking can read the rest of the map from another process's environment too.
  The per-session narrowing is defense in depth, not isolation. So the token is minted on a dedicated non-primary account with least-privilege
  scopes and never `workflow` — see [Staging `gh`
  auth](/operate/provisioning/#staging-gh-auth-the-tadasant-test-account). This is the same
  reasoning that keeps the resolver credential *out* of a session's environment: an address is not a
  credential, and a scoped read token is not a master key.
- **A delete does not propagate; a rotation does.** `ENV` is both where the provisioner writes and
  the chain's last link, so a `GH_TOKEN` removed from the store falls through to the copy already in
  the environment until the process restarts. A new version at the same path — the actual rotation
  path — propagates within the snapshot TTL.

**Slack** works the other way round. `SlackService` reads `SLACK_BOT_TOKEN`,
`ENG_ALERTS_SLACK_CHANNEL_ID` and `SLACK_BOT_MENTION_ALLOWED_USER_IDS` from the chain inside Rails
each time it needs them, and nothing writes them to ENV. So a token seeded at
`/zimmer/{env}/secrets/static/SLACK_BOT_TOKEN` reaches the trigger pollers, the Slack health check,
reactions and error replies, and the channel picker, but no agent session. A session given a Slack
MCP server gets `${SLACK_BOT_TOKEN}` from encrypted `mcp_secrets` only. A token kept only in the
store fails that session with `air_secret_unresolvable`. When the token rotates, the next call builds a new Slack
client. If the store cannot be reached, Slack reads as not configured for that tick. The allow-list
is the exception: it raises, because an empty allow-list means everyone.

## The namespace rename: from `mcp` to `secrets`

Zimmer's secrets live at:

```
/zimmer/{env}/secrets/static/{VARIABLE_NAME}
```

Two segments doing two different jobs:

- **`secrets`** is the *scope* — whose secrets these are. It used to say `mcp`,
  which was accurate when the chain served nothing but `${VAR}` placeholders in
  MCP server configs. `GH_TOKEN` and `OPENROUTER_API_KEY` are not MCP secrets,
  and they were never going to be the last of their kind, so the segment now says
  what the namespace holds.
- **`static`** is the *kind*, and it is unchanged. It has been there from day one
  so that a future kind (`oauth`, say) is a new prefix rather than a migration of
  every existing path — the property this rename was careful to keep.

The trade is four characters of id budget. `Namespace.parameter_id` folds a path
into a GCP resource id capped at 63 characters, and the canonical prefix
`zimmer-production-secrets-static-` is four longer than the old one, so a
variable name has 30 characters before the fold starts truncating and appending
an 8-character hash of the full path. Every name Zimmer holds today is well
inside that, and the overflow path is deterministic and tested rather than
lossy.

### Why the rename is a data migration and not a string change

The fold from a path to an id is **lossy and one-way**, and the id is embedded in
the `__REF__` the envelope carries. A renamed path lands on a different id:

```
/zimmer/production/mcp/static/STRAD_API_KEY     → zimmer-production-mcp-static-strad-api-key
/zimmer/production/secrets/static/STRAD_API_KEY → zimmer-production-secrets-static-strad-api-key
```

There is no GCP verb that renames a parameter, so moving a secret is **create the
new pair, verify it resolves, delete the old pair** — never an edit in place.

### The resolver reads both namespaces

The code deploy and the data move are separate events, and nobody controls the
order. The chain's contract is that [a miss is not an
error](#the-chain-and-its-order): it falls through to the encrypted credentials
and then to `ENV`. So a resolver reading only the new namespace before the data
moved would not raise — every store-only secret would quietly read as **Missing
configuration**, with the Connectors page the only place it showed, and sessions
would spawn with unresolved `${VAR}`s.

`Namespace.read_namespaces` therefore returns both, canonical first:

| Order | Namespace | Written? |
| --- | --- | --- |
| 1 | `/zimmer/{env}/secrets/static/` | yes — everything writes here |
| 2 | `/zimmer/{env}/mcp/static/` | no — read only, until the migration finishes |

Canonical-first is the same precedence argument the chain itself makes: a value
written to the new path takes effect the moment it lands, rather than waiting for
someone to delete the old copy.

**This costs nothing.** `GcpClient#resolve_all` reads both in one pass, because
the read cost is per *project* — one `parameters.list` plus a `:render` per
managed parameter — and the namespace is a fence applied to the rendered envelope
afterwards. Two namespaces are the same API traffic as one, and a test pins that.

### Telling a half-done migration from a finished one

Because nothing raises either way, the state has to be *reported*. Three surfaces:

- **The Connectors page store banner** names the variables still sitting in the
  pre-rename namespace, or says that nothing does and the old read path can be
  dropped. It reads them off the snapshot the provider already holds, so it costs
  no extra call.
- **Each variable's `GSM` badge** carries the namespace that actually answered for
  *that* variable, in its tooltip.
- **`get_system_health`'s `Secret Store` section** says the same thing to an agent
  session, which cannot read a web page. It names the canonical namespace, the
  pre-rename namespaces still being read, and the sorted list of variable names
  still answering from them — **names only, never values**, because that response
  is read by other agent sessions. It reports off the snapshot the process already
  holds and never refreshes it, so it costs the store nothing even during an
  outage.

That third one is the precondition check for dropping the pre-rename read path, and
it answers in both directions: `none — that read path can be dropped` once the data
has moved, and `none — the namespace migration is complete` once
`Namespace.read_namespaces` returns one namespace. A namespace the process holds no
snapshot of says `unknown` rather than reading as finished, because reporting an
unread namespace as an empty one is the single wrong answer here — it would tell the
follow-up PR to go ahead. `SnapshotCache#get` cannot tell those two apart, which is
why `legacy_variables` reads through `peek` and answers `nil`.

### Running the migration

`ParameterStore::NamespaceMigration` does the four steps per variable — read the
old path, write the new one, verify the new one resolves *through the ordinary
resolution chain fenced to the canonical namespace*, then delete the old pair. It
holds no cursor: every step is decided from what the store holds right now, so a
run that dies halfway is finished correctly by the next one, and a run over a
completed migration does nothing and says so.

It refuses one thing: if both paths hold a variable with **different** values, it
does not choose. The canonical value is the live one, so copying the old copy over
it would silently roll back whatever rotation set it. That variable is reported as
a conflict and left alone.

```bash
# Plan it. Reads both namespaces, prints what it would do, writes nothing.
ZIMMER_PARAMS_PROJECT_ID=zimmer-secrets-prod \
ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON="$(cat resolver-key.json)" \
ZIMMER_PARAMS_WRITER_SERVICE_ACCOUNT_KEY_JSON="$(cat writer-key.json)" \
PARAMS_ENV=production \
  bin/rails parameter_store:migrate_namespace

# Do it. Same invocation, plus CONFIRM naming the environment.
CONFIRM=production ... bin/rails parameter_store:migrate_namespace!
```

`PARAMS_ENV` names the namespace's environment, which is **not** this process's
`RAILS_ENV`: migrating production's namespace from somewhere that is not
production is the normal case. `PRUNE=false` stops after the copy, leaving both
copies in place — the safe, fully reversible half-step.

The task refuses to start unless the writer credential's permissions probe says it
can do what the run needs, so a credential that can create but not delete fails
before anything is written rather than halfway through.

### Why this one ships as a rake task

Zimmer's rule is that [ops actions ship with the
deploy](/operate/deploying/#ops-actions-ship-with-the-deploy), and the default
answer to "someone then runs `rake …`" is a post-deploy task. This is the
exception, for the reason the design exists: **Zimmer's resolver credential holds
no write permission**, deliberately and checkably, and it is the one credential
baked into the image. Shipping the migration as a job would mean deploying the
[writer's key](#a-writer-identity-for-the-namespace-migration) into that image to run once —
permanently widening the blast radius of the baked credential to save a human one
command.

So it runs from wherever the writer credential already is. It touches no Zimmer
database and no running process — only Google — so it does not need a shell on the
production box, and should not have one.

### The order a human has to do this in

1. **Widen strad's Secrets Console** to accept the new namespace (below), *before*
   anything writes there. Under `namespacesStrict: true` a path outside the listed
   namespaces is refused outright.
2. **Deploy this change.** The resolver now reads both namespaces, so this is safe
   with the data untouched: every secret keeps resolving from where it already is.
3. **Run the migration**, staging first, dry run first.
4. **Confirm on the Connectors page** that the banner says nothing remains in the
   pre-rename namespace.
5. **Drop the pre-rename read path** in a follow-up PR — a change to
   `Namespace.read_namespaces` and the tests that pin it, and nothing else.

## Why a separate GCP project

**The fence is the GCP project, not the namespace.** `parameters.list` authorizes
on the project parent (`projects/N/locations/global`), whose resource name never
starts with a path prefix, so an IAM condition cannot carry the namespace — it
would deny the very call that matters. The path prefix is a code-level guard;
the project is the boundary.

Zimmer therefore gets **`zimmer-secrets-prod`**, its own project, rather than a
namespace inside strad's `strad-secrets-prod`. The deciding reason:

- Zimmer's resolver needs `secretmanager.secretAccessor` — real secret **value**
  access — because it injects resolved values into MCP server configs at session
  start. strad's MCP-facing viewer identity deliberately lacks exactly that
  permission, and that single omission *is* strad's fence.
- Putting Zimmer's value-reading identity inside `strad-secrets-prod` would hand
  a second application's runtime read access to every strad secret value, which
  inverts that property. It runs the other way too: strad's admin console would
  hold write access over Zimmer's secrets.

The cost is one extra project and three API enablements. That is cheap next to a
shared blast radius.

This holds even under the strategic direction where nearly all of Zimmer's MCP
servers eventually route through strad on a single shared `${STRAD_API_KEY}`: a
shared project would mean a strad compromise reads Zimmer's strad key, and a
Zimmer compromise reads strad's own credentials.

## How a secret is stored

Two resources per secret, joined by GCP itself:

```mermaid
flowchart LR
  C["Zimmer resolver"] -->|"GET .../versions/v1:render"| A
  A["Parameter Manager parameter<br/>zimmer-production-secrets-static-strad-api-key<br/>payload = envelope holding __REF__"]
  A -->|"GCP dereferences the ref server-side"| B["Secret Manager secret<br/>same id, holds the bytes"]
  B -->|"rendered envelope, real value"| C
```

The Parameter Manager payload is an **envelope**:

```json
{
  "path": "/zimmer/production/secrets/static/STRAD_API_KEY",
  "secret": true,
  "value": "__REF__(\"//secretmanager.googleapis.com/projects/zimmer-secrets-prod/secrets/zimmer-production-secrets-static-strad-api-key/versions/latest\")"
}
```

A secret written through strad's Secrets Console carries one more field:

```json
{
  "path": "/zimmer/production/secrets/static/STRAD_API_KEY",
  "secret": true,
  "value": "__REF__(\"//secretmanager.googleapis.com/...\")",
  "encoding": "base64url"
}
```

Four things about it matter:

- **The parameter never holds the secret.** It holds a pointer. A test asserts
  the value appears in no Parameter Manager payload.
- **`versions/latest`** means rotating the secret needs no new parameter version.
- **`path`** is the collision guard. `ParameterStore::Namespace.parameter_id`
  folds a path to a flat, lowercased GCP id, and that fold is lossy — `A_B` and
  `a-b` collapse together. Every read compares the envelope's own `path` against
  the path it asked for, so a resolving id is never mistaken for the right
  parameter.
- **`encoding`** says how the bytes behind the pointer are stored, and the
  resolver honours it. See below.

Only parameters labelled `managed-by=zimmer` or `managed-by=strad` are read.
Zimmer stamps `zimmer` on what it writes. strad's Secrets Console stamps `strad`
on everything it creates, including values it writes into Zimmer's namespace. The
label only keeps a hand-made or foreign parameter from being read at all. The
namespace fence is the envelope's `path`, so a `strad`-labelled parameter for any
other tree in the project is still ignored. A delete accepts either label too.

### The `encoding` field

`:render` does not rebuild the JSON payload — it substitutes the secret's bytes
into the payload **text** and then checks the result for structural damage. A
value carrying a `"`, a `\`, a brace, a bracket or a newline breaks the string it
lands in, and Parameter Manager answers `400 INVALID_ARGUMENT … injection
detected`. A JSON array of token records fails every time.

strad's Secrets Console — the recommended human write surface for this store —
therefore stores every secret's bytes **base64url**, unpadded, and declares it
with `"encoding": "base64url"`. The alphabet is exactly `[A-Za-z0-9_-]`, so
nothing in a rendered payload can have structural meaning. The writer's copy of
that rule is `servers/secrets/shared/src/parameter-wire.ts` in `tadasant/strad`.

Zimmer's resolver reads the field, and each outcome is deliberate:

| `encoding` | What the resolver does |
| --- | --- |
| absent | The literal bytes, unchanged. This is a **documented** state, not an unknown one: every value seeded before the encoding existed is this, and so is everything `ParameterStore::WriteClient` writes. |
| `base64url` | Decoded — and only if the stored bytes really are base64url of valid UTF-8. Standard-alphabet or padded base64 decodes correctly too; a value is never refused for how it is *spelled*, only for not decoding. Bytes that do **not** decode are refused exactly like the row below, and the log line says which of the two it was. |
| anything else | **Refused.** The name is dropped from the snapshot, an error naming the variable is logged, and the Connectors banner lists it as held-but-not-served. |

Refusing is the point. Passing an unrecognised encoding through is how a session
ends up with base64url text where a credential should be — a hit with the wrong
bytes, which no probe catches, on a store where reveal is off so nobody can
eyeball the value either. The refusal drops **one name**, not the resolve: the
chain treats a miss as a miss and falls through to the encrypted credentials,
rather than one bad parameter taking every other `${VAR}` in the project with it.

`ParameterStore::WriteClient` does not write the field — it stores literal bytes,
which the table's first row covers — so a value it writes and a value the console
writes both resolve correctly.

Two consequences of that asymmetry, both recorded in
[limitations](/limitations/#-the-envelope-zimmer-tells-you-to-store-breaks-on-any-secret-containing-a-quote-brace-or-newline):
a value whose bytes carry JSON structure **must not** be stored as literal bytes
— by `WriteClient` or by the [`gcloud` seeding flow](#adding-a-secret) — because
the write lands, the subsequent `:render` 400s, and one such parameter fails the
resolve of the whole project; use the console for those. And
`parameter_store:migrate_namespace` refuses to copy a variable whose pre-rename
envelope declares an encoding, reporting it as `unsupported_encoding`, because it
reads decoded bytes and could only write literal ones; re-seed those at the
canonical path through the console instead.

## Provisioning — a human must do this

**No agent in this deployment can.** There is no `gcloud` on the box and no GCP
MCP server in the catalog; CI holds no IAM-admin credential for this project.
Creating the project, minting the service account and granting roles is a human
prerequisite, exactly as it was for strad's resolver.

Run the whole section in one sitting.

The same is true of the **writer** identity the namespace migration needs — see
[A writer identity, for the namespace migration](#a-writer-identity-for-the-namespace-migration).
No agent can make that grant, and the running app never holds the key.

### 1. The project and its APIs

```bash
PROJECT=zimmer-secrets-prod

gcloud projects create "$PROJECT"
gcloud services enable parametermanager.googleapis.com \
                      secretmanager.googleapis.com \
                      cloudresourcemanager.googleapis.com \
                      --project "$PROJECT"
```

`cloudresourcemanager.googleapis.com` is not optional: the capability probe the
Connectors page shows calls `projects:testIamPermissions` on it. Without it the
page reports "could not confirm what this credential may do" rather than a
capability.

### 2. The resolver identity, and exactly three roles

```bash
PROJECT=zimmer-secrets-prod
SA=zimmer-secrets-resolver
MEMBER="serviceAccount:${SA}@${PROJECT}.iam.gserviceaccount.com"

gcloud iam service-accounts create "$SA" \
  --display-name "Zimmer secrets (runtime resolver: reads parameter + secret VALUES, writes nothing)" \
  --project "$PROJECT"

# List parameters and their versions.
gcloud projects add-iam-policy-binding "$PROJECT" \
  --member "$MEMBER" \
  --role roles/parametermanager.parameterViewer \
  --condition=None

# Actually :render a version. parameterViewer grants the LISTS but NOT render —
# verified the hard way during provisioning, where render 403'd with viewer alone.
gcloud projects add-iam-policy-binding "$PROJECT" \
  --member "$MEMBER" \
  --role roles/parametermanager.parameterAccessor \
  --condition=None

# The other half of a :render — dereference the __REF__ the envelope carries.
gcloud projects add-iam-policy-binding "$PROJECT" \
  --member "$MEMBER" \
  --role roles/secretmanager.secretAccessor \
  --condition=None
```

| Role | Why |
| --- | --- |
| `roles/parametermanager.parameterViewer` | `parameters.list` + `parameterVersions.list` — the two calls `GcpClient#resolve` makes before it renders anything. |
| `roles/parametermanager.parameterAccessor` | `parameterVersions.render`. **`parameterViewer` does not grant this** — with viewer alone the lists succeed and every render 403s, which looks like a working credential right up until nothing resolves. |
| `roles/secretmanager.secretAccessor` | `secretmanager.versions.access`. Not the read path — `:render` dereferences as the *parameter's* principal, so the resolver never calls Secret Manager itself. This is what the [seeding flow](#adding-a-secret) and the audit below assert against. No create, no update, no destroy, no policy read. |

Deliberately **not** granted:

- `roles/parametermanager.admin` / `roles/secretmanager.admin` — that pair is the
  console's admin identity. The resolver never writes, and the one write path in this repo, the
  namespace migration, runs as
  [a separate identity](#a-writer-identity-for-the-namespace-migration) holding
  neither.
- `roles/editor`, `roles/owner` — both grant `versions.access` **and** write.
  Either makes the split decorative.
- `roles/secretmanager.viewer` — metadata-only reads Zimmer never performs.

Bindings are project-level rather than per-secret because a human adds new
secrets at runtime; a per-secret binding set goes stale the moment they do, and
the failure surfaces in production as a `${VAR}` that resolves to nothing.

`--condition=None` only suppresses gcloud's interactive condition prompt; it adds
no binding condition.

#### Optional: a signing key for Zimmer's OAuth client identity

[Zimmer's own OAuth client identity](/auth/mcp-oauth/#zimmers-own-client-identity-cimd-and-private_key_jwt)
signs its `private_key_jwt` assertions with a Cloud KMS key, and it calls KMS as **this** service
account. It is the one GCP identity a deployed Zimmer already holds. A second account would be one
more key in the same container's environment, guarded by the same boundary, so it would add a
credential without adding any isolation. The grant is two roles **on one key**, not on the
project, so the project-level audit below still sees exactly three roles:

```bash
PROJECT=zimmer-secrets-prod
gcloud services enable cloudkms.googleapis.com --project "$PROJECT"
gcloud kms keyrings create zimmer-oauth-client --location global --project "$PROJECT"
gcloud kms keys create client-assertion --keyring zimmer-oauth-client --location global \
  --purpose asymmetric-signing --default-algorithm ec-sign-p256-sha256 \
  --protection-level software --project "$PROJECT"

for ROLE in roles/cloudkms.signer roles/cloudkms.publicKeyViewer; do
  gcloud kms keys add-iam-policy-binding client-assertion --keyring zimmer-oauth-client \
    --location global --project "$PROJECT" \
    --member "serviceAccount:zimmer-secrets-resolver@${PROJECT}.iam.gserviceaccount.com" --role "$ROLE"
done
```

| Role (on the key) | Why |
| --- | --- |
| `roles/cloudkms.signer` | `cryptoKeyVersions.useToSign`: one `asymmetricSign` per token request. |
| `roles/cloudkms.publicKeyViewer` | `cryptoKeyVersions.viewPublicKey`: the public key for the JWKS, read once per process. |

Not `roles/cloudkms.signerVerifier` (verifying is the authorization server's job), and nothing
that can create, destroy or import key versions. A KMS private key cannot be exported at any
protection level. `--protection-level hsm` puts it in an HSM as well, at a higher monthly price.
Then set `ZIMMER_OAUTH_CLIENT_KMS_KEY_VERSIONS` to
`projects/zimmer-secrets-prod/locations/global/keyRings/zimmer-oauth-client/cryptoKeys/client-assertion/cryptoKeyVersions/1`.
The resource name is an address, not a secret.

### 3. Mint the key

```bash
gcloud iam service-accounts keys create /tmp/zimmer-secrets-resolver.json \
  --iam-account "${SA}@${PROJECT}.iam.gserviceaccount.com" \
  --project "$PROJECT"
```

### 4. Audit it — assert exactly these roles and nothing more

Two halves. The first reads the policy:

```bash
diff <(gcloud projects get-iam-policy "$PROJECT" \
         --flatten="bindings[].members" \
         --filter="bindings.members:${MEMBER}" \
         --format="value(bindings.role)" | sort) \
     <(printf 'roles/parametermanager.parameterAccessor\nroles/parametermanager.parameterViewer\nroles/secretmanager.secretAccessor\n') \
  && echo "OK: the resolver holds exactly the intended roles" \
  || echo "DRIFT: the resolver's bindings are not the intended set (see the diff above)"
```

The second proves the **capability**, which is stronger — it accounts for
anything inherited from a folder or the organisation that a project-level
`get-iam-policy` does not show:

There is **no `gcloud projects test-iam-permissions` subcommand** — call Cloud Resource Manager's REST endpoint directly. This is also exactly what `ParameterStore::Capabilities` calls at runtime, so the audit and the banner are asking Google the same question:

```bash
gcloud auth activate-service-account --key-file /tmp/zimmer-secrets-resolver.json

curl -s -X POST \
  -H "Authorization: Bearer $(gcloud auth print-access-token)" \
  -H "Content-Type: application/json" \
  "https://cloudresourcemanager.googleapis.com/v1/projects/${PROJECT}:testIamPermissions" \
  -d '{"permissions":[
        "parametermanager.parameters.list",
        "parametermanager.parameterVersions.list",
        "parametermanager.parameterVersions.render",
        "secretmanager.versions.access",
        "parametermanager.parameters.create",
        "parametermanager.parameterVersions.create",
        "secretmanager.secrets.create",
        "secretmanager.versions.add",
        "secretmanager.secrets.setIamPolicy",
        "secretmanager.secrets.delete",
        "parametermanager.parameters.delete",
        "parametermanager.parameterVersions.delete"]}' | jq -r '.permissions[]' | sort

# EXPECTED — exactly these four and no others:
#   parametermanager.parameterVersions.list
#   parametermanager.parameterVersions.render
#   parametermanager.parameters.list
#   secretmanager.versions.access
#
# Every MUTATING permission MUST be absent. Their absence is the "reads values,
# writes nothing" claim, checked rather than asserted. If the list comes back
# empty, the SA has no project access at all and something above failed.
#
# `ParameterStore::Capabilities::WRITE_PERMISSIONS` is the same list in code, and
# `Capabilities#least_privilege?` is this assertion at runtime. The namespace
# migration, the one thing that writes, uses a SEPARATE identity — see
# "A writer identity, for the namespace migration" below — precisely so that
# this audit keeps returning the same four.

gcloud config set account <your-own-account>   # switch back off the SA
```

Zimmer runs the same probe continuously: the Connectors page's secret-store
banner reports **least privilege**, **also holds write permissions** (naming
them), **cannot read secret values**, or **could not confirm** — the last being a
distinct state, never reported as a denial.

**"Can read" means `parametermanager.parameterVersions.render`, and only that.**
`GcpClient` lists a namespace and calls `:render` on each parameter; it never
calls Secret Manager directly, so `secretmanager.versions.access` on its own
resolves exactly nothing. The banner requires `render` before it will say a
credential can read — the two used to be ORed, which reported an
access-but-no-render credential as healthy least privilege while every `${VAR}`
came back empty. Render is also *sufficient* on its own: it dereferences a
`__REF__` as the parameter's principal rather than the caller's, which is why the
credential can return a value it holds no `access` on. `versions.access` stays in
the intended grant because [seeding a secret](#adding-a-secret) and the audit
above both depend on it, not because the resolver reads through it.

### 5. Deliver the key to Zimmer

Zimmer reads three environment variables:

| Variable | Value | Sensitive? |
| --- | --- | --- |
| `ZIMMER_PARAMS_PROJECT_ID` | `zimmer-secrets-prod` (staging: `zimmer-secrets-staging`) | No — the store's address is not a credential |
| `ZIMMER_PARAMS_LOCATION` | `global` (the default) | No |
| `ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON` | **base64** of the key JSON | **Yes** |

The key is read from `ENV`, deliberately **not** from Zimmer's encrypted
credentials: it is the key to the store meant to supersede that file, and
keeping it there would make rotating it require re-encrypting the very thing it
replaces.

All three are wired in this repo — `config/deploy.production.yml` puts the two
address variables in `env.clear` and the credential in `env.secret`, and
`.kamal/secrets.production` maps it from the deploy environment. The only step
left outside this repo is **setting the GitHub Actions secret**.

#### Base64, and why it is not optional

Encode the key before pasting it:

```bash
base64 -w0 < /tmp/zimmer-secrets-resolver.json
```

Kamal hands env vars to Docker through an **env-file**, which is one line per
variable. Kamal escapes each value with Ruby's `String#dump`, so a real newline
becomes the two characters `\n` — and Docker's `--env-file` parser unescapes
**nothing**, so those two characters arrive literally.

`gcloud iam service-accounts keys create` writes **pretty-printed** JSON. Pasted
raw, it reaches the container with `\n` between its fields and `JSON.parse`
rejects it outright. It is the same constraint that makes `ZIMMER_OPERATOR_SSH_KEY`
base64.

Measured end to end through a real `docker run --env-file`, for one 2048-bit key:

| Pasted as | In the container | Result |
| --- | --- | --- |
| pretty-printed JSON (2367 B, 13 lines) | 2407 B, **1 line** — newlines became `\n` | **rejected**, not valid JSON |
| minified JSON, `jq -c` (2321 B) | 2348 B — only the `\n` escapes doubled | works |
| base64 (3096 B) | 3096 B, unchanged | works |

`ParameterStore::ServiceAccount.parse` accepts base64 **or** raw JSON, so a
minified paste is not a corruption trap and a local `ENV[...]=` in a console still
works. Base64 is what the runbook says because it is the one form that cannot be
got wrong.

**Getting this wrong is quiet.** A credential that will not parse is not a crash:
absence is a designed state, so Zimmer boots, resolves every `${VAR}` from
encrypted credentials exactly as before, and the store simply never turns on. The
Connectors page is where it shows — it names the reason (`… is not valid JSON, nor
base64 of valid JSON`).

#### Set the secret

Two steps, both in the private production repo (`tadasant-internal`), and the
second is a code change rather than a setting:

1. Add the GitHub Actions secret `PROD_ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON`.
2. Name it in **both** places `zimmer-deploy-prod.yml` enumerates secrets — the
   `Kamal deploy (production)` step's `env:` block, *and* the `-e` passthrough list
   in the `kamal()` docker wrapper. Consider adding it to that step's
   `: "${…:?}"` assert block too, alongside `PROD_OPERATOR_SSH_KEY`.

The second step is the one that gets skipped, and skipping it is invisible. That
workflow's own comment says why: a var missing from the `env:` block *"would just
arrive empty, and Kamal's `FOO=$FOO` mapping in `.kamal/secrets.production` would
resolve to blank with no error."* Combined with this module's
degrade-rather-than-crash design, the result is a deploy that looks completely
healthy while the store never turns on — the same silent failure as a wrong paste
format, reached by a different route. The Connectors page is where you check.

Then:

```bash
shred -u /tmp/zimmer-secrets-resolver.json
```

#### Staging gets its own project, and one more link than production

Staging is where the store path gets rehearsed before production — the render
join, the per-parameter `secretAccessor` grant, the Connectors banner — so it
reads a store of its own: `zimmer-secrets-staging`, provisioned exactly like the
production project above, with its own resolver service account holding the same
three roles and nothing more.

It is **not** production's. Pointing a throwaway box that agent sessions have root
on at `zimmer-secrets-prod` would hand them a credential that reads production
secret *values*. The two projects also mean two namespaces:
`Namespace.static_namespace` folds in `Rails.env`, so staging reads
`/zimmer/staging/secrets/static/` and cannot see production's.

The wiring is four links. Three are files in **this** repo; the fourth is a
repository setting a human adds:

| Link | Where | Asserted by a test? |
| --- | --- | --- |
| The step's `env:` allowlist | `.github/workflows/deploy-staging.yml`, the `Kamal deploy (staging)` step | yes |
| The Kamal mapping | `.kamal/secrets.staging` | yes |
| The `env.secret` list, plus the address in `env.clear` | `config/deploy.staging.yml` | yes |
| GitHub Actions secret `STAGING_ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON` | this repo's settings | no — a test cannot read the repo's Actions secrets |

`test/config/parameter_store_env_delivery_test.rb` asserts all three file-level
links, including the `env:` allowlist — the one the production runbook calls "the
one that gets skipped, and skipping it is invisible". Production's workflow lives
in `tadasant-internal`, so there it can only be written down; staging's is here,
so there it is a test.

:::caution[A second workflow deploys staging too]
`tadasant-internal`'s staging cutover workflow runs its own `kamal deploy` against
this same box, through its own explicit `env:` allowlist. It needs **both** halves
of its own: the `env:` line, and the Actions secret in *that* repo — Actions
secrets are per-repository unless shared at the org or environment level, so an
`env:` line naming a secret the repo does not hold resolves to blank, which is the
failure this whole page is about. Nothing here can see any of it: no test in this
repo reads another repo's workflow.

Neither deploy path delivers the credential for the other. Wire one and the other
still runs degraded — successfully, and silently.
:::

**The credential stays optional, deliberately** — no `:?` assertion anywhere in the
chain. Unset means the store link is simply absent: `SecretProviders.build`
composes `[rails_credentials, env]`, nothing raises, and staging resolves every
`${VAR}` from the committed `staging.yml.enc` exactly as it always has, with the
Connectors page saying the store is not configured rather than reporting a
failure. That is what makes *landing* this wiring a no-op for every credential
already in use, and it is why the address can be wired in `env.clear` before the
secret itself exists.

The fallback does not extend past that, and the difference bites after the secret
is seeded: it is for an **unconfigured** store, not a broken one. Once a credential
is present, a **cold** failure — the first read of a namespace, with no snapshot
held — re-raises, and the chain does not rescue it. A failure with a snapshot in
hand serves the last known good values and warns instead; see [caching and failure
behaviour](#caching-and-failure-behaviour). Unset is a no-op; a cold failure
against a configured store is a hard failure, by design.

The deploy prints which state it is in:

```
✅ Parameter Store ON (resolver key set; reads /zimmer/staging/secrets/static/ and, until the migration finishes, /zimmer/staging/mcp/static/ in zimmer-secrets-staging)
```

### If any CI or deploy step handles this key

Use the leak-safe shape. The GitHub Actions runner prints a step's resolved
`env:` block — **names and values** — in the log-group header *before* the `run:`
body executes, so `::add-mask::` inside the body is always too late. `$GITHUB_ENV`
is worse: the runner folds job-level env into every later step's header.

Write the value to disk under `umask 077` in `$RUNNER_TEMP`, register masks
line-by-line, and put only a **path** in `env:`:

```yaml
- name: Fetch the resolver credential
  id: resolver
  run: |
    set -euo pipefail
    umask 077
    dir="$RUNNER_TEMP/zimmer-params"
    mkdir -p "$dir"
    out="$dir/resolver-key.json"
    gcloud secrets versions access latest --secret "$NAME" --project "$P" > "$out"
    while IFS= read -r line || [ -n "$line" ]; do
      [ "${#line}" -ge 8 ] || continue
      printf '::add-mask::%s\n' "${line//%/%25}"
    done < "$out"
    printf 'file=%s\n' "$out" >> "$GITHUB_OUTPUT"

- name: Use it
  env:
    # A PATH, not the value. Paths are not sensitive.
    RESOLVER_KEY_FILE: ${{ steps.resolver.outputs.file }}
  run: |
    # Split assignment: `export x=$(…)` returns the builtin's status, so a failed
    # `cat` would sail past `set -e` and hand the next step an empty credential.
    KEY="$(cat "$RESOLVER_KEY_FILE")"
    export KEY

- name: Shred it
  if: always() && steps.resolver.outputs.file != ''
  run: rm -f "${{ steps.resolver.outputs.file }}"
```

This is the shape `tadasant-internal` PR #218 landed after the leak tracked in
its issues #215 and #77 — for a key that arrives from somewhere *other* than
`secrets.*`.

`deploy-staging.yml` does not need it. Its key comes straight from
`${{ secrets.STAGING_ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON }}`, and
GitHub masks a registered secret's value anywhere in the log, including that
header — which is why the step's preflight reports only whether the credential is
*set*, exactly like the SSH key and the observability secrets beside it. The
leak-safe shape above is for a value the runner fetches or derives, which the
masker has never seen.

## Adding a secret

Zimmer's own credential cannot write, by design. A human with the admin identity
runs, for `STRAD_API_KEY` in production:

```bash
PROJECT=zimmer-secrets-prod
ID=zimmer-production-secrets-static-strad-api-key

# 1. The value itself, in Secret Manager.
printf %s '<the-secret-value>' | gcloud secrets create "$ID" \
  --project "$PROJECT" --replication-policy automatic \
  --labels managed-by=zimmer --data-file=-

# 2. The parameter that indexes it.
gcloud parametermanager parameters create "$ID" \
  --project "$PROJECT" --location global \
  --parameter-format json --labels managed-by=zimmer,secret=true

# 3. Let the PARAMETER read the secret. THIS STEP IS NOT OPTIONAL — see below.
PRINCIPAL=$(gcloud parametermanager parameters describe "$ID" \
  --project "$PROJECT" --location global \
  --format='value(policyMember.iamPolicyUidPrincipal)')
gcloud secrets add-iam-policy-binding "$ID" --project "$PROJECT" \
  --member="$PRINCIPAL" --role=roles/secretmanager.secretAccessor

# 4. The envelope version pointing one at the other.
cat > /tmp/$ID.json <<'JSON'
{"path":"/zimmer/production/secrets/static/STRAD_API_KEY","secret":true,"value":"__REF__(\"//secretmanager.googleapis.com/projects/zimmer-secrets-prod/secrets/zimmer-production-secrets-static-strad-api-key/versions/latest\")"}
JSON
gcloud parametermanager parameters versions create v1 \
  --parameter "$ID" --project "$PROJECT" --location global \
  --payload-data-from-file /tmp/$ID.json
rm -f /tmp/$ID.json
```

**Why step 3 exists, and why omitting it is so hard to diagnose.** `:render`
dereferences the `__REF__` as the **parameter's own** principal
(`policyMember.iamPolicyUidPrincipal`), *not* as the caller's credential. That
principal needs `secretmanager.secretAccessor` on the secret. Without it, every
resolution of that variable fails with `400 SECRET_REFERENCE_ERROR` — while the
Connectors store banner still reports a perfectly healthy credential, because the
banner reflects a `testIamPermissions` probe of the **resolver**, a different
principal. Green banner, nothing resolving. Grant it per secret at creation time.

You do not have to assemble the envelope by hand. **The Connectors page renders
it, with the path and id already filled in**, on any connector whose `${VAR}` is
missing — see [the Secrets Console](#the-secrets-console-and-which-project-it-administers)
below for what else that block says. A test asserts that the envelope the page
emits is the one the client reads back, so the two cannot drift.

To rotate, add a Secret Manager version — the `__REF__` already points at
`versions/latest`, so no new parameter version is needed:

```bash
printf %s '<the-new-value>' | gcloud secrets versions add "$ID" --project "$PROJECT" --data-file=-
```

Zimmer picks a rotation up within the 60-second snapshot TTL, and a newly added
name within the 10-second negative TTL. No redeploy.

## Secrets Zimmer itself depends on

Some values in this store are for Zimmer's own use, not for an MCP server:
`OPENROUTER_API_KEY`, the provider key Pi sessions run on;
`INFERENCE_GATEWAY_BASE_URL` and `INFERENCE_GATEWAY_API_KEY`, the address and key of [your own
inference gateway](/sessions/runtimes/#your-own-inference-gateway), for Pi sessions on its models, with
`INFERENCE_GATEWAY_MODEL_LIMITS` optionally overriding the limits it lists for them;
`OPENROUTER_MANAGEMENT_KEY`, the OpenRouter management key that mints [short-lived keys for
Pi](#short-lived-keys-for-pi) (store-only: Zimmer ignores a copy anywhere else);
`LIVE_OPENAI_API_KEY`, the OpenAI key behind [`/live`](/sessions/live/#the-openai-key);
`TYPESAFE_API_KEY`, the TypeSafe key behind Jev as a [decision model](/sessions/decision-models/#providers); and
`TESTFLIGHT_ASC_ISSUER_ID`, `TESTFLIGHT_ASC_KEY_ID` and `TESTFLIGHT_ASC_KEY_P8`, the App Store
Connect API key that [TestFlight crash collection](/operate/observability/#testflight-crash-reports)
reads with. Keep that one store-only: a name in `mcp_secrets` is in every session's environment.

**Zimmer does not write to its store.** No page, endpoint or MCP tool creates,
rotates, deletes or reads back a value. A human sets each of them the same way as any
other secret: in the secrets console that administers this store, or with the
`gcloud` commands in [Adding a secret](#adding-a-secret). The path is
`/zimmer/<env>/secrets/static/<NAME>`, for example
`/zimmer/production/secrets/static/OPENROUTER_API_KEY`. A new value reaches Zimmer
within the 60-second snapshot TTL, with no redeploy.

The two pages that depend on a key — the Inference page's Pi tab and `/live`'s
"OpenAI API key" panel — show what `SecretPresence.for` returns and nothing else:

- **Set** or **Not set**, and which link of the chain holds the value ("Resolves
  from"). A store that cannot be consulted reads as Not set, so the page renders
  through an outage.
- The parameter path, from `ParameterStore::Namespace.parameter_path`.
- A link to the console, when one is configured. The wording follows where the
  value came from: "Rotate or delete it" for a value in the store, "It resolves
  from ENV. To keep it in the store instead, set it" for a value from
  credentials or the environment, which the console cannot touch, and "Set it"
  for a missing one.
- With no Parameter Store link in the chain at all, no path and no link: the
  note says the variable is read from Rails encrypted credentials or the
  environment.

There is no value, no fingerprint and no last-set time on either page, because
nothing on them reads the value.

The link comes from `SecretsLocation.store_console`, which reads two variables:

| Variable | What it is |
| --- | --- |
| `ZIMMER_STORE_CONSOLE_URL` | The console that administers **Zimmer's own store**. Unset, the panel shows the path with no link and says to set this variable. There is no default, so a fresh deployment never links somebody else's console. Only an `http(s)://` address counts; anything else reads as unset. |
| `ZIMMER_STORE_CONSOLE_STORE_NAME` | Optional. What that console calls the store, for a console that fronts several. The panel names it next to the link. |

Production sets `ZIMMER_STORE_CONSOLE_URL=https://strad.tadasant.com/ui/secrets`
and `ZIMMER_STORE_CONSOLE_STORE_NAME=Zimmer production` in
`config/deploy.production.yml`'s `env.clear`. These are separate from the
`ZIMMER_SECRETS_CONSOLE_*` triple in [The Secrets Console, and which project it
administers](#the-secrets-console-and-which-project-it-administers). That triple
describes the console over strad's project and is what the Connectors page checks
before it claims a console can set a Zimmer variable. The store-console pair is
the operator saying "this is where Zimmer's own store is administered", so it
carries no project comparison.

### How the key reaches a Pi session

Worth stating, because it is the step it would be natural to assume some other
layer performs. It does not: `SessionEnvFile` writes a clone's `.env` from
`SecretsLoader.all`, which reads Rails encrypted `mcp_secrets` **only** and never
consults `SecretProviders` — so a value living in the Parameter Store does not
land in a session `.env` by that route. (And of the names it *does* read, a clone
receives only the subset its own artifacts declare — see
[What reaches a session clone's `.env`](/operate/provisioning/#what-reaches-a-session-clones-env).)

Every store-backed name reaches its consumer some other way. An MCP config's
`${VAR}` is interpolated by Zimmer before the server is launched. `GH_TOKEN` is
published into the worker's own environment by `GhTokenProvisioner`. Pi has
neither path — it reads the variable out of its own process environment — so
`PiRuntimeAdapter#apply_provider_key` resolves `OPENROUTER_API_KEY`
(`PiAuthProvider::OPENROUTER_API_KEY`) through the chain and puts it in the spawn
environment, **for Pi sessions only**. An inference key authorises spend and a
Claude Code or Codex session has no use for it, so it is not published
process-wide. A value in the clone's own `.env` still wins, like every other step
there.

A session on an `inference-gateway/*` model gets `INFERENCE_GATEWAY_BASE_URL` and
`INFERENCE_GATEWAY_API_KEY` by the same route, in place of the OpenRouter key
(`PiRuntimeAdapter#apply_inference_gateway`). There a missing value or an unreachable
store fails the spawn, and only the key, never the base URL, can come from the clone's `.env`.

`OpenaiClient` reads `LIVE_OPENAI_API_KEY` through the same chain.
`CliStatusService` reads `OPENROUTER_API_KEY` through it too, rather than bare
`ENV`, so the CLIs page answers the same question the session will.

### Short-lived keys for Pi

Off by default. When it is on, a Pi session never holds `OPENROUTER_API_KEY`. Each Pi spawn gets
an OpenRouter key minted for that spawn alone, with a spend cap and an expiry, and the key is
deleted when the turn ends.

**Turning it on takes two things.** If either is missing, Pi gets the long-lived key exactly as
before. If the flag is set but the management key cannot be read (never seeded, deleted, or the store
unreachable), every Pi spawn is also reported to the error tracker (fingerprint
`pi-session-key-not-configured`), because whoever set the flag believes the invariant holds.

1. An OpenRouter **management key** in this store as `OPENROUTER_MANAGEMENT_KEY`, i.e.
   `/zimmer/<env>/secrets/static/OPENROUTER_MANAGEMENT_KEY`. Create it in OpenRouter's settings
   under management keys. A management key can create and delete the account's keys but cannot
   call a model. `PiSessionKeys` reads it **only from the store link**. It ignores a copy in
   encrypted credentials or `ENV`, because the worker's `ENV` is inherited by every agent it spawns.
   `CliSpawnEnv` also scrubs the name from every spawn.
2. `PI_OPENROUTER_SESSION_KEYS=on` (or `on_with_fallback`) in the deploy environment.

```mermaid
sequenceDiagram
  participant A as PiRuntimeAdapter
  participant K as PiSessionKeys
  participant O as OpenRouter
  participant J as PiProviderKeyRevokeJob
  A->>K: mint_for_spawn!(session)
  K->>J: enqueue: revoke this session's earlier keys (cutoff = now)
  K->>O: POST /keys {name, limit, expires_at}
  O-->>K: key (shown once) + hash
  K->>K: PiProviderKey row (hash only)
  K-->>A: key, as OPENROUTER_API_KEY in Pi's spawn env
  Note over A: the turn runs
  A->>J: session leaves running: revoke keys minted before now
  J->>O: GET /keys/{hash} (usage), DELETE /keys/{hash}
```

- **Mint.** `PiRuntimeAdapter#apply_provider_key` calls `PiSessionKeys.mint_for_spawn!` on every
  Pi spawn: the first turn, each resume, each retry. The key is named
  `zimmer-pi-<tag>-s<session id>-<time>`, where `<tag>` is derived from this deployment's
  `secret_key_base`. That tag is how the sweep tells this deployment's keys from anyone else's on
  the same account. A provider key the clone itself supplies still wins, and nothing is minted then.
- **Revoke when the turn ends.** When a session leaves `running`, an `after_commit` enqueues
  `PiProviderKeyRevokeJob` with the transition time as a cutoff. The job reads the key's `usage`
  from OpenRouter, deletes the key, and records the spend on the row as `usage_usd`. The cutoff
  keeps the job away from a key minted for the next turn. An elicitation block is skipped: the
  process is alive and waiting on the approval, so it keeps its key.
- **Sweep.** Every 15 minutes, `PiProviderKeySweepJob` deletes keys past their 10-minute grace
  whose session is no longer live, as well as keys that have expired or whose session is gone. It
  also deletes keys at OpenRouter under this deployment's prefix that have no row at all, which
  happens when a mint's row write failed. It never touches a key under any other name. It runs while
  the feature is off too, so turning the feature off still cleans up. With nothing minted and the
  feature off, it costs one `EXISTS` query.
- **Never stored, never logged.** The row holds OpenRouter's `hash`, which identifies the key and
  is not the secret. The plaintext key exists only in the create response and in the one spawn
  environment. Transcripts redact it by shape (`sk-or-v1-…`, label `OPENROUTER_API_KEY`). Zimmer
  never stores the value, so the known-values tier cannot match it.

**Expiry policy.** One key per spawn. The expiry is long (`PI_OPENROUTER_SESSION_KEY_TTL_HOURS`,
default 24) and the spend cap is tight (`PI_OPENROUTER_SESSION_KEY_LIMIT_USD`, default 20). A turn
must never lose its credential mid-way, so the clock is not what limits a leaked key. The cap and
the revoke when the turn ends do that. The expiry is the backstop for when Zimmer is down and
cannot revoke. The trade-off: a key copied out of a running turn can spend up to the cap until the
turn ends or the expiry passes. A turn that needs more than the cap stops at OpenRouter's limit, as
a Pi quota wall. A turn that outlives the expiry fails with a 401. Raise the TTL if turns run that
long.

**When a mint fails.** OpenRouter can be down, the management key can be revoked, or the account
can be out of credit.

- `on`: the spawn fails with `Could not mint a short-lived OpenRouter key for this Pi session (…)`
  on the session's timeline. The long-lived key is not used for that turn. This is the setting that
  keeps the invariant.
- `on_with_fallback`: the turn runs on the long-lived key. Every fallback is reported to the error
  tracker (fingerprint `pi-session-key-fallback`) and written as a warning on that session's
  timeline. Use it to stay up while gaining confidence, but know that each fallback is a turn that
  broke the invariant.

**Seeing what it did.** Every minted key is a `pi_provider_keys` row: session, `key_hash`,
`limit_usd`, `expires_at`, `revoked_at`, `revoke_reason` (`superseded`, `session_at_rest`,
`session_gone`, `expired`), `usage_usd`, and `last_error` for a revoke that has not
succeeded yet. Read them at `/supervisor/pi_provider_keys`.

### Short-lived GitHub tokens for sessions

**Off by default.** Without it, a session's `git` and `gh` use a long-lived token from this store
(`GH_TOKEN`, narrowed per owner, see [above](#not-only-mcp-secrets-gh_token-and-slack)). With it on,
the backend holds a GitHub App's private key and gives each session an **installation token**
minted for it: narrowed to the session's repository, limited to the permissions below, valid for
one hour, kept fresh while the session runs, and revoked when the session comes to rest. The
private key never reaches an agent process.

**Turning it on** takes three things. If the App id is unset or the key is not in the store,
sessions keep the long-lived token, and each spawn is reported to the error tracker (fingerprint
`github-app-session-token-not-configured`) so the operator who set the switch is told. A store that
cannot be *read* is not that case: it is a failed mint, handled as below.

1. A GitHub App, installed on every owner whose repositories sessions work in.
2. Its private key (the PEM GitHub generates) in this store as `ZIMMER_GITHUB_APP_PRIVATE_KEY`,
   path `/zimmer/<env>/secrets/static/ZIMMER_GITHUB_APP_PRIVATE_KEY`. It is read **from the
   Parameter Store link only**: a copy in encrypted credentials or the environment is ignored,
   because the worker's environment is inherited by agents. The name is also in
   `CliSpawnEnv::SCRUBBED_SECRET_ENV_VARS`.
3. Deploy settings (not secrets): `ZIMMER_GITHUB_APP_ID` (the App's numeric id) and
   `ZIMMER_GITHUB_APP_SESSION_TOKENS=on` or `on_with_fallback`.

**Where the settings come from.** Rails reads them from the container's environment only.
`config/deploy.production.yml` and `config/deploy.staging.yml` render each of
`ZIMMER_GITHUB_APP_SESSION_TOKENS`, `ZIMMER_GITHUB_APP_ID`, `ZIMMER_GITHUB_APP_SLUG`,
`ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE`, `ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS`,
`ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS` and `ZIMMER_GITHUB_APP_SESSION_DEPENDABOT_ALERTS_ROOTS` from the
deploy environment into the environment web and the worker share, and only when it is set. A
deployment that sets none of them renders exactly what it did before they existed, which is off.
The private key is never one of them. On staging, the `Deploy staging` workflow's
`github_app_session_tokens` input sets the mode, and the repository variables
`STAGING_GITHUB_APP_ID`, `STAGING_GITHUB_APP_SLUG`, `STAGING_GITHUB_APP_REPOSITORY_SCOPE`,
`STAGING_GITHUB_APP_INSTALLATION_SCOPE_ROOTS`, `STAGING_GITHUB_APP_EXTRA_OWNERS` and
`STAGING_GITHUB_APP_DEPENDABOT_ALERTS_ROOTS` set the rest.

**Agents' PRs and comments are then authored by the App's bot**, `<slug>[bot]`, not by a person.
Two things in Zimmer depend on knowing that name, and they need to be ready before the switch goes on:

- `ZIMMER_GITHUB_APP_SLUG` set to the App's slug. Without it the PR comment poller treats the bot as
  an outsider and withholds its comment bodies from sessions' thread context. Whether it is set or
  not, the bot never wakes a session; see
  [What the PR comment poller acts on](/operate/background-jobs/#the-allowlist-covers-quoted-context-too-not-just-the-trigger).
- `.github/workflows/pr-auto-close.yml` [closes outsiders' PRs](/operate/deploying/#outside-pull-requests-are-closed).
  A PR from a branch of the repository is never one of them. A bot that opens a PR from a fork looks like
  an outsider to GitHub, so the workflow exempts `tadasant-zimmer-agent[bot]` by name. Further agent App bots go in the
  `AGENT_APP_BOT_LOGINS` repository variable, a JSON array of exact logins such as
  `["second-agent[bot]"]`; each is matched as a whole login. A value that is not a JSON array of
  logins stops the workflow before it closes anything. A deployment whose default App has a
  different slug, working in a repository that carries this workflow, has to change that login.

No installation id is configured: the backend looks it up per repository
(`GET /repos/{owner}/{repo}/installation`), so one App installed on several owners just works.

**More than one App.** An owner can have a GitHub App of its own instead of an installation of the
default App, for example an organization that owns and controls its own App. It is configured with
the owner-suffixed names the per-owner token map uses (the owner upper-cased, `-` folded to `_`):

| Name | Where | Value |
| --- | --- | --- |
| `ZIMMER_GITHUB_APP_ID__<OWNER>` | deploy setting | that App's numeric id |
| `ZIMMER_GITHUB_APP_SLUG__<OWNER>` | deploy setting | that App's slug, for its bot login |
| `ZIMMER_GITHUB_APP_PRIVATE_KEY__<OWNER>` | this store only, `/zimmer/<env>/secrets/static/` | that App's PEM private key |

Every token for that owner is minted, refreshed and revoked with that owner's App: a session whose
clone belongs to it, and that owner as an entry in `ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS`. Every
other owner uses the default App, so a deployment that sets none of these behaves exactly as
before. A per-owner App works with no default App configured. If the id is set but the key is not
in the store, minting for that owner fails, naming the missing key. It never falls back to the
default App, which is a different App with different installations. While it cannot be built, the
refresh job leaves that owner's tokens to expire (one warning per run), and revoking still works,
since a revoke authenticates as the token itself. Like the default key, a
per-owner key is ignored in ENV and cleared from every agent environment
(`CliSpawnEnv::SCRUBBED_SECRET_ENV_PREFIXES`). Each per-owner App's bot,
`<ZIMMER_GITHUB_APP_SLUG__<OWNER>>[bot]`, is recognised by the PR comment poller alongside the
default App's. Give each App the same [permissions](#short-lived-github-tokens-for-sessions).

**How far a token reaches.** By default (`repository` scope) a session's own token reaches the
repository the session was created against and no other. Two settings widen it to `installation`
scope, which is every repository of that owner the App is installed on:

| Setting | Value | Who gets `installation` scope |
| --- | --- | --- |
| `ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS` | comma-separated `agent_root` or `agent_root:owner` entries | sessions of the named agent roots; with `:owner`, only when the session's repository belongs to that owner |
| `ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE=installation` | one value | every session |

Use the first for the few roots whose job is to act across repositories, such as a merge gate cloned
from one repository that merges and labels PRs in several others. Nothing else gives those roots
access while the default stays narrow: their own mint succeeds, so `on_with_fallback` never falls
back, and `ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS` skips a session's own owner. Prefer
`agent_root:owner`, since a caller may start a root against a repository other than its own
(`start_session` with both `agent_root` and `git_root`). `agent_root` is the root's catalog name, as
the session records it. An entry that matches nothing, a typo included, leaves the scope narrow.

A call about a sibling repository the token does not cover fails at GitHub, and `git` and `gh` print a
line naming that repository and the setting.

*A session cannot widen its own token.* The decision reads the operator's setting and two values
recorded on the session's row when it was created, its agent root and its repository. No API or MCP
tool changes either afterwards, and the `/supervisor` edit form offers neither. The clone's remotes, working directory, `custom_metadata` and
`config` are never read, so pointing `origin` at another repository does not change what the next
turn's token covers. Resuming, unarchiving and a trigger that reuses a session keep the row, and so
the scope. A fork records no agent root, so a fork of a wide root's session is narrow.
A session that holds an API key able to start sessions can start one *on* a listed root. That is
already true of everything else a root carries, such as its MCP servers, and `allowed_agent_roots` on
the connection is what limits it. The web UI's new-session form can too, so on a deployment without
[web sign-in](/auth/overview/) any session that can reach the web UI can start one.

The same limit as for every credential here applies: without `ZIMMER_SESSION_UID`, sessions share one uid, and
a narrow session can read a wide one's credential file from disk. Per-session uids are what make the
difference between the two scopes a boundary rather than a default.

Taking a root off the list takes effect within ten minutes for running sessions: the refresh job
replaces the current wide token with a narrow one, then revokes the wide one. A wide token that an earlier
refresh had already replaced cannot be revoked, because only its fingerprint is kept, so a process
still holding one from its spawn can use it until it expires, at most 25 minutes later. A root added to the list reaches a running
session at its next refresh or turn. The repository line above is worked out at spawn, so it can lag a
change that reaches a running session.

**The permissions a session's token gets** (`GithubAppSessionTokens::SESSION_PERMISSIONS`). The App
must be granted at least these, or GitHub refuses every mint:

| Permission | Level | For |
| --- | --- | --- |
| Contents | write | push branches, create releases |
| Pull requests | write | open, edit, comment on and label PRs |
| Issues | write | file, comment on and label issues |
| Workflows | write | push changes under `.github/workflows` |
| Actions | write | read runs and logs, `gh run rerun`, `gh workflow run` |
| Checks | read | `gh pr checks` |
| Commit statuses | read | `gh pr checks` |
| Metadata | read | required by every App |

One more permission is optional, and only the sessions an operator names get it: see
[Dependabot alerts for named roots](#dependabot-alerts-for-named-roots).

**Other owners.** A token is minted from one owner's installation, so it cannot write to a
repository of another owner. Some sessions need to. A gate or maintenance root cloned from one
owner labels, comments on or merges PRs in another owner's repositories. A fork root pushes to its
fork and opens the PR upstream. For those, `ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS` lists the
further owners a session also gets a token for. It is comma-separated, and each entry is `owner`
(every session) or `agent_root:owner` (that root's sessions only):

```
ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS=gate-root:upstream-org,fork-root:upstream-org
```

Each further owner's token is minted at spawn alongside the session's own, with the same
permissions ([Dependabot alerts](#dependabot-alerts-for-named-roots) aside, which are decided per owner). It covers every repository the App's installation on that owner covers, because no
single repository is known, so an entry is a deliberate widening. It is refreshed and revoked like
the session's own and recorded as a row whose repository is `owner/*` and whose scope is `installation`. Taking an owner out of the
list takes effect within ten minutes for running sessions: the refresh job revokes that owner's
token instead of re-minting it. The owner is looked up with
`GET /orgs/{owner}/installation`, then `GET /users/{owner}/installation`.

The list is the operator's, never derived from the clone. A session can add a git remote for any
repository, and its credential must not widen because it did.

An entry whose owner has no installation of the App gets no token. The spawn goes on, even in mode
`on`, which fails a spawn only for the session's own owner. The session's timeline gets a warning
naming the owner, and every `git` or `gh` call about that owner prints a line naming it. There is
deliberately no fallback to the long-lived map for a further owner: a fine-grained token in the
session's environment for each further owner is what the long-lived path already gives, and
mixing the two would hide which one a call used. Install the App on that owner instead. The one
exception is a clone whose own env file sets `GH_TOKEN__<OWNER>`, which wins for that owner, as it
does everywhere.

**How the token reaches the session.** It is the session's `GH_TOKEN`, with the same routing
variables around it as the long-lived token (`ZIMMER_GITHUB_DEFAULT_OWNER` pinned to the session's
owner, every `GH_TOKEN__*` unset, `GH_CONFIG_DIR` at a directory with no login). It is also written
to a per-session file outside the clone (`~/.zimmer/github-app-credentials/<session id>/token`,
mode 0600), named by `ZIMMER_GITHUB_APP_CREDENTIAL_FILE`. `GithubAppSessionTokenRefreshJob` rewrites
that file before the hour is up. `bin/zimmer-git-credential` (git) and `bin/zimmer-gh`, installed as
`/usr/local/bin/gh` ahead of `/usr/bin/gh`, read the file on every call, so a turn of any length
stays authenticated. Without the variable, `bin/zimmer-gh` runs the real `gh` with its environment
untouched.

Both pick the token by the owner a call is about. For `git`, that is the owner in the URL. For
`gh`, it is the owner named by `-R`/`--repo`, a `https://github.com/<owner>/...` argument that is
not a flag's value, `gh repo clone <owner>/...`, a `gh api` path that starts `repos/<owner>/`, or
`GH_REPO`, in that order. A call about another repository of the session's own owner, under a
`repository`-scope token, also runs, after a line naming that repository. A call about an owner the session holds nothing for runs on the session's
own token, after a line naming the owner. A further owner's token is the file
`owner-<owner>` beside the session's own. A `gh` call that names no repository is about the clone
and gets the session's own token. So a cross-owner `gh` call has to name its repository; `gh`'s own
remote resolution in a fork (which prefers an `upstream` remote) is not followed.

**Isolated sessions** (`ZIMMER_SESSION_UID`). The credential directory is a per-session directory
like the clone: `SessionUid::Lockdown` leaves `~/.zimmer/github-app-credentials` traverse-only (0711),
`SessionUid::Sandbox` hands the session's own directory to its uid before every spawn, and every
rewrite after that is chowned to the same uid before it replaces the old file
(`GithubAppCredentialFile`). The file is 0600 and its directory 0700, both owned by the session's
uid, so no other session's uid can read or list them. Because the session owns the directory, the
app treats every name in it as hostile: a rewrite chowns through the open descriptor, never the
path, and a read never follows a symlink, never blocks on a FIFO and reads at most 4 KiB.

An isolated session has GitHub only through what its environment carries: an App token, or a token
from the long-lived map (`GH_TOKEN`, narrowed to its owner, with routing on). The worker's stored
`gh auth login` is a file only the app's uid can read, and it is **deliberately not shared**: it
reaches every organization the account belongs to, which is the access the uid boundary exists to
take away. So in `on_with_fallback` an isolated session whose mint failed falls back to its owner's
`GH_TOKEN` if one is seeded, and to nothing otherwise. A session left with no credential gets a
warning on its timeline saying so.

**Lifecycle.**

- **Spawn.** Every spawn mints a token, at the point the long-lived token used to be applied
  (`CliSpawnEnv#apply_github_token`), for all three runtimes. The session's previous token, whose
  process has exited, is revoked first. Every mint and revoke for one session runs under a
  Postgres advisory lock, so the credential file and the one active row always agree. A clone whose own env file sets
  `GH_TOKEN` keeps it, and nothing is minted. A session whose clone is not a github.com repository
  gets no GitHub credential at all.
- **Running.** Every 10 minutes, a live session's token with less than 25 minutes left is replaced.
  The old one is not revoked, since a process may still hold it from spawn, and it expires by itself.
  A refresh that fails is recorded on the row and reported (fingerprint
  `github-app-session-token-refresh-failed`); the next tick retries it.
- **At rest.** When a session stops being live (it leaves `running`, or leaves an approval wait),
  `GithubAppSessionTokenRevokeJob` revokes the token in the file (`DELETE /installation/token`) and
  deletes the file. An approval wait is not the end of a turn, since the process is still alive.
  The refresh job retries any revoke that failed.
- **Warm processes.** The [warm process pool](/sessions/spawning/#the-warm-router-process) stands down while the switch is
  on. A warm process boots before any session exists, so there is no session to mint for.

**A mint that fails while on.**

- `on`: the spawn fails, naming why. The long-lived token is never used.
- `on_with_fallback`: the turn runs on the long-lived token. Every fallback is reported (fingerprint
  `github-app-session-token-fallback`) and written as a warning on the session's timeline. The
  long-lived token is the one for the owner recorded on the session, wherever `origin` points.

A token GitHub minted but Zimmer could not store (its row or its credential file) is the exception: it
fails the spawn in both modes. A session with its own uid owns its credential directory, so it could
otherwise break that write to be handed the wider long-lived token.

Either way the fallback is decided at spawn only. A refresh that keeps failing mid-turn does not
switch a running session to the long-lived token: its credential file goes stale and `git` and
`gh` start failing once the hour is up.

**Seeing what it did.** Every minted token is a `github_app_session_tokens` row: session,
repository, scope, installation id, a SHA-256 fingerprint of the token (never the token),
`expires_at`, `ended_at`, `end_reason` (`superseded`, `refreshed`, `revoked_at_rest`,
`session_gone`, `expired`) and `last_error`. Read them at `/supervisor/github_app_session_tokens`,
whose list shows each token's scope. The same is logged at every mint and refresh: `[GithubAppSessionTokens]
session <id>: token for <owner>/<repo>, scope repository`.

#### Turning on session GitHub App tokens

What an operator sets, in order. Each stage is a deploy; each can be rolled back by deploying the
previous stage's settings.

**0. Off (the default).** Nothing set. Sessions use the long-lived token map, or the worker's stored
`gh auth login` when no map is seeded. Nothing breaks, and nothing changes.

**1. Prepare, still off.** No session is affected.

- Create the GitHub App with the [permissions below](#short-lived-github-tokens-for-sessions),
  install it on every owner sessions write to, and put its private key in the store as
  `ZIMMER_GITHUB_APP_PRIVATE_KEY`.
- Set `ZIMMER_GITHUB_APP_ID` and `ZIMMER_GITHUB_APP_SLUG`. The slug alone already changes one thing:
  the PR comment poller recognises the bot.
- Leave `ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE` unset (`repository`), list the roots that write
  to several repositories of their own owner in `ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS`,
  and list cross-owner roots in `ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS`. See the
  [worked example](#narrow-by-default-two-named-roots-wide).
- For an owner that brings its own App rather than installing the default one: put that App's key
  in the store as `ZIMMER_GITHUB_APP_PRIVATE_KEY__<OWNER>`, then set `ZIMMER_GITHUB_APP_ID__<OWNER>`
  and `ZIMMER_GITHUB_APP_SLUG__<OWNER>` ([More than one App](#short-lived-github-tokens-for-sessions)).
  Key first: an id without its key fails every mint for that owner. If agent PRs from that App
  land in a repository carrying `pr-auto-close.yml`, add its bot to `AGENT_APP_BOT_LOGINS`.
- Seed `GH_TOKEN` / `GH_TOKEN__<OWNER>` for any owner with no App at all, if sessions on those
  owners must keep working in stage 3 or under per-session uids.

**2. `ZIMMER_GITHUB_APP_SESSION_TOKENS=on_with_fallback`.** Every spawn mints. What breaks, and for
whom:

- A session whose own owner has no installation falls back to the long-lived token. Each fallback
  is reported (`github-app-session-token-fallback`) and put on its timeline. Without per-session
  uids it keeps working as before. With them, it works only if that owner has a seeded `GH_TOKEN`;
  the stored login is not shared.
- A session that writes to another owner's repository and is not covered by
  `ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS` now fails those writes, because its own mint succeeded,
  so there is no fallback. The `git` or `gh` error names the owner. Add the owner to the list
  (with the App installed there).
- A session that writes to another repository of its own owner, under `repository` scope, fails those
  writes for the same reason. The `git` or `gh` error names the repository. Add its root to
  `ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS`.
- A further owner without an installation is skipped with a timeline warning; writes to it fail.
- An owner with an App id of its own but no key in the store cannot mint: its sessions fall back
  (reported) and its further-owner entries are skipped.
- PRs and comments are authored by `<slug>[bot]`, the slug of whichever App minted the token: an
  owner's own App's bot for that owner's repositories. `gh api user` fails.

Watch the fallback and not-configured reports until they stop.

**3. `ZIMMER_GITHUB_APP_SESSION_TOKENS=on`.** No fallback. What breaks, and for whom:

- A session whose own owner has no installation of the App that serves it (its own App, or the
  default) fails to spawn, naming why. There is no long-lived token behind it, isolated or not.
  Install that App there first, or keep that owner's sessions out of Zimmer.
- Everything else behaves as in stage 2.

To go back, deploy the previous stage's mode. Tokens already minted are revoked at rest or expire;
the refresh job settles them with the switch off.

**What changes when it is on.** PRs, comments and labels a session makes are authored by the App's
bot account (`<app-slug>[bot]`), not the account that owns the long-lived token. Commit author and
committer still come from `ZIMMER_GIT_USER_NAME` / `ZIMMER_GIT_USER_EMAIL`. `gh api user` fails
under an installation token. See [the limitations](/limitations/#what-short-lived-github-tokens-do-not-cover).

##### Narrow by default, two named roots wide

A deployment whose sessions each work in one repository, except `merge-gate`, which merges and labels
PRs across `example-org`, and `release-root`, which tags releases there and also opens PRs in
`upstream-org`:

```
ZIMMER_GITHUB_APP_SESSION_TOKENS=on_with_fallback
ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS=merge-gate:example-org,release-root:example-org
ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS=release-root:upstream-org
```

`ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE` stays unset. With a clone of `example-org/app`:

| Session's root | Token for `example-org` | Token for `upstream-org` |
| --- | --- | --- |
| `merge-gate` | every repository the App is installed on | none |
| `release-root` | every repository the App is installed on | every repository the App is installed on |
| any other, or none | `example-org/app` only | none |

To check it after the deploy, start a session on `merge-gate` and one on any other root, and read
`/supervisor/github_app_session_tokens`: the first row's scope is `installation`, the second's is
`repository`. If `merge-gate` shows `repository`, the entry does not match the root's catalog name or
its repository's owner.

##### Dependabot alerts for named roots

By default a session's token cannot read a repository's Dependabot alerts: `GET /repos/{owner}/{repo}/dependabot/alerts`
answers `403 Resource not accessible by integration`. A root that maintains dependencies needs them.
Two steps, in either order:

1. **Grant the permission on GitHub.** In the App's settings, under **Permissions & events** →
   **Repository permissions**, set **Dependabot alerts** to **Read-only**. Then each owner the App is
   installed on accepts the new permission on its installation; until then that installation does not
   have it. Do this on every App that mints for an owner whose alerts are wanted, per-owner Apps
   included. **Dependabot secrets** is a different permission and is not needed.
2. **Name the roots.** Set `ZIMMER_GITHUB_APP_SESSION_DEPENDABOT_ALERTS_ROOTS` and deploy. It is
   comma-separated, and each entry is `agent_root` (every token its sessions get, further owners'
   included) or `agent_root:owner` (only the token for that owner):

```
ZIMMER_GITHUB_APP_SESSION_DEPENDABOT_ALERTS_ROOTS=deps-root:example-org
```

Prefer `agent_root:owner`, with one entry per owner. A caller may start a root against a repository
other than its own, and a bare `agent_root` then reads that repository's alerts too.

Those sessions' tokens then also request `vulnerability_alerts: read`. Zimmer never requests write,
so a session can list alerts and not dismiss them. Unset, no token requests it.

The setting does not change which repositories a token reaches. A root that reads alerts across
several repositories of its own owner also needs an entry in
`ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS`, and one that reads another owner's needs
`ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS`.

GitHub refuses a whole mint that names a permission the installation does not have. So Zimmer reads
the installation's granted permissions, in the lookup it makes before every mint, and leaves this one
out when it is missing. The token is minted as usual, and each process logs one warning per owner:
`ZIMMER_GITHUB_APP_SESSION_DEPENDABOT_ALERTS_ROOTS asks for Dependabot alerts on <owner>`. Once the
owner accepts, a session gets the permission at its next turn or token refresh. Taking a root off the
list works the same way: a token already minted keeps the read until it is replaced or expires, within
the hour.

## A writer identity, for the namespace migration

Everything above describes a Zimmer that **reads** the store. The one thing in
this repo that writes to it is the [namespace migration](#running-the-migration),
`parameter_store:migrate_namespace`, run from an operator's own shell. It needs a
credential that can create and delete parameter/secret pairs, and that credential
is **not** the resolver's and is **not delivered to the app**: no deploy sets
`ZIMMER_PARAMS_WRITER_SERVICE_ACCOUNT_KEY_JSON` in a Zimmer container.

### Why a second service account, and not a wider first one

The resolver's key is baked into the image and sits on the path every session's
`${VAR}` resolution takes. Granting it write turns one leaked key from "can read
every Zimmer secret" into "can rewrite every Zimmer secret", and it deletes the
property the audit above exists to assert. A separate identity keeps the audit
returning the same four permissions and confines the write blast radius to one
key, held only by whoever runs the migration.

```bash
PROJECT=zimmer-secrets-prod
WRITER=zimmer-secrets-writer

gcloud iam service-accounts create "$WRITER" \
  --project "$PROJECT" \
  --display-name "Zimmer secrets (namespace-migration writer: creates/deletes parameter+secret pairs)"

WRITER_EMAIL="${WRITER}@${PROJECT}.iam.gserviceaccount.com"

# A CUSTOM ROLE holding exactly the twelve permissions the write path calls, and
# nothing else. Every one is traced to a call site in the table below. Do not
# substitute roles/parametermanager.admin + roles/secretmanager.admin — see
# "The broad grant, and why it is not the one to make".
gcloud iam roles create zimmerSecretsWriter \
  --project "$PROJECT" \
  --title "Zimmer secrets writer" \
  --description "Exactly what ParameterStore::WriteClient calls: create, version and destroy Zimmer-managed parameter/secret pairs. Reads no value." \
  --stage GA \
  --permissions parametermanager.parameters.create,\
parametermanager.parameters.get,\
parametermanager.parameters.delete,\
parametermanager.parameterVersions.create,\
parametermanager.parameterVersions.list,\
parametermanager.parameterVersions.delete,\
secretmanager.secrets.create,\
secretmanager.secrets.get,\
secretmanager.secrets.delete,\
secretmanager.secrets.getIamPolicy,\
secretmanager.secrets.setIamPolicy,\
secretmanager.versions.add
# Re-running? `roles create` fails with ALREADY_EXISTS. Use `gcloud iam roles
# update zimmerSecretsWriter --project "$PROJECT" --permissions <same list>`.

gcloud projects add-iam-policy-binding "$PROJECT" \
  --member "serviceAccount:${WRITER_EMAIL}" \
  --role "projects/${PROJECT}/roles/zimmerSecretsWriter" --condition=None

gcloud iam service-accounts keys create writer-key.json \
  --iam-account "$WRITER_EMAIL"
# -> ZIMMER_PARAMS_WRITER_SERVICE_ACCOUNT_KEY_JSON="$(cat writer-key.json)" for the
#    migration run. Delete the file, and revoke the key, when the run is done.
```

**The role grants no verb that returns a value.** It holds neither
`parametermanager.parameterVersions.render` nor `secretmanager.versions.access`,
the two permissions that turn a name in this store into bytes. `WriteClient`
calls neither, and the
[audit above](#4-audit-it--assert-exactly-these-roles-and-nothing-more) asserts
they belong to the resolver. The writer cannot resolve this store the way Zimmer
does. The migration's verify step reads back through the resolver, not the writer.

**Treat it as a read-capable credential anyway.**
`secretmanager.secrets.setIamPolicy` is load-bearing — it is the step that lets a
parameter dereference its own secret — and a project-level holder of it can bind
itself to `roles/secretmanager.secretAccessor` on any secret here and then read
what it likes. The ids are derivable, and the bytes are all in Secret Manager. So
the honest claim for the custom role is narrower than "cannot read": reading
takes a deliberate policy mutation, which lands in the secret's own IAM policy
and in Cloud Audit Logs, instead of being a permission the credential already
sits on. A leaked writer key is at least as urgent as a leaked resolver key, and
it can also destroy things. Mint it for a migration and revoke it after.

`CliSpawnEnv` clears `ZIMMER_PARAMS_WRITER_SERVICE_ACCOUNT_KEY_JSON` from every
spawned agent session even though no deploy sets it: a process that somehow holds
it must not pass it on, because a session holding the writer key could rewrite or
delete every Zimmer secret, and grant itself the read of every one.

Staging gets its own writer if it gets one at all. A credential that may *delete*
secrets is the last one to share across environments.

### The broad grant, and why it is not the one to make

`roles/parametermanager.admin` + `roles/secretmanager.admin` at the project level
is the one-line grant, and it works. It is also the grant this same document
spends [the resolver's section](#2-the-resolver-identity-and-exactly-three-roles)
arguing against for the other identity, and the reasoning does not stop applying
because the principal changed:

- Both roles carry the **read** verbs outright. `parametermanager.admin`
  includes `parameterVersions.render`, `secretmanager.admin` includes
  `versions.access`, and between them that is every value in
  `zimmer-secrets-prod`, readable with no policy change and nothing in the audit
  log to distinguish it from ordinary use. The write path never reads a value,
  so this is power granted to a credential with no use for it.
- They carry write verbs Zimmer does not call either, `secretmanager.secrets.update`
  and `secretmanager.versions.destroy` among them, and the rest of two whole
  surfaces besides.

Use them only as a deliberate, temporary shortcut — while diagnosing a permission
problem, say — and replace them with the custom role before a live run.

### Why the binding is project-level

The migration drives `WriteClient` over **every** variable in the store
(`ParameterStore::NamespaceMigration` upserts at the canonical path and deletes at
the pre-rename one), so a binding scoped to particular parameters cannot cover it.
Two more reasons hold even for a single pair:

1. **Two of the permissions are parent-scoped by construction.**
   `parametermanager.parameters.create` and `secretmanager.secrets.create` are
   checked against the *parent* — the project, and for Parameter Manager the
   project's location, neither of which is a per-secret handle. `WriteClient#upsert`
   creates the pair, so on a first write there is no resource to have bound them to.
2. **The preflight asks the project.** `Capabilities.probe` calls
   `projects:testIamPermissions` on Cloud Resource Manager
   (`WriteClient#held_permissions`), which reports permissions held on the
   *project* — including any inherited from a folder or the organisation, but not
   ones granted on a child resource. A permission bound only to a parameter is
   invisible to it, so `can_upsert?` stays false and `MigrationTask` refuses a
   live run before anything is written.

So the resource scope stays project-wide and the *permission* set is what gets
cut — from two full admin surfaces to twelve verbs, none of which reads a value.
That is the same trade-off the resolver makes, for a
[related reason](#2-the-resolver-identity-and-exactly-three-roles): a binding set
pinned to today's resources goes stale the moment a human adds a secret.

### The permissions, and what each one is for

Twelve permissions, each traced to the call in `ParameterStore::WriteClient` that
needs it. This is the union of `ParameterStore::Capabilities::UPSERT_PERMISSIONS`
and `DELETE_PERMISSIONS`. `MigrationTask` checks them separately: a live run
refuses without `can_upsert?`, and refuses without `can_delete?` unless
`PRUNE=false`, so a role holding only the nine upsert permissions can still do the
copy-only half-step. (`Capabilities.probe` asks about fourteen, not twelve — it
adds `parameterVersions.render` and `versions.access` so a credential that holds
them can be reported.)

| Permission | Called by |
| --- | --- |
| `secretmanager.secrets.create` | `create_secret` — the secret that holds the bytes. 409 is tolerated, which is the rotation case |
| `secretmanager.versions.add` | `add_secret_version` — writing the value, and the *only* call a rotation makes, because the envelope points at `versions/latest` |
| `secretmanager.secrets.getIamPolicy` | `grant_accessor` — reading the policy so the binding is merged, not replaced |
| `secretmanager.secrets.setIamPolicy` | `grant_accessor` — **the step that fails silently if skipped** — granting the parameter's own principal `roles/secretmanager.secretAccessor` |
| `secretmanager.secrets.get` | `refuse_unmanaged!`, on delete — checking the `managed-by` label (`zimmer` or `strad`) before destroying anything |
| `secretmanager.secrets.delete` | `delete` — removing the secret |
| `parametermanager.parameters.create` | `create_parameter` — the parameter that indexes the secret |
| `parametermanager.parameters.get` | `create_parameter`, reading `policyMember.iamPolicyUidPrincipal` off an existing one; and `refuse_unmanaged!` on delete |
| `parametermanager.parameterVersions.list` | `parameter_version_ids` — deciding whether the envelope still needs writing, and enumerating versions to delete |
| `parametermanager.parameterVersions.create` | `write_envelope` — the envelope joining parameter to secret |
| `parametermanager.parameterVersions.delete` | `delete` — Parameter Manager refuses to delete a parameter that still has versions, so these go first |
| `parametermanager.parameters.delete` | `delete` — removing the parameter |

Two places where the probe and the call sites do not line up exactly. Neither
changes the role above, because it is the union of both lists, but both are worth
knowing if you ever narrow it further: `secretmanager.secrets.get` sits in
`UPSERT_PERMISSIONS` although `upsert` never issues that GET (it POSTs the create
and tolerates 409) — the call is on the delete path; and `DELETE_PERMISSIONS`
omits `secrets.get` and `parameters.get` although `refuse_unmanaged!` calls both.

No permission on Cloud Resource Manager is needed for the probe itself, but
`cloudresourcemanager.googleapis.com` must be enabled on the project — see [the
project and its APIs](#1-the-project-and-its-apis).

## The Secrets Console, and which project it administers

A Parameter Manager project can have a **Secrets Console** in front of it — a
web UI with create, reveal and rotate, behind Workspace SSO. It is a far better
thing to point a person at than the four commands above, and the Connectors page
points at one.

**One console administers exactly one GCP project, in one location, and that is
the whole subtlety.** `SecretsLocation::CONSOLE_URL`, `CONSOLE_PROJECT_ID` and
`CONSOLE_LOCATION` are stored as a triple for that reason, and the Connectors
page compares the last two against the store its resolver is actually reading
(location as well as project — a parameter is addressed by both, so the right
project in the wrong location is the same silent failure one field further down):

| Console administers | What the row says |
| --- | --- |
| the project Zimmer resolves from | "Set it in the Secrets Console" — four UI steps, no shell at all |
| a different project | the link, plus a plain statement that a value saved there **will never reach this variable**, and the envelope for creating it with the admin identity |
| nothing (no resolver configured) | the link, plus "the console holds none of Zimmer's variables right now" and the `mcp_secrets` path |

**Today the second row is the live one.** The console at
`https://strad.tadasant.com/ui/secrets` administers `strad-secrets-prod`;
Zimmer's store is `zimmer-secrets-prod`, deliberately a separate project (see
[Why a separate GCP project](#why-a-separate-gcp-project)). A value typed into
that console for a Zimmer `${VAR}` is accepted, saved, and never read — the
variable goes on reporting **Missing configuration** with nothing to explain why.
That silent failure is what the comparison exists to prevent, and it is why the
page must never flatten this to "set your secrets in the console".

All three are overridable — `ZIMMER_SECRETS_CONSOLE_URL`,
`ZIMMER_SECRETS_CONSOLE_PROJECT_ID`, `ZIMMER_SECRETS_CONSOLE_LOCATION` — so that
pointing at a Zimmer-scoped console, if one is ever stood up over
`zimmer-secrets-prod`, is configuration rather than a deploy of new copy. They are
read as **one unit**, and a partial override is ignored rather than merged: setting
the project without the URL would otherwise render the green "set it here" box
pointing at a console that administers something else, which is the exact failure
the pairing exists to prevent. The failure mode of a half-finished override is
"no console claimed", never a wrong one.

### The other credential, on a gateway-hosted server

A server Zimmer reaches through a gateway has **two** credentials in two places,
and a row for one of them says so:

- the `${VAR}` on the row — Zimmer's own bearer token for the gateway, in Zimmer's
  store;
- the credential the gateway presents upstream, under the server's own slug in the
  console's project.

The console administers the second and never the first, so fixing the one that is
easier to reach leaves the row exactly as it was. The row names both. It also
notes that the gateway's own store is a **registry rather than a delivery path**
today — the gateway still resolves its credentials at deploy time, so a value
saved there is recorded, not shipped.

"Is this server behind the gateway" is keyed on `SecretsLocation::GATEWAY_HOST`,
**not** on the console's own host, even though they are the same host today. The
console URL is overridable precisely so it can be replaced; deriving the gateway
from it would make this note silently disappear from every row that still has a
second credential the moment someone did.

## Caching and failure behaviour

Reads are cached as a **whole-namespace snapshot**, not per key: resolving the
namespace is one list plus a render per parameter, so per-key caching would turn
one page render into N listings.

- **Single flight** — concurrent readers share one refresh.
- **Stale on error, only when a value is held.** A refresh that fails while
  values are held serves the last known good ones and logs a warning. A *cold*
  failure re-raises: pretending an unreachable store is an empty one turns an
  outage into "that secret does not exist".
- **Failure backoff** — 5s, so an outage is not retried on every request.
- **A miss reloads** — a name the snapshot does not hold forces a reload in the caller's own request, at
  most every 10s, so a value just added is found. A reload renders every parameter, so do not look up a
  name on every request unless the store holds it. `AppUrl` reads the public base URL from the process
  environment first for this reason.
- **Generation counter** — an `invalidate` during an in-flight refresh discards
  that refresh's result, so a write is never masked by a read that started before
  it.

Nothing logs a secret value. Error summaries carry the exception class, and a
message only when it is a `ParameterStore::StoreError` (whose messages name a
resource and never quote a response body — on the render and access verbs, that
body *is* the secret).

## What has to change outside this repo

Staging needs two things from outside this repo's files, and they gate different
deploy paths rather than stacking. `STAGING_ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON`
in this repo's Actions secrets is what `deploy-staging.yml` needs; until it is set,
*every* staging deploy runs with the address wired and the credential blank — the
designed degraded state, and what the preflight line reports. `tadasant-internal`'s
staging cutover workflow needs its own `env:` passthrough and its own copy of the
secret; until it has them, deploys down **that** path stay degraded even after this
repo's are not.

**The Secrets Console's namespace allowlist** is the other one, and the namespace
rename gates on it. `strad/infra/strad.prod.yaml` in `tadasant-internal` pins each
store entry's `namespaces:` with `namespacesStrict: true`, and Zimmer's two entries
list only `/zimmer/production/mcp/` and `/zimmer/staging/mcp/`. Under strict, a path
outside those is refused — so until both entries list the new prefix **as well as**
the old one, the console cannot write a single new-namespace path:

```yaml
# zimmer-secrets-prod
namespaces: ["/zimmer/production/secrets/", "/zimmer/production/mcp/"]
# zimmer-secrets-staging
namespaces: ["/zimmer/staging/secrets/", "/zimmer/staging/mcp/"]
```

Both, not either: during the transition the console has to reach the old paths to
read and remove them, and the new ones to write them. That file belongs to the
`strad-production` root, not this one.

The rest live in `tadasant-internal`'s `zimmer/` root and need a human:

1. **The GitHub Actions secret, and the deploy workflow edit** —
   `PROD_ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON` (base64,
   [above](#base64-and-why-it-is-not-optional)), then naming it in **both** of the
   places `zimmer-deploy-prod.yml` lists secrets: the Kamal step's `env:` block and
   the `kamal()` wrapper's `-e` passthrough. See
   [set the secret](#set-the-secret) — the second edit is easy to miss and fails
   silently. These are the last links; the Kamal mapping and the `env.secret` /
   `env.clear` entries are all in *this* repo now.
2. `zimmer/DEPLOY.md` — a row in the "One-time secrets" table for that secret.
3. `zimmer/CREDENTIALS.md` — the four-row mechanism table at the top gains a
   fifth mechanism, and §1's "SecretsLoader reads from exactly one place" needs
   rewriting now that a chain sits in front of it.
4. **Rotation tooling** — `zimmer/scripts/prod-secrets.sh` and
   `fingerprint-mcp-secrets.rb` operate on the encrypted credentials file; a
   store-backed secret sits outside both, so the "proof it landed" story needs an
   analogue. The Connectors page is the interim answer: it reports presence per
   variable, without values.
5. **The writer key, out of the deploy wiring.** No Zimmer container receives
   `ZIMMER_PARAMS_WRITER_SERVICE_ACCOUNT_KEY_JSON` — this repo's `.kamal/secrets.*`,
   `config/deploy.*.yml` and `deploy-staging.yml` do not map it. So the GitHub
   Actions secrets `PROD_ZIMMER_PARAMS_WRITER_SERVICE_ACCOUNT_KEY_JSON` (and any
   passthrough of it in `zimmer-deploy-prod.yml`, which lives in
   `tadasant-internal`) and `STAGING_ZIMMER_PARAMS_WRITER_SERVICE_ACCOUNT_KEY_JSON`
   (in this repo) can be deleted. Once no namespace migration is pending, revoke
   the writer service account's key too; mint a fresh one for the next migration.

## When it does not resolve

| Symptom | Cause |
| --- | --- |
| `400 SECRET_REFERENCE_ERROR` on `:render` | The parameter's own principal lacks `secretmanager.secretAccessor` on the secret — step 3 of the seeding flow was skipped. The store banner will still be green; it probes the resolver, not the parameter. |
| `403` on `:render`, lists succeed | The resolver holds `parameterViewer` but not `parameterAccessor`. The banner reports this as **cannot read secret values**, naming `parameterVersions.render` — holding `secretmanager.versions.access` without it resolves nothing. |
| Banner says "could not confirm what this credential may do" | `cloudresourcemanager.googleapis.com` is not enabled on the project. |
| Every variable reads `Unresolved`, no error | The namespace is empty, or the parameters carry neither the `managed-by=zimmer` nor the `managed-by=strad` label, or their envelope `path` falls outside the namespaces the resolver reads (`/zimmer/{env}/secrets/static/`, plus `/zimmer/{env}/mcp/static/` until the migration finishes). |
| One variable reads `Unresolved`, and the banner lists it under **Held but not served** | Its envelope declares a value `encoding` this Zimmer does not implement, so the resolver refuses to serve bytes it cannot vouch for. Upgrade Zimmer, or re-seed the value through a writer that stores `base64url`. |
| A session authenticates with what looks like a valid credential and the upstream rejects it | On a Zimmer that honours `encoding`, this is not the envelope. On one that does not, a console-seeded secret resolves as its base64url text and every surface still reports success — the failure [zimmer#999](https://github.com/tadasant/zimmer/issues/999) describes. |

## Testing without GCP

`test/support/fake_parameter_store.rb` is an in-memory Parameter Manager +
Secret Manager behind the HTTP seam. It is deliberately a fake **transport**, not
a fake client: the code under test is the production
`ParameterStore::GcpClient`, so envelope decoding, the `:render` join, the
namespace fence and pagination all stay covered. `parameter_payloads` exposes
every payload ever written, which is what the "the secret never touches a
Parameter Manager payload" canary asserts against.

**No Zimmer process has yet resolved a real secret.** This deployment has no
`gcloud` and no GCP credential, so no agent here could exercise the live path.
What is proven is the chain, its precedence, the degraded-state fallback, the
cache semantics, the envelope round-trip, the help text, and — through a real
`docker run --env-file` — that a base64 credential survives Kamal's escaping into
the container while pretty-printed key JSON does not. The provisioning above is
done; the first live run happens when the GitHub Actions secret is set.
