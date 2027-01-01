---
title: Runtimes
description: The three agent harnesses a session can run on — Claude Code, Codex and Pi — what each needs, which models each offers, and where they behave differently.
---

A session runs one headless coding-agent CLI, and there are three to pick from. Which one a
session gets is the `sessions.agent_runtime` column, and the choice is per session.

| | `claude_code` | `codex` | `pi` |
| --- | --- | --- | --- |
| CLI | `claude` | `codex exec` | `pi -p` |
| Vendor | Anthropic | OpenAI | Pi coding agent (`@earendil-works/pi-coding-agent`, pinned to 0.84.4 in `Dockerfile.base`) |
| Credential | pooled OAuth subscription account | pooled OAuth subscription account | `OPENROUTER_API_KEY`, put in Pi's process environment at spawn |
| Default model | `opus` | `terra` | `openrouter/~anthropic/claude-opus-latest` |
| MCP, hooks, plugins | all three native | MCP native; no hook lifecycle for AIR to translate into | none native — all three come from [pinned Pi extensions](#pi-brings-no-mcp-hooks-or-plugins-of-its-own) |

`RuntimeRegistry::BUNDLES` is the list, and `RuntimeRegistry::LABELS` is what the UI renders
("Claude Code", "Codex", "Pi"). Registering a runtime there is what makes it selectable —
`AgentRootsConfig.available_runtimes` returns the whole registry, so any agent root can be
launched under any of the three regardless of what it declares as its own default.

For how a fourth would be added, see [Adding an agent harness](/extend/agent-harness/). This page
is about the three that ship.

## Picking one

Three places set it, most specific first:

1. The session's own `agent_runtime`, passed at creation (the new-session form's runtime selector,
   or the `agent_runtime` param on `POST /api/v1/sessions` and `start_session`).
2. The agent root's `default_runtime` in `roots.json`.
3. Settings → **Default runtime**, which is `AppSetting#default_runtime`.

Below all three is the database column default, `claude_code`.

Every spawn surface honors the chain in full, through one implementation:
`Sessions::ResolveSpawnDefaults` runs on every `POST /api/v1/sessions`, every MCP `start_session`,
every new-session form submit, and every `Session.create_from_agent_root!` (the quick prompt, the
chat bubble, triggers), whether or not an `agent_root` was named. With no root there is simply no
root tier and the chain falls through to Settings → Default runtime. Until
[#265](https://github.com/tadasant/zimmer/issues/265) that was true of REST only — the MCP tool could
not spawn without an `agent_root` at all — and until [#454](https://github.com/tadasant/zimmer/issues/454)
the form and `create_from_agent_root!` carried their own copies, which is why all four now share the
code.

## Models

`ModelCatalog` is the authoritative per-runtime list, and it is what the new-session form, the
Quick Router's **Advanced** accordion, the detail-page model editor, the Settings defaults, the REST
API and `start_session` all validate against. It has two parts: the built-in models in `ModelCatalog::MODELS`, which ship with Zimmer,
and the models an operator added while it runs, which follow them. The built-in models are:

| Runtime | Model ids |
| --- | --- |
| `claude_code` | `opus` (default), `sonnet`, `haiku`, `fable` |
| `codex` | `terra` (default), `sol`, `luna` |
| `pi` | `openrouter/~anthropic/claude-opus-latest` (default), `…/~anthropic/claude-sonnet-latest`, `…/~anthropic/claude-haiku-latest`, `…/~anthropic/claude-fable-latest`, `…/~openai/gpt-mini-latest`, `…/~google/gemini-pro-latest`, `…/~google/gemini-flash-latest`, `…/~x-ai/grok-latest`, `…/~moonshotai/kimi-latest`, `…/~z-ai/glm-latest` |

**No built-in id names a version, on any runtime.** Each one follows the newest model in its
family, so a model release reaches sessions without a Zimmer change. How each runtime gets there
differs:

- **Claude Code** — the CLI's own aliases. `opus` is whatever Opus the CLI resolves it to.
- **Codex** — the CLI has no alias of its own; `-m` takes a concrete slug. So the ids are OpenAI's
  model families — `sol` (frontier), `terra` (balanced), `luna` (fast) — and `CodexModelResolver`
  turns one into the newest `gpt-<version>-<family>` slug the installed CLI lists, at every launch
  and every resume. It reads `codex debug models`, the list the CLI refreshes from OpenAI with the
  login's credentials, and falls back to the list bundled with the binary only when the live one
  cannot be read. The live list is filtered to what the login's plan may run, and it is the one
  that is right about it: a ChatGPT login that is not offered Sol has no `gpt-5.6-sol` in it, and
  the API refuses that slug with `model_not_found`. A slug the CLI marks as upgraded away never
  wins. When the family is not on the list, `-m` is left off and the session runs on the CLI's own
  default rather than failing; the worker log records what each family launched as.
- **Pi** — OpenRouter's floating `~<vendor>/<family>-latest` aliases, passed to `--model`
  verbatim. The list is the families that are both in OpenRouter's live listing and in the model
  catalog bundled with the pinned Pi, so none 404s and Pi knows each one's limits. OpenRouter's GPT
  tier aliases (`~openai/gpt-terra-latest` and friends) are live but not yet in Pi 0.84.4's
  catalog, so they are not offered.

`ModelCatalogTest` fails on a version number in a Codex or Pi built-in id. A model that has to stay
pinned is an [added model](#adding-a-model-without-a-deploy), which every runtime passes through
verbatim.

**Ids the built-ins used to pin still work.** `ModelCatalog::LEGACY_MODEL_ALIASES` maps each to
the built-in that replaced it — `gpt-5.6-terra` → `terra`, `gpt-5.4-mini` → `luna`,
`openrouter/anthropic/claude-opus-4.6` → `openrouter/~anthropic/claude-opus-latest`. A legacy id
validates everywhere but is offered in no picker; the Settings default, a root's declared
`default_model`, a model named at spawn and a model change are stored as the replacement, a Codex legacy id launches as its
family's newest model, and a one-time post-deploy task moved the Settings default and every open
Codex and Pi session onto the replacements. The few with no replacement — `openrouter/openai/gpt-5.4`
and Pi's direct `anthropic/*` and `openai/*` ids — stay valid and run as pinned.

**Pi's ids are provider-qualified, and the other two runtimes' are not.** `pi --model` takes a
bare id or a `provider/id` pattern, so the catalog stores the qualified form and
`PiRuntimeAdapter` passes it through verbatim — no separate `--provider` flag. OpenRouter is
itself a provider, so its ids carry the vendor after it as well:
`openrouter/~anthropic/claude-opus-latest` is three segments, not two.

All three runtimes have a refresh discipline written into `ModelCatalog`, and Pi's has a
trap in it: `pi --list-models` only prints providers whose credential currently resolves, so
running it without `OPENROUTER_API_KEY` set silently omits every `openrouter` row and makes the
catalog look far smaller than it is.

`requires_oauth` marks the Codex models that only work with a ChatGPT login. No Claude Code or Pi
model sets it true.

`effort_levels` and `default_effort` are the reasoning-effort levels a session on that model may set
in `config.effort` (passed to Claude Code as `--effort`) and the level it runs at when it sets none.
Only `opus`, `sonnet` and `fable` carry them — all five levels, defaulting to `medium`, `medium` and
`high`. `haiku`, every Codex and Pi model, and any added model carry none, so an effort on them is
refused. They are a copy of the model table in Claude Code CLI 2.1.289, which updates itself daily,
so they are re-checked whenever a new model lands behind an alias. See
[What gets spawned](/sessions/spawning/#what-gets-spawned).

`messages_api_id` is the model's id on Anthropic's `POST /v1/messages`, and only `haiku` sets it
(`claude-haiku-4-5`). The quota probe is the one caller that hits that endpoint directly
(`QuotaCheckService::PROBE_MODEL`, via `ModelCatalog.messages_api_id_for`; see
[Agent harness credentials](/auth/harness/)). The endpoint answers the bare CLI alias `haiku` with a
400, so the CLI id cannot double as the API id. The field holds the endpoint's floating alias, never a
dated snapshot.

In the app's Ruby, the catalog is the only place a versioned Claude model id is written.
`ModelCatalogTest` fails on a dated snapshot anywhere in the catalog, on a `claude_code` id that
`ClaudeModelConfigurationAudit` would call a version pin, and on a Claude model version inside any
string, symbol or backtick literal under `app/`, `config/` or `lib/` outside `model_catalog.rb`,
including one embedded in a tool description or a command line. So a model id added somewhere else
fails CI until it moves here or is looked up from here. Comments, ERB, YAML and JavaScript are not
scanned.

### Adding a model without a deploy

**Settings → Models** (`/settings/models`) adds a model to a runtime's catalog, and so do
`POST /api/v1/model_catalog_entries` ([REST](/extend/rest-api/#models)) and the `manage_models` MCP
tool. All three write through `ModelCatalogEntry.add`, and the model is offered everywhere the
built-in ones are from the next request on. Adding a runtime is a `MODELS` entry and a deploy.

Adding a model installs nothing. The CLI already in the image has to run it, and Pi's and Codex's
pinned CLIs only know the models their release bundled. So `add` checks what it can before it saves:

- **The id's shape.** No whitespace and nothing that starts like a flag. No dated snapshot on any
  runtime. No Claude version pin in the `claude_code` catalog, which is the same rule
  `ClaudeModelConfigurationAudit` applies, since the bare aliases already follow new releases.
  Pi ids must be `provider/…`. An id that is already built in is refused.
- **Whether the installed CLI lists the id** (`ModelCatalogCliCheck`). Codex answers from
  `codex debug models --bundled` and Pi from `pi --offline --list-models`, both offline and without refreshing their lists. Pi only lists a
  provider whose key resolves, so the check sets a placeholder key for the provider in the id. The
  network is never called, so the placeholder never leaves the box. Claude Code has no list, so its
  ids are saved unchecked against the CLI. An id on [your own inference
  gateway](#your-own-inference-gateway) is looked up in the gateway's own list instead. Those models
  are offered without being added, so you would only add one the gateway does not list.
- **Whether Pi knows the provider.** When Pi lists nothing for the provider in the id, the check asks
  `pi auth check --provider <name>`. If Pi has no such provider, the id is refused and the message
  gives the forms that work: `gh/some-model` should be `inference-gateway/gh/some-model` when it is on
  your own gateway. A provider Pi knows but has no credentials for is saved unchecked.

Every call has a timeout, and they add up to 23s, because they run inside the request that adds the model.

**An id the CLI does not list is refused unless the caller says to add it anyway**
(`allow_unlisted`). That is a warning, not proof the model is broken. Codex sends an unlisted slug to
OpenAI, and Pi uses it as a custom model id when it knows the provider, so the provider accepts or
refuses it on the session's first turn. A Pi id whose provider Pi does not know almost always stops
the session before its first turn, and [the session says so](/sessions/spawning/#a-model-pi-does-not-know).
Adding a model released after the CLI in the image is exactly that case. The check's
answer is stored on the row (`cli_listed`, `cli_version`, `cli_note`) and shown beside the model on
Settings → Models, in `manage_models list`, in `get_configs` and in `GET /api/v1/configs`. A CLI
that is missing or prints something unreadable leaves the model unchecked rather than blocking it.

An added model never becomes a runtime's fallback default and never supplies `messages_api_id`.
Both are read into constants at boot and stay in `MODELS`. To make an added model the default for
new sessions, pick it under Session Defaults on the Settings page.

Removing an added model stops new sessions picking it, unless your inference gateway lists it too. A
session already on it keeps it. Removal is refused while the Settings page's session default names the
model, because `AppSetting` re-validates it on every save. If a later deploy makes an added id built-in,
the built-in entry wins and Settings → Models lists the redundant row for removal.

### Choosing a harness and a model on the Quick Router

Every Quick Router surface has an **Advanced** accordion, collapsed by default, holding a
**Harness** picker, a **Model** picker and the **Run as spot** checkbox. One partial
(`app/views/sessions/_quick_router_advanced.html.erb`) renders all three copies, so they cannot
drift:

| Surface | Where |
| --- | --- |
| The dashboard's inline prompt row, at `md:` and wider | Under the attach buttons |
| The dashboard's full-screen prompt overlay, on phones | Above **Submit** |
| The chat-bubble panel (Cmd/Ctrl+K), on every page | Under the prompt, above **Submit** / **Submit & Open** |

**Harness** offers every runtime `RuntimeRegistry` has registered — Claude Code, Codex, Pi — and is
the per-session `agent_runtime` override, the same one `start_session` takes. **Model** offers the
models that harness accepts. A model id belongs to exactly one runtime's catalog, so picking a
harness rebuilds the model list from that runtime's models and drops whatever was selected;
`quick_router_advanced_controller.js` does that client-side, and `QuickRouterOptions` validates the
pair again server-side whatever the client posted.

Both pickers lead with a blank option that **names** the fallback rather than selecting it —
`Default (Claude Code)`, `Default (opus)`. Leaving them there posts nothing, so
`Sessions::ResolveSpawnDefaults` resolves both at create time: the router agent root's
`default_runtime` and `default_model`, then Settings → **Default runtime** / **Default model**, then
the runtime's catalog default, stamped into `agent_runtime` and `config["model"]` exactly as for a
trigger fire. The form never posts that default itself: a tab left open across a Settings change or
a `roots.json` edit would otherwise submit yesterday's default as if someone had chosen it, and the
resolution would live in two places. Picking a harness whose catalog does not hold the root's
declared model is fine — `ResolveSpawnDefaults` self-heals to that runtime's own default.

**What happens to a value neither picker could have produced differs by surface, and the difference
is the surface rather than the policy.** `quick_prompt` (the two dashboard forms) ignores the value, falls back to the default and says so —
in the toast that follows the new session, or in the flash on the session's page for a browser
without the script — because a start that has already happened is better than a refusal over a
stale list. That can happen honestly: an operator removes
an added model, or a runtime leaves the registry, between the page rendering and the click.
`chat_bubble` loses nothing on a rejection — its panel stays open with the draft in the textarea —
so it answers `422` with the reason and the panel shows it.

All three choices are per submission, not sticky preferences: a start from the board's prompt box
(desktop or phone), closing the phone overlay, or closing the chat bubble resets both pickers and the
checkbox and re-collapses the accordion.

## Credentials

Claude Code and Codex share a shape: `ClaudeAccount` rows, one marked current per runtime, tokens
written to a host-global file, and rotation when one hits a quota wall. That is
[Agent harness credentials](/auth/harness/).

**Pi is not in that pool, and nothing about it rotates.** Pi resolves a provider credential per
request from its own process environment, so `PiAuthProvider` pools nothing and every one of its
pooling methods is a documented no-op — `#accounts` returns an always-empty relation rather than `nil`
precisely because callers chain `.available.exists?` onto it. There is no Pi identity to mark
current, nothing to refresh, and no Pi entry in `RuntimeAuthProvider::RUNTIMES` (the constant that
drives the token-refresh sweep and the auth warm-up fan-out).

The key is `OPENROUTER_API_KEY`, set in the Parameter Store through the secrets console the
Inference page's Pi tab links (Zimmer does not write it; see [Secrets Zimmer itself depends
on](/operate/secrets-parameter-store/#secrets-zimmer-itself-depends-on)). The tab shows whether it is
set, which link of the chain holds it, and its path. See [How the key reaches a Pi
session](/operate/secrets-parameter-store/#how-the-key-reaches-a-pi-session). It reaches the
process through `PiRuntimeAdapter#apply_provider_key` rather than through the session `.env`
writer, because that writer reads Rails-encrypted `mcp_secrets` only and never consults
`SecretProviders`. A value already in the clone's `.env` wins, and a store Zimmer cannot reach is
logged rather than fatal: the session spawns and Pi reports its own `not_ready`.

`CliStatusService` is the observable answer to "can a Pi session run" — it shells
`pi auth check --provider openrouter`, which prints `ready` and exits 0 when the key resolves.
It is served by `GET /api/v1/clis/status` and `get_system_health(include_cli_status: true)`, so a session
can learn whether the key is set without any surface being able to tell it what the key is.

### Your own inference gateway

Pi can also run on a private OpenAI-compatible service that answers chat completions. Nothing about
it is on until you set it up:

1. Put `INFERENCE_GATEWAY_BASE_URL` (the address, including `/v1`) and `INFERENCE_GATEWAY_API_KEY` in
   the Parameter Store, [where `OPENROUTER_API_KEY` is
   kept](/operate/secrets-parameter-store/#secrets-zimmer-itself-depends-on). Zimmer reads them within a
   minute, with no deploy.
2. Wait up to 15 minutes, or press **Refresh now** under Inference gateway on **Settings → Models**.
   Every model the gateway lists is then offered for Pi, as `inference-gateway/<id>`. `<id>` is the
   gateway's own name for the model, and may contain slashes: `inference-gateway/vendor/model`
   asks the gateway for `vendor/model`.
3. Start a Pi session on one of them.

`PiRuntimeAdapter` loads `lib/pi/inference_gateway.mjs` with `-e` for those sessions only. It is a Pi
extension that registers the `inference-gateway` provider with the one model the session runs, so no
`models.json` is written. The session gets the base URL and the key, and does not get
`OPENROUTER_API_KEY`. Every other session spawns exactly as it does without a gateway.

If either setting is missing, the spawn fails and the session's log names the setting. A key in the
clone's own `.env` wins over the store's, and a base URL there is ignored. That does not protect the key
from a hostile repository: Pi runs the extensions in a clone's `.pi/extensions`, and one can read the
key or send it elsewhere.

#### The gateway's model list

`RefreshInferenceGatewayModelsJob` asks the gateway for `GET <base URL>/models` every 15 minutes and
stores the answer in one row, `InferenceGatewayModelList`. Everything that offers models reads that
row, and nothing but a refresh calls the gateway. A gateway that is slow or down therefore never
holds up a page or a session start.

- **Models follow the gateway.** One it starts serving appears after the next refresh, and one it stops
  serving goes away. A session already on a model that went away keeps it. If it was the default on the
  Settings page, the page says so and new sessions use Pi's own default until you pick another or the
  model returns.
- **A failed refresh keeps the last list.** That covers a gateway that is unreachable, takes more than
  20 seconds in all, redirects, answers with an error or something that is not a model list, or
  lists nothing Zimmer can use. The reason is shown with the list.
- **Removing either setting empties the list.** No session could start on those models.
- **A model you added by hand stays.** When the gateway lists it too, it is shown once, as the added one.
- **Everything listed is offered,** including models that are not for chat, such as embeddings. An id
  Zimmer cannot pass to Pi, longer than 100 characters with its prefix, or ending like a Pi thinking
  level (`:high`) is left out and counted. So is anything past the first 2,000 models.

Settings → Models shows the list, when it was read and what went wrong if it could not be. So do
`GET /api/v1/inference_gateway_models` ([REST](/extend/rest-api/#inference-gateway-models)) and
`manage_models` (`list`, and `refresh_gateway` to read it again). A model picker with more than 25
models has a box to filter it.

#### Model limits

Pi needs to know how much context a model takes. Zimmer uses what the gateway's list says:
`context_length` (or `max_input_tokens`, when that is smaller), `max_output_tokens`, and whether
`input_modalities` has `image` or `capabilities.vision` is true. For anything the list leaves out, it
tells Pi 128,000 tokens of context, 16,384 of output and text only. Those are cautious defaults, not the
model's real limits: a model with a larger context works, but Pi compacts its session early.

To override what a model gets, put `INFERENCE_GATEWAY_MODEL_LIMITS` in the Parameter Store beside the
other two. It is JSON, keyed by the gateway's own model id:

```json
{
  "vendor/model": { "context": 1000000, "output": 64000, "images": true },
  "vendor/other": { "context": 256000 }
}
```

A field you leave out keeps the gateway's value or the default, and an output you did not set never
exceeds `context`. `context` is what Pi compacts to fit, so if the gateway caps
the prompt lower than the whole window, use the prompt's cap. An entry Zimmer cannot use fails the
spawn, and the session's log says so. Every turn reads the setting again, so an edit applies from a
session's next turn.
See [the limits that remain](/limitations/#a-pi-session-on-your-own-inference-gateway-can-run-on-assumed-model-limits).

## What differs at spawn

| | Claude Code | Codex | Pi |
| --- | --- | --- | --- |
| Session id | Zimmer generates it, `--session-id` | Codex mints its own; Zimmer reads it off `codex exec --json` | Zimmer's id **is** Pi's id, `--session-id` (it creates the session when missing) |
| MCP config | `--mcp-config <path>` | `~/.codex/config.toml` (no flag) | `--mcp-config <wd>/pi_mcp_config.json`, read by the `pi-mcp-adapter` extension |
| System prompt | `--append-system-prompt-file` | written into `AGENTS.md` below a marker | `--append-system-prompt <file>` |
| Resume | `--resume UUID` | `codex exec resume UUID` | re-run with the same `--session-id` — no resume subcommand |
| Transcript | `~/.claude/projects/…/*.jsonl` | `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl{,.zst}` | `<clone>/.pi/sessions/*.jsonl` |
| Config dir | `~/.claude` | `CODEX_HOME` (`~/.codex`) | `PI_CODING_AGENT_DIR` (`~/.pi/agent`) |
| Stderr log | `claude_stderr.log` | `codex_stderr.log` | `pi_stderr.log` |

Pi's system prompt goes through a file because the orchestrator prompt runs to many kilobytes and
Linux caps a single argv entry at 128 KiB; passing it inline would fail the spawn with `E2BIG`
instead of running. It is rewritten on every spawn so a resumed turn never appends a stale prompt.

Pi also reads `AGENTS.md` and `CLAUDE.md` from the working directory on its own, which is why
`PiRuntimePromptContribution#delivered_via_file?` is `false`: writing the orchestrator prompt into
a project file *as well* would put it in the model's context twice.

Two flags on the Pi command line have no analogue on the other two. `--approve` trusts
project-local files for the run — without it Pi treats the `.pi/skills/` Zimmer
just wrote as untrusted third-party content and, having no TTY in `-p` mode to ask about them,
silently ignores everything. `-e <path>` loads each Pi extension, once per extension.

## Pi brings no MCP, hooks or plugins of its own

Pi ships a skills mechanism and stops there. Everything else arrives as a Pi extension, installed
into `/opt/pi-extensions` at image-build time and passed explicitly with `pi -e`. The versions are in
`config/pi-extensions/package.json`, which `PiExtensions` reads. Its lockfile pins everything they
depend on:

| Extension | What it supplies |
| --- | --- |
| `pi-mcp-adapter` | MCP servers, read from the `pi_mcp_config.json` Zimmer writes |
| `@tadasant/pi-hooks` | AIR lifecycle hooks |
| `@tadasant/pi-plugins` | AIR plugins — a manifest's skills, hooks and MCP servers |

`PiExtensions` is the registry, and both `@tadasant` packages live in
[`tadasant/pi-extensions`](https://github.com/tadasant/pi-extensions). The `0.2.0` floor is not
cosmetic: below it a portable AIR hook loads, matches, spawns, and has everything it wrote thrown
away, with logs indistinguishable from a hook that worked.

CI has no `pi`, so run the live tests before changing any version there:

```sh
npm ci --prefix <dir>   # with config/pi-extensions/package*.json copied into <dir>
PI_E2E=1 PI_EXTENSIONS_DIR=<dir> bin/rails test \
  test/integration/pi_mcp_live_test.rb test/integration/pi_hooks_and_plugins_live_test.rb \
  test/integration/pi_inference_gateway_live_test.rb
```

Two consequences follow for the reader rather than the implementer.

**MCP tools are not individually callable on Pi.** `pi-mcp-adapter` exposes one `mcp` proxy tool
that the agent searches and calls through, so a dozen servers do not consume the context window
before the session starts. `PiRuntimePromptContribution` tells the agent so, because one that expects
`mcp__server__tool` to exist will otherwise conclude its servers are missing. It also means a Pi
transcript names MCP tools differently from a Claude Code one — see [Transcript
hooks](/extend/transcript-hooks/).

**A Pi session's MCP servers connect lazily.** At spawn every server reports disconnected, and
that is the healthy resting state. `pending` on a Pi session means "not connected yet", not
"broken". The full evidence table is [What actually works on the Pi
runtime](/limitations/#what-actually-works-on-the-pi-runtime--the-harness-matrix).

The implementation — why `PiMcpConfigPostProcessor` *writes* the server table rather than
adjusting one, and what `PiAirBridge` generates so the hook and plugin extensions run the
session's selection and not the cloned repo's — is in [Pi is the runtime that supplies
nothing](/extend/agent-harness/#pi-is-the-runtime-that-supplies-nothing).

### A Pi session starts only the MCP servers Zimmer gives it

Those are the ones selected on the session and the ones Zimmer adds. A `.mcp.json` or `.pi/mcp.json`
the repository ships is not read, and neither is an MCP config in the host's home directory. To use
one of those servers in a Pi session, add it to the catalog and select it.

A server entry names a program to run, and `pi-mcp-adapter` won't start one from a project file until a
person approves it, which nobody can do in a `pi -p` session. So `PiMcpConfigPostProcessor` writes
`pi_mcp_config.json` from nothing before every turn, replacing whatever the repository has at that
path, and `PiRuntimeAdapter` names it with `--mcp-config`. It also sets
`PI_MCP_CONFIG_MODE=exclusive`, over any value in the clone's `.env`, which has the adapter read that
file and no other.

This is about MCP config only. `--approve` has Pi load the repository's own `.pi/extensions/`, and
those are programs too. Pi also still reads the repository's `.pi/settings.json`, including the
packages it lists. An MCP server such a package declares doesn't start.

## Where Pi is partial today

Some of these follow from the runtime itself; others are Zimmer wiring that has not been done.
Either way each is worth knowing before you route real work to Pi.

- **No subagents.** Claude Code has `Task`/`Agent` and Codex has `spawn_agent`. Pi has neither, so
  the orchestrator prompt points a Pi session's self-review at the `/code-review` skill instead.
  `PiTranscriptNormalizer`'s subagent extractors always return `[]`.
- **A transient provider failure is retried, and a quota wall parks; auth and context length are terminal.** `pi -p` exits 0
  even when the model call returned 401, 429, 500 or a context-length 400 — it records
  `stopReason: "error"` in the transcript and writes nothing to stderr. `PiTranscriptSource` answers
  `TranscriptSource#records_turn_errors?`, so `ApiErrorRetryService` reads `PiTurnError` through the
  same `RecordedTurnError` seam Codex uses: a 5xx, a 429, a 408, a dropped stream or a refused
  connection gets the same six-attempt backoff a Claude session gets — classified by the HTTP
  status Pi records rather than by the provider's error body, since production Pi runs on
  OpenRouter and the characterization ran against an OpenAI-dialect stub. A 402, or a 429 worded
  the way Pi itself declines to retry (`insufficient_quota`, "quota exceeded", …), is a quota wall:
  the session parks and a timed re-check wakes it (`ProviderQuotaWallPark` — 15 minutes, doubling
  to every 8 hours, for up to seven days), spending no retry budget and paging nobody. A 401/403 and
  a 4xx rejection (context-window refusals among them) are
  **terminal by design** rather than unimplemented — Pi pools no credentials to rotate to, and it
  does not compact on a resume the way Codex does, so there is no recovery to route them into. They
  fail naming the provider's own wording, without a page. See [Known
  limitations](/limitations/#pi-retries-a-transient-provider-failure-and-parks-a-quota-wall-auth-and-context-length-are-terminal).
- **Status summaries always take the cheap path.** `SessionStatusSummaryGenerator#pool_exhausted?`
  reads `accounts.available.none?`, which is true for Pi by construction, so a Pi session's
  summary is generated by a headless completion rather than by forking the session. See [The
  Status summary](/sessions/status-summary/).
- **Cost is priced on the Anthropic models only.** Token counts are ingested for every Pi model;
  `Rate` carries no entry for the OpenAI and Google ids, so a Pi session on one of those lands
  with correct tokens and a zero cost. See [Token spend](/operate/costs/#pis-token-usage).
- **A transcript hook cannot see a Pi session's MCP tool calls.** `pi-mcp-adapter` routes every
  call through one proxy tool rather than naming the server, so a Pi transcript carries no
  `mcp__<server>__<tool>` for a hook to key on — a PR opened through an MCP `create_pull_request`
  goes unrecorded. See [Transcript hooks](/extend/transcript-hooks/).
- **A Pi session's MCP status pills go green or stay grey, never red.** `PiMcpStatusDetector` mines
  the transcript for proxy-tool signals, and an absent signal is indistinguishable from a server
  nothing called. See [Known
  limitations](/limitations/#a-pi-sessions-mcp-status-pills-go-green-or-stay-grey--never-red).
- **A refreshed MCP OAuth token does not reach a Pi session that is already running.** Pi is
  handed an access token and no refresh token, so one that expires in the middle of a turn is replaced
  at the next prompt, not before. See
  [MCP server OAuth](/auth/mcp-oauth/#pi-is-handed-an-access-token-and-zimmer-keeps-the-refresh-token)
  and [Known limitations](/limitations/#a-refreshed-mcp-oauth-token-does-not-reach-a-session-that-is-already-running).
- **The spot concurrency ceiling does not count Pi, and never pauses it.** That ceiling, and every
  pause and preemption path, filter on `agent_runtime = 'claude_code'`, because they price a running
  fleet against an Anthropic quota window — a Pi session spends against an OpenRouter key instead.
  The *top-up* ceiling is the exception and counts every runtime, Pi included. See [Spot and
  priority](/sessions/spot-and-priority/#what-the-ceiling-counts-and-what-it-does-not).

## Where Pi is easier

Pi accepts `--session-id`, so Zimmer's session id is Pi's session id. `mints_own_session_id?` is
`false` and there is no window before a capture during which the transcript cannot be identified.

`PiRuntimeAdapter` also points `--session-dir` inside the clone, so each session's transcripts
live in its own working directory. Two concurrent Codex sessions share one rollout tree and can
latch onto each other's files, which is what `CodexTranscriptSource#fallback_transcript` exists to
defend against; two Pi sessions cannot collide, because a clone path is unique per session.

That same choice makes Pi restorable from a single deterministic file — Pi resolves `--session-id`
against the id *inside* a session file rather than its filename, so Zimmer writes the stored bytes
to one path and Pi continues appending to its leaf. Codex returns `nil` there and cannot.

The cost of putting the transcript in the clone is that it is reaped with the clone, which is why
`PiTokenUsageIngestionService` is the one usage ingestor that reads no file at all: it reads the
durable copy in `sessions.transcript`. See [Token spend](/operate/costs/).
