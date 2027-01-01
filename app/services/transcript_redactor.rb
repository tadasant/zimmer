# frozen_string_literal: true

require "digest"

# Secret redaction for agent transcripts.
#
# ## Why this exists
#
# A transcript is a verbatim recording of everything an agent read, printed and
# was told. Zimmer hands its agents real credentials — MCP `${VAR}` values are
# interpolated into `.mcp.json` inside the clone, the Claude OAuth access token
# sits in the environment as CLAUDE_CODE_OAUTH_TOKEN, `git` speaks to GitHub over
# an authenticated remote. An agent that `cat`s any of those files, echoes an environment
# variable, or pastes a `curl -H "Authorization: Bearer ..."` into its own
# reasoning puts that credential into the transcript, and the transcript is
# persisted (`sessions.transcript`, `subagent_transcripts.transcript`), served
# by the UI, and downloadable through the transcript-archive API.
#
# ## Defense in depth, not a guarantee
#
# This redactor lowers the blast radius of a transcript that escapes. It does
# NOT make transcripts safe to expose. It cannot recognize a credential with no
# recognizable shape that Zimmer never issued — a password an agent read out of
# a customer's config file, the body of an `op read` result, a session cookie
# from a browser automation run. Keep treating transcripts as secret material.
#
# ## Two tiers
#
#   1. **Known values.** Every `${VAR}` the AIR catalog's MCP servers reference,
#      resolved through the same `SecretProviders` chain that injects them into a
#      session, plus the OAuth tokens Zimmer stores in its own database. These
#      are exact string matches: no false positives, and they cover
#      Zimmer-specific credential formats that no regex could know about.
#   2. **Shapes.** High-confidence patterns for credentials with a recognizable
#      prefix or framing. Ported from the upstream OpenTranscripts reference
#      redactor (`vendor/open_transcripts/upstream/redaction.py`) and extended
#      with the shapes this system actually handles.
#
# ## Deliberately conservative
#
# Over-redaction destroys the debugging value that is the entire point of
# keeping transcripts, so there is no generic "high-entropy string" heuristic
# here. A pattern earns its place by having a literal anchor (`sk-ant-`,
# `-----BEGIN`, `Authorization: Bearer`) or by sitting immediately after a
# name that says the value is a credential.
#
# ## Newline-preserving, on purpose
#
# Redaction never adds or removes a line. The transcript pipeline compares line
# counts to tell a lost transcript from a rotated one
# (`Session#transcript_regression?`, `TranscriptPollerService#carryover_prefix`),
# so a redactor that collapsed a multi-line PEM block into one line would read as
# history loss. Every pattern here is therefore written so it CANNOT match across
# a newline — `[ \t]` rather than `\s`, negated classes rather than `[\s\S]` —
# and every replacement is newline-free. That also stops a `.+?` span from
# swallowing the unrelated events sitting between two markers.
#
# The one shape that genuinely spans lines, an armored PEM block, is found by a
# bounded line walk and replaced line for line.
#
# ## Off the global one-second regexp cap, on purpose
#
# `config.load_defaults 8.0` sets `Regexp.timeout = 1` process-wide. That cap is
# sized for request-scoped strings, and it applies to a *single* search — not to
# a `gsub` as a whole. A transcript is a multi-megabyte file, so two ordinary
# things reach it, both measured on a real 32 MB session transcript:
#
#   * A gap. A `gsub` is a sequence of searches, one per stretch between matches,
#     and DB_CONNECTION_STRING — a case-insensitive alternation with no literal
#     to seek — scans a whole transcript that holds no database URL as one
#     search. It raised at exactly 1.000 s.
#   * A match. One line carrying a 3.5 MB base64 tool result is a single
#     uninterrupted run of ENV_SECRET's value class, so that rule's greedy repeat
#     consumes the entire run in one match. It raised at 2.2 s.
#
# Neither is a bad transcript; both are what a big one looks like. The
# `Regexp::TimeoutError` propagated out of `TranscriptSource#read` into
# `TranscriptPollerService#poll_and_broadcast`, which logged
# `Error polling transcript for session N: regexp match timeout`, dropped the
# whole transcript update, and paged `#alerts` on the ERROR record — every poll,
# for as long as the session stayed alive (#472).
#
# The cap is not what keeps this scan honest, so every regexp that can be handed
# transcript-scale input carries its own SCAN_TIMEOUT instead, and the pattern
# pass degrades rather than raising. See SCAN_TIMEOUT and .scan_patterns.
module TranscriptRedactor
  # A credential value shorter than this is not distinguishable from ordinary
  # text, and redacting every occurrence of it would shred the transcript.
  MIN_KNOWN_SECRET_LENGTH = 12

  # How long a resolved known-secret set is reused before it is rebuilt. Short
  # enough that a rotated credential starts being redacted within a minute;
  # long enough that a poll every couple of seconds does not re-read the
  # Parameter Store and three tables each time.
  KNOWN_SECRETS_TTL = 60

  # jsonb keys whose string values are treated as credentials when scanning
  # ClaudeAccount#oauth_config, whose shape differs per runtime.
  SENSITIVE_KEY = /token|secret|key|password|credential/i

  # Depth cap for that scan. `oauth_config` is operator/CLI-supplied jsonb, and
  # SystemStackError is not a StandardError — an unguarded recursion would
  # escape the rescue around the build and take the poll down with it.
  MAX_JSON_DEPTH = 32

  # Zimmer's own API keys. SelfSessionInjector writes the instance's key into
  # every session's runtime MCP config as the `zimmer-self-session` server's
  # `X-API-Key` header, resolved from one of these names whether or not the
  # catalog references it. Every `API_KEYS` entry authenticates the whole REST
  # API and MCP endpoint, and none of them carries the `zmr_` shape PATTERNS
  # knows, so exact-value matching is the only way to catch one.
  ZIMMER_API_KEY_VARIABLES = %w[ZIMMER_PROD_API_KEY ZIMMER_STAGING_API_KEY ZIMMER_LOCAL_API_KEY].freeze

  # A key Zimmer hands a Pi process that no catalog entry names and no shape in
  # PATTERNS covers, so only its exact value can catch it.
  PROVIDER_KEY_VARIABLES = [ PiInferenceGateway::API_KEY_VARIABLE ].freeze

  # A session's agent process inherits most of the Rails process's environment
  # (CliSpawnEnv strips only a few names), so `env` or `printenv` in a session
  # prints its credential-named variables — SECRET_KEY_BASE, RAILS_MASTER_KEY,
  # the deploy's API keys. Those are filtered by name (SENSITIVE_KEY, as
  # AirCatalogService#redactable_secrets does) and then by value, because a
  # credential-named variable often holds configuration rather than a
  # credential, and exact-matching that would cut an ordinary word out of
  # every transcript. A value is taken only if it is at least this long and
  # mixes letters with digits, which a store name (`zimmer-prod-secrets`) does
  # not; and not if it is a filesystem path, a URL with no userinfo or query,
  # or a list of names every one of which is itself an environment variable.
  # A multi-line value (a service-account JSON key) is never taken: redaction
  # cannot match across lines.
  MIN_PROCESS_ENV_SECRET_LENGTH = 16
  CONFIG_PATH_VALUE = %r{\A~?(?:/[\w.\-]+){2,}/?\z}
  CONFIG_URL_VALUE = %r{\A[a-z][a-z0-9+.\-]*://[^@?\s]*\z}
  NAME_LIST_VALUE = /\A[A-Z][A-Z0-9_]*(?:,[A-Z][A-Z0-9_]*)*\z/

  # A configuration word: lowercase letters joined by `_`, `-` or `.`, with no
  # digit and no capital — `webhook_with_poll_fallback`, `poll`,
  # `production-primary`. That is the shape of an enum or a mode, and it is
  # also the shape of identifiers that are everywhere in a transcript: tool
  # names, method names, file names.
  #
  # The session secret bundle and the catalog's `${VAR}`s are not all
  # credentials. A deployment puts mode switches in the same store
  # (`GITHUB_TRIGGER_INGEST_MODE=<a mode word>`), and exact-matching one of
  # those cuts it out of every identifier that contains it. #1603: the value
  # was inside the name of an MCP tool that spelled the mode out,
  # the redacted name `mcp__zimmer__compare_github_[REDACTED:ENV:...:14ch]`
  # was replayed to the API by a fork, and the API rejected the whole request.
  #
  # So a value of this shape is not taken when the variable's NAME also says
  # it is configuration (CONFIG_VARIABLE_NAME: `*_MODE`, `*_ENV`, `*_LEVEL`,
  # ...). Both halves are required because the value shape alone is not
  # enough: a 16-letter app password, or a diceware passphrase, is a
  # configuration word too, and credential names are not reliably spelled with
  # SENSITIVE_KEY's nouns (`SMTP_PASS`, `BACKUP_PASSPHRASE`). A name that does
  # match SENSITIVE_KEY is never exempt, whatever its suffix.
  CONFIG_WORD_VALUE = /\A[a-z]+(?:[_.\-][a-z]+)*\z/
  CONFIG_VARIABLE_NAME = /_(?:MODE|ENV|ENVIRONMENT|LEVEL|STRATEGY|STAGE|TIER|REGION|PROFILE|BACKEND|PROVIDER|FORMAT)\z/

  # An account identifier: a username, a login, an email address, an account
  # or user id. It names WHO signs in, not what proves it, and it is the kind
  # of value a human types into a message, an agent reads off a page, and a
  # tool result echoes back — so exact-matching it cuts ordinary text out of
  # transcripts. A web-UI user quoted a message whose plain username had come
  # back as `[REDACTED:ENV:<NAME>_USERNAME:…]` (session 31960): the variable
  # sat in the secret bundle beside its password, and tier 1 matched every
  # value in the bundle.
  #
  # So a value is not taken when the variable's NAME ends in an identifier
  # noun (IDENTIFIER_VARIABLE_NAME) and the value is a single identifier token
  # (IDENTIFIER_VALUE): letters, digits and `.` `_` `+` `-` `@`, which covers a
  # handle, an email address and an id. A value with a `:`, a `/` or a `=` —
  # a `user:password` pair, a URL, base64 padding — is still taken whatever
  # the name says, and so is an opaque one (OPAQUE_IDENTIFIER_LENGTH): a
  # value of that length or more with no `@` that mixes capitals, lowercase
  # and digits reads as a token stored under the wrong name (`REGISTRY_LOGIN`
  # holding an access token), not as something a person types. As
  # with the configuration rule, a name that matches SENSITIVE_KEY is never
  # exempt (`FIXTURE_USER_PASSWORD` ends in PASSWORD, not USER, and
  # `FIXTURE_TOKEN_USER` says token), and the identifier's PASSWORD sibling is
  # untouched: only the half of the pair that is not a credential is skipped.
  IDENTIFIER_VARIABLE_NAME = /(?:\A|_)(?:USER|USERNAME|USER_NAME|USER_ID|LOGIN|LOGIN_NAME|EMAIL|EMAIL_ADDRESS|ACCOUNT_ID)\z/
  IDENTIFIER_VALUE = /\A[A-Za-z0-9._+@\-]+\z/
  OPAQUE_IDENTIFIER_LENGTH = 20

  # The known-value allowlist: values Zimmer resolves but that are not secret,
  # so tier 1 never redacts them.
  #
  # Tier 1 matches every value of every variable it can see, and some of those
  # variables hold public configuration. The base URL is the one that hurts: it
  # is in every session's system prompt and in every session link an agent
  # writes, and redacting it turns each of those links into
  # `[REDACTED:ENV:ZIMMER_PROD_BASE_URL:27ch]/sessions/N`.
  #
  # Entries are keyed by variable NAME first, because a name survives a change
  # of value (a new domain needs no allowlist edit). A literal VALUE can also be
  # listed, for public text that sits under a variable you would rather not
  # exempt by name. Both are exact: nothing here is a heuristic, and no
  # substring of a value is ever exempted, so a credential that CONTAINS an
  # allowlisted value (a webhook URL under the base URL, a credentialed URL) is
  # still a value of its own and still redacted, longest-first, as before.
  #
  # Two shape rules sit beside the two lists: a configuration word
  # (CONFIG_WORD_VALUE) under a configuration-shaped name
  # (CONFIG_VARIABLE_NAME) is exempt too, and so is an account identifier
  # (IDENTIFIER_VALUE) under an identifier-shaped name
  # (IDENTIFIER_VARIABLE_NAME). Both are whole-value tests, like the lists, so
  # they exempt no substring of anything.
  #
  # The defaults are Zimmer's own base-URL variables (see AppUrl). A deployment
  # extends the list through the environment, comma-separated:
  #
  #   TRANSCRIPT_REDACTION_ALLOWLIST_VARIABLES=PUBLIC_DOCS_URL,STATUS_PAGE_URL
  #   TRANSCRIPT_REDACTION_ALLOWLIST_VALUES=https://status.example.com
  #
  # This is deploy configuration, not a Settings-page field, on purpose: the
  # allowlist un-redacts values, and a setting any API key or agent session can
  # write would let a session exempt the credential it wants to read.
  #
  # Two things can never be allowlisted, by name or by value: a variable whose
  # name says it is a credential (SENSITIVE_KEY), and anything collected as one
  # of Zimmer's own API keys or stored OAuth tokens.
  DEFAULT_ALLOWLISTED_VARIABLES = (AppUrl::BASE_URL_KEYS.values + [ AppUrl::LOCAL_BASE_URL_KEY ]).freeze
  ALLOWLIST_VARIABLES_ENV = "TRANSCRIPT_REDACTION_ALLOWLIST_VARIABLES"
  ALLOWLIST_VALUES_ENV = "TRANSCRIPT_REDACTION_ALLOWLIST_VALUES"

  # Guards the memoized known-credential set. A constant rather than `@mutex
  # ||= Mutex.new`, which can hand two racing threads two different mutexes.
  MUTEX = Mutex.new

  # `:whole` replaces the entire match. `:value` replaces only capture group 1,
  # leaving the surrounding framing (the variable name, the `Bearer` keyword,
  # the database host) readable.
  #
  # `preceded_by` is a performance seam, not a semantic one: a match only counts
  # when the text immediately before it also matches that regexp. It exists
  # because the generic ENV_SECRET rule is the difference between a redactor
  # that costs 25ms per megabyte and one that costs 200ms — see ENV_SECRET below.
  #
  # `reject` IS semantic: a callable handed the credential name that
  # `preceded_by` matched and the text about to be replaced, which vetoes the
  # match when the pair is not a credential after all. Only the generic
  # ENV_SECRET rule carries one — every other pattern has a literal anchor that
  # settles the question on its own. See PUBLIC_IDENTIFIER_SHAPE.
  Pattern = Struct.new(:label, :regexp, :mode, :preceded_by, :reject)

  # The cap that replaces the global `Regexp.timeout` for every regexp here that
  # can be handed a whole transcript or a whole transcript line.
  #
  # It is a ReDoS backstop, not a latency budget, and — like the cap it replaces
  # — it bounds one search rather than a whole `gsub`. So the number to compare
  # it against is the slowest *single* search measured against production
  # transcripts, 2.2 s: ENV_SECRET over a 3.5 MB base64 run. Ten seconds leaves
  # that four times the room it needs while still killing a genuinely
  # exponential backtrack in bounded time. It says nothing about how long
  # .redact takes overall, which is a whole 32 MB transcript in ~7.6 s.
  #
  # The `preceded_by` regexps are deliberately left on the global cap: they only
  # ever run against a PRECEDING_WINDOW-byte slice.
  SCAN_TIMEOUT = 10.0

  # Recompile with SCAN_TIMEOUT. A regexp's own timeout takes precedence over
  # `Regexp.timeout`.
  #
  # `source` plus `options` is a faithful round-trip for an ASCII-only pattern
  # with no encoding flag, which every pattern in this file is. It is NOT
  # faithful in general: `options` does not carry the fixed-encoding bit, so a
  # `/u`, `/e` or `/s` pattern — or one with a non-ASCII literal in it — would
  # come back out encoding-agnostic. Patterns get added here routinely, so that
  # is a guard rather than a caveat in a comment.
  def self.bounded(regexp)
    if regexp.fixed_encoding? || !regexp.source.ascii_only?
      raise ArgumentError, "TranscriptRedactor.bounded cannot round-trip an encoding-bound pattern: #{regexp.inspect}"
    end

    Regexp.new(regexp.source, regexp.options, timeout: SCAN_TIMEOUT)
  end
  private_class_method :bounded

  def self.pattern(label, regexp, mode = :whole, preceded_by: nil, reject: nil)
    Pattern.new(label, bounded(regexp), mode, preceded_by, reject).freeze
  end
  private_class_method :pattern

  # How far back the `preceded_by` check looks. Long enough for the longest
  # credential name plus quoting, short enough that the slice is free.
  PRECEDING_WINDOW = 32

  # Left boundary for a prefixed-token pattern: the prefix must begin a token,
  # not sit in the middle of one. Stricter than `\b`, which treats `-` as a
  # boundary and so would still match the `sk-` inside `task-sk-…`.
  TOKEN_START = /(?<![A-Za-z0-9_\-])/

  # An optional quote around a credential's name or value, as written in a
  # config file (`"X-API-Key": "…"`) AND as that file reads once it is a JSON
  # string inside a transcript line (`\"X-API-Key\": \"…\"`). Every `cat` of a
  # JSON or TOML file lands in the transcript the second way, so a bare `["']?`
  # stops at the backslash and the rule never fires on the one shape an agent
  # printing its own `.mcp.json` produces. Up to three backslashes covers a
  # tool result nested one more level (a subagent's transcript, a
  # `jq`-re-encoded string).
  OPTIONAL_QUOTE = /(?:\\{0,3}["'])?/

  # The two credential nouns that, in the wild, far more often name a *resource*
  # than hold a value. `gcloud secrets versions access --secret=NAME`,
  # `vault kv get secret/NAME`, `?secret=NAME` in a console URL, `secret: NAME`
  # in a manifest: in every one of those the bare noun introduces an identifier
  # that `gcloud secrets list` prints to anyone with read access, and that
  # confers nothing on its own.
  #
  # A compound that names a value and only a value — `client_secret`, `api_key`,
  # `refresh_token`, `password`, `passphrase` — must never reach
  # PUBLIC_IDENTIFIER_SHAPE, so that `password=correct-horse-battery-staple`
  # still redacts. Confining the narrowing to the bare nouns is the safe half of
  # the precision/safety trade.
  #
  # The left boundary is what confines it, and it is the whole rule. This is
  # matched against the PRECEDING_WINDOW, not against the tail `preceded_by`
  # happened to match: that alternation has no left boundary (deliberately — it
  # is what lets `RAILS_MASTER_KEY=` match), so its match on `GITHUB_TOKEN`
  # begins at `TOKEN`. Testing the tail alone would read `WEBHOOK_SECRET=`,
  # `JWT_SECRET=`, `SESSION_SECRET=` and `api_token=` as bare nouns and excuse a
  # word-shaped value after each of them — the names where a hand-written
  # secret is most likely to live, and the exact inverse of the intent.
  #
  # `[A-Za-z0-9_]` and nothing else: `-`, `.`, `/`, space and quote all have to
  # stay admissible, because `--secret=`, `?secret=`, `  secret:` and `"token":`
  # are the framings this exists for.
  REFERENCE_NOUN = bounded(/(?<![A-Za-z0-9_])(?:secret|token)#{OPTIONAL_QUOTE}\z/io)

  # What a public resource identifier looks like, and what a credential does not.
  #
  # A Secret Manager secret name, a Parameter Store path, a GCS bucket, a
  # Kubernetes object, a GitHub repo, a workflow id: all of them are lowercase,
  # separator-joined runs of short words, because the services that mint them
  # constrain them that way. A credential is the opposite — one opaque run, or a
  # mixed-case/base64 blob, or hex.
  #
  # One exception to "lowercase": a name may END in a single UPPER_SNAKE run,
  # because the common convention is to name a secret after the environment
  # variable it feeds — `strad-staging-ADMIN_BOOTSTRAP_TOKEN`,
  # `prod/DATABASE_URL`, or plain `STRAD_ADMIN_BOOTSTRAP_TOKEN`. That run is
  # held to env-var spelling: its segments are joined by `_` and nothing else,
  # there is only one of it, and it comes last. So `Prod-Api-Key-Store` (mixed
  # case inside a segment), `ABCD-EFGH-IJKL-MNOP` (a licence-key-style group
  # joined by hyphens) and `prod-KEYS-store-name` (an upper run that is not
  # last) all still redact. The name that prompted this came back as
  # `--secret=[REDACTED:MATCH:ENV_SECRET:35ch]` (session 29971).
  #
  # Five conditions, all required, each closing a specific hole:
  #
  #   * SHAPE — lowercase and digits, optionally ending in that one UPPER_SNAKE
  #     run. No segment mixes cases, which is what keeps every base64, base62 and
  #     mixed-case key out. An upper segment is also all letters or all digits,
  #     never a mix: a base32 TOTP secret or a random alphanumeric key grouped
  #     with `_` (`JBSW_Y3DP_EHPK_3PXP`, `K7QW_M3ZP_X9RT`) mixes them in almost
  #     every group, and an env-var name almost never does.
  #   * PRONOUNCEABLE — an upper letter segment of four or more characters
  #     contains a vowel (`Y` counts). Words do; a random letter group often does
  #     not. Shorter segments are exempt so acronyms (`GCS`, `KMS`, `URL`) pass.
  #   * SEGMENT FLOOR — at least three separator-joined segments, which keeps a
  #     two-part opaque value (`abcdefghij-klmnopqrst`) out.
  #   * MAX_SEGMENT — no segment longer than 12 characters. A `prefix-<20 opaque
  #     chars>` key is a real credential format and has to stay redacted.
  #   * Wordiness — more than half the segments must carry a letter outside the
  #     hex alphabet, in either case. A UUID
  #     (`550e8400-e29b-41d4-a716-446655440000`) and a hyphen- or
  #     underscore-grouped hex key (`DEAD_BEEF_CAFE_FACE`) satisfy the other
  #     conditions and are genuine session-token formats; neither has a single
  #     letter in `[g-z]`.
  #
  # This is a deny-list of known-public *shapes*, not an entropy heuristic. The
  # residual risk it accepts is a lowercase diceware passphrase, or an
  # UPPER_SNAKE run of letter-only words, sitting after a bare `secret=` or
  # `token=` — documented in limitations.md.
  PUBLIC_IDENTIFIER_SHAPE = bounded(
    %r{\A(?:[a-z0-9]+(?:[-._/][a-z0-9]+)*(?:[-._/](?:[A-Z]+|[0-9]+)(?:_(?:[A-Z]+|[0-9]+))*)?|(?:[A-Z]+|[0-9]+)(?:_(?:[A-Z]+|[0-9]+))*)\z}
  )
  PUBLIC_IDENTIFIER_SEPARATOR = bounded(%r{[-._/]})
  PUBLIC_IDENTIFIER_MIN_SEGMENTS = 3
  PUBLIC_IDENTIFIER_MAX_SEGMENT = 12
  NON_HEX_LETTER = bounded(/[g-zG-Z]/)
  UNPRONOUNCEABLE_UPPER_SEGMENT = bounded(/\A[B-DF-HJ-NP-TV-XZ]{4,}\z/)

  # Checked BEFORE the shape regexp. The value handed to this test is whatever
  # ENV_SECRET captured, and the pathological transcript this file is otherwise
  # built around — a single line carrying a multi-megabyte base64 tool result —
  # can put megabytes of it after a `token=`.
  #
  # PUBLIC_IDENTIFIER_SHAPE is close to linear even so. Its lowercase run and
  # its upper run overlap only on digit-only segments joined by `_`, so the one
  # thing it can backtrack over is where a run of those belongs — quadratic at
  # worst, and a fraction of a millisecond at this cap. The cap is a bound on
  # that work over a transcript-scale string, not a ReDoS guard, and it is also
  # the semantically right answer: no real resource name is this long — Secret Manager caps a
  # secret name at 255 characters — so a longer value is opaque by any reading.
  #
  # Bytes rather than characters: the quantity is "how much text is this", and
  # #bytesize is O(1) where #length is O(n) on non-ASCII input.
  PUBLIC_IDENTIFIER_MAX_LENGTH = 255

  # A captured value that is a fill-in-the-blank, not a credential. Checked for
  # every `:value` pattern, because the framing those rules key on — a URL's
  # userinfo, `password=`, `Bearer` — is exactly where an agent writing
  # instructions for a human puts the blank:
  #
  #   http://<proxy-username>:<proxy-password>@p.webshare.io:80
  #
  # came back as `:[REDACTED:MATCH:URL_CREDENTIALS:…]@`, which turned a
  # walkthrough step into a puzzle and redacted nothing (session 24427).
  #
  # Each alternative is a convention that means "substitute a value here" and
  # that a credential does not take, and each admits only a NAME inside its
  # delimiters — letters, digits and `_`, plus `-`, `.` and space inside angle
  # brackets and an optional trailing non-ASCII character for a `…`:
  #
  #   <proxy-password>   ${PROXY_PASSWORD}   $PROXY_PASSWORD / $proxy_password
  #   {{proxy_password}}   %PROXY_PASSWORD%   xxxxxxxx / ********
  #
  # The angle brackets are also accepted JSON-escaped as `\u003c…\u003e`, which
  # is how ActiveSupport's `to_json` writes them into a JSONL record.
  #
  # What is deliberately NOT here: `${VAR:-default}`, because a shell or compose
  # default is routinely the real password; a mixed-case bare `$Var`, which is
  # how a password starting with `$` looks; and lowercase `%var%`, which reads
  # as percent-encoding in a URL. Anchored at both ends, so the placeholder has
  # to BE the value — `abc<def>ghi` is not excused. PLACEHOLDER_OPAQUE_NAME
  # then vetoes a "name" that mixes digits with both letter cases, which is what
  # a random password looks like and what a placeholder name does not.
  #
  # The prefixed-token patterns run first, so a full-length `ghp_…` inside angle
  # brackets is still redacted by GITHUB_TOKEN. The residual risk is a password
  # shaped like a name — documented in limitations.md.
  PLACEHOLDER_VALUE = bounded(
    %r{
      \A(?:
        (?:<|\\u003c)[A-Za-z][A-Za-z0-9\ _.\-]*[^\x00-\x7F]?(?:>|\\u003e)
      | \$\{[A-Za-z_][A-Za-z0-9_]*\}
      | \$(?:[A-Z_][A-Z0-9_]*|[a-z_][a-z0-9_]*)
      | \{\{[\ \t]*[A-Za-z_][A-Za-z0-9_.]*[\ \t]*\}\}
      | %[A-Z_][A-Z0-9_]*%
      | (.)\1+
      )\z
    }x
  )
  PLACEHOLDER_OPAQUE_NAME = bounded(/\A(?=[^0-9]*[0-9])(?=[^a-z]*[a-z])(?=[^A-Z]*[A-Z])/)

  # Order matters: the first pattern to match a span wins, because its
  # replacement no longer looks like a credential to the patterns after it. The
  # specific labels come before the generic `ENV_SECRET` catch so a redaction is
  # labelled with what it actually was.
  PATTERNS = [
    # Anthropic OAuth access/refresh tokens. What ClaudeAccount#oauth_config holds
    # and what a session receives as CLAUDE_CODE_OAUTH_TOKEN; an agent debugging
    # its own auth prints these. Listed before the generic Anthropic key so the
    # label stays precise.
    pattern("ANTHROPIC_OAUTH_TOKEN", /#{TOKEN_START}sk-ant-(?:oat|ort)\d{2}-[A-Za-z0-9_\-]{16,}/o),
    pattern("ANTHROPIC_API_KEY", /#{TOKEN_START}sk-ant-[A-Za-z0-9_\-]{20,}/o),
    # OpenRouter, which is what every Pi session calls: the long-lived account
    # key, and the short-lived keys PiSessionKeys mints per spawn. Those minted
    # keys are not in the known-values tier (Zimmer never stores one), so this
    # shape is what redacts them. Listed before OpenAI, whose `sk-` pattern would
    # otherwise claim them under the wrong label.
    pattern("OPENROUTER_API_KEY", /#{TOKEN_START}sk-or-v1-[A-Za-z0-9]{32,}/o),
    # OpenAI / Codex. Runs after the Anthropic patterns, which share the `sk-`
    # prefix and have already claimed their matches.
    #
    # TOKEN_START is load-bearing here, not decoration. `-` is in the value
    # class, so without a left boundary this matches inside ordinary hyphenated
    # prose: "ri|sk-assessment-frameworks" and "docs/ri|sk-mitigation-strategy"
    # both redact. `\b` alone is not enough either — it would still fire on
    # "task-sk-something-long-enough".
    pattern("OPENAI_API_KEY", /#{TOKEN_START}sk-(?:proj-|svcacct-|admin-)?[A-Za-z0-9_\-]{20,}/o),
    # GitHub. Every session pushes branches and drives `gh`.
    pattern("GITHUB_TOKEN", /#{TOKEN_START}gh[pousr]_[A-Za-z0-9]{36,}/o),
    pattern("GITHUB_TOKEN", /#{TOKEN_START}github_pat_[A-Za-z0-9_]{22,}/o),
    # Slack. `SLACK_BOT_TOKEN` is a catalog `${VAR}`, and the OAuth connector
    # mints user tokens of the same shape.
    pattern("SLACK_TOKEN", /#{TOKEN_START}xox[abprse]-[A-Za-z0-9\-]{10,}/o),
    pattern("SLACK_APP_TOKEN", /#{TOKEN_START}xapp-\d-[A-Za-z0-9\-]{10,}/o),
    # Google. The Parameter Store resolver authenticates with a service account.
    pattern("GOOGLE_API_KEY", /\bAIza[0-9A-Za-z_\-]{35}\b/),
    pattern("GOOGLE_OAUTH_CLIENT_SECRET", /\bGOCSPX-[A-Za-z0-9_\-]{20,}/),
    pattern("AWS_ACCESS_KEY_ID", /\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/),
    pattern("AWS_SECRET_ACCESS_KEY", /aws_secret_access_key#{OPTIONAL_QUOTE}[ \t]*[:=][ \t]*#{OPTIONAL_QUOTE}([A-Za-z0-9\/+=]{40})/io, :value),
    # Stripe. Not a credential Zimmer itself issues — carried over from the
    # upstream reference redactor, which Zimmer's pattern set is a superset of
    # (asserted by test/services/open_transcript_drift_test.rb). The `sk_live_`
    # form is underscore-separated and so is missed by the `sk-` patterns above.
    pattern("STRIPE_KEY", /\b(?:sk|rk|pk)_(?:live|test)_[0-9a-zA-Z]{16,}/),
    pattern("NPM_TOKEN", /\bnpm_[A-Za-z0-9]{30,}/),
    # Zimmer's own minted API keys (ApiKey::MINTED_PREFIX + 64 hex). A Zimmer
    # plugin's key is minted over MCP by `action_external_app`, which puts the
    # secret in the calling session's transcript.
    pattern("ZIMMER_API_KEY", /\bzmr_[0-9a-f]{64}\b/),
    # strad's own OAuth access and refresh tokens (`strad_oat_` / `strad_ort_`
    # + base64url). The token broker writes a `strad_oat_` child into a
    # session's MCP config, where an agent debugging its own auth can print
    # it; the exact value is also in the known-value set, this is the line
    # behind it for a token minted in the last KNOWN_SECRETS_TTL.
    pattern("STRAD_OAUTH_TOKEN", /#{TOKEN_START}strad_o[ar]t_[A-Za-z0-9_\-]{16,}/o),
    # 1Password service-account token — the credential the `1password-provisioning`
    # MCP server runs on. The `op://` references it consumes are not secret; its
    # token is, and so is anything `op read` prints (which has no shape and is
    # therefore NOT covered here).
    pattern("OP_SERVICE_ACCOUNT_TOKEN", /\bops_[A-Za-z0-9+\/=_\-]{40,}/),
    # JWTs: OAuth id tokens, Google access tokens, MCP bearer credentials.
    pattern("JWT", /\bey[A-Za-z0-9_\-]{10,}\.ey[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}/),
    # PEM blocks that arrive escaped inside a JSON string (a service account's
    # `private_key`, an SSH key `cat`ed into a tool result). Real multi-line PEM
    # blocks are handled by the block tracker in .redact.
    pattern(
      "PRIVATE_KEY",
      /-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP )?PRIVATE KEY-----(?:(?!-----END)[^\n])*-----END (?:RSA |EC |DSA |OPENSSH |PGP )?PRIVATE KEY-----/
    ),
    # `Authorization: Bearer …` / `Authorization: Basic …`. Zimmer's own catalog
    # ships `"Authorization": "Bearer ${STRAD_API_KEY}"`, and OTEL export uses a
    # bearer token.
    pattern("BEARER_TOKEN", /bearer[ \t]+([A-Za-z0-9_\-.=]{20,})/i, :value),
    # `Basic` needs the `Authorization` in front of it, unlike `Bearer`. Its
    # value class has to include `/` and `+` to cover base64, and "basic" is an
    # ordinary English word, so unanchored it eats a path or a slashed phrase:
    # "basic app/models/session works" and "the basic authentication/authorization
    # flow" both redacted before this anchor existed.
    pattern(
      "BASIC_AUTH",
      /basic[ \t]+([A-Za-z0-9+\/=]{16,})/i,
      :value,
      preceded_by: /authorization#{OPTIONAL_QUOTE}[ \t]*[:=][ \t]*#{OPTIONAL_QUOTE}\z/io
    ),
    # `X-API-Key: …` headers — how the catalog passes `${ZIMMER_PROD_API_KEY}`
    # and how Zimmer's own REST API is authenticated.
    pattern("API_KEY_HEADER", /\b(?:x-api-key|api-key|x-auth-token)#{OPTIONAL_QUOTE}[ \t]*[:=][ \t]*#{OPTIONAL_QUOTE}([A-Za-z0-9+\/=_\-]{16,})/io, :value),
    # Credentials embedded in a URL: an authenticated git remote
    # (https://x-access-token:…@github.com) or a database URL.
    pattern("URL_CREDENTIALS", /\bhttps?:\/\/[^:\/\s@"']+:([^@\s\/"']{8,})@/, :value),
    # The userinfo-only form, `https://<token>@github.com/…`, which `gh` and a
    # token-authenticated `git remote` both produce. No colon, so the rule above
    # does not see it. The 20-character floor is what keeps an ordinary
    # `https://user@host` URL out of it.
    pattern("URL_CREDENTIALS", /\bhttps?:\/\/([A-Za-z0-9_\-.~+\/=]{20,})@/, :value),
    pattern(
      "DB_CONNECTION_STRING",
      /\b(?:postgres|postgresql|mysql|mongodb(?:\+srv)?|redis|rediss|amqp|amqps):\/\/[^:\s\/@"']+:([^@\s"']+)@/i,
      :value
    ),
    # The generic catch, last: a name that says "credential" followed
    # immediately by a value that looks like one.
    #
    # Three deliberate choices. The value character class excludes `.`, which is
    # what leaves `apiKey: process.env.FOO` (source code an agent is editing)
    # alone; JWTs have their own pattern above. The name is NOT `\b`-anchored,
    # because the shape that actually shows up is `RAILS_MASTER_KEY=…` and `_`
    # is a word character, so a leading `\b` would miss every
    # SCREAMING_SNAKE_CASE variable there is.
    #
    # And the name is checked *after* the match, not inside it. Leading with an
    # eighteen-way case-insensitive alternation gives the regex engine no literal
    # to seek, so it retries all eighteen at every offset in a multi-megabyte
    # transcript — measured at ~200ms/MB on every poll. Anchoring on `[:=]`
    # followed by a long value narrows a megabyte to a few thousand candidates
    # in ~25ms, and each candidate's name is then confirmed exactly against a
    # 32-character window. Same matches, an order of magnitude cheaper.
    #
    # And the name alone does not settle it. `secret` and `token` are the nouns
    # the cloud CLIs use for the *resource*, so `--secret=<name>` puts a public
    # identifier exactly where this rule expects a credential — which is how a
    # runnable `gcloud secrets versions access` command reached a human as
    # `--secret=[REDACTED:…]` and stopped being runnable (session 6512). The
    # `reject` hook is what tells those two nouns apart from a real assignment,
    # by the shape of what follows them. See REFERENCE_NOUN.
    pattern(
      "ENV_SECRET",
      /[:=][ \t]*#{OPTIONAL_QUOTE}([A-Za-z0-9+\/=_\-]{16,})/o,
      :value,
      preceded_by: /(?:api[_-]?key|apikey|secret[_-]?key|secret|password|passwd|passphrase|access[_-]?token|refresh[_-]?token|id[_-]?token|auth[_-]?token|session[_-]?token|bot[_-]?token|access[_-]?key|private[_-]?key|client[_-]?secret|master[_-]?key|token)#{OPTIONAL_QUOTE}\z/io,
      reject: ->(preceding, value) { REFERENCE_NOUN.match?(preceding) && public_identifier?(value) }
    )
  ].freeze

  # Bounded like the rules above: the BEGIN guard is matched against the whole
  # transcript, and the other two against a whole line.
  PRIVATE_KEY_BEGIN = bounded(/-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP )?PRIVATE KEY-----/)
  PRIVATE_KEY_END = bounded(/-----END (?:RSA |EC |DSA |OPENSSH |PGP )?PRIVATE KEY-----/)
  # A 4096-bit RSA key armors to ~51 body lines; nothing legitimate is longer
  # than this. The cap is what stops a stray `-----BEGIN PRIVATE KEY-----` in
  # prose from opening a block that eats the rest of the transcript.
  MAX_PRIVATE_KEY_BLOCK_LINES = 200
  # How much text one search is handed. A search holds Ruby's interpreter lock from start
  # to finish, so over a 300 MB transcript in one piece each of them stopped every other
  # thread in the process for as long as it ran. Between two blocks they get their turn.
  SCAN_BLOCK_BYTES = 1024 * 1024
  # Base64 armor, or one of the two RFC 1421 header lines an encrypted PEM
  # carries. Only those two names, not any `Word: value` line — a general header
  # rule would let ordinary prose bridge a BEGIN and an END that both appear in
  # running text, which is the exact over-redaction the block walk exists to
  # avoid.
  PRIVATE_KEY_BODY_LINE = bounded(/\A(?:[A-Za-z0-9+\/=]*|(?:Proc-Type|DEK-Info):[ \t]?\S.*)\z/)

  class << self
    # Redact a whole transcript (or any transcript-shaped blob).
    #
    # Line count is preserved exactly, including whether the final line carries
    # a terminator, so the poller's regression/rotation arithmetic is unchanged.
    #
    # @param content [String, nil]
    # @param known [Array<Array(String, String)>] the known-credential set to redact
    #   against, for a caller that records which set its text was redacted under. The one
    #   in force otherwise.
    # @return [String, nil] the redacted content; nil/empty input is returned as-is
    def redact(content, known: nil)
      return content unless content.is_a?(String)
      return content if content.empty?

      out = content
      out = out.scrub("") unless out.valid_encoding?
      # Multi-line PEM armor is the one shape that has to be found by walking
      # lines. Everything after it scans the whole string once per pattern: a
      # transcript is megabytes and is re-read on every poll, so paying per-line
      # call overhead once per pattern per line is not affordable. How
      # unaffordable depends on how long the lines are — measured over 4 MB, 3.1x
      # the whole-string cost at 80 bytes a line, 2.2x at 400, 1.3x at 4 KB, and
      # 1.1x on a real 15.5 MB transcript, whose lines average 3 KB. It is also
      # what .scan_patterns falls back to, where paying it once beats dropping
      # the update.
      out = redact_armored_private_keys(out)

      known ||= known_secrets
      return redact_block(out, known) if out.bytesize <= SCAN_BLOCK_BYTES

      each_block(out).map { |block| redact_block(block, known) }.join
    end

    # The known-credential set, as [value, label] pairs ordered longest-first so
    # a credential that contains another credential as a substring is replaced
    # whole rather than shredded from the inside out.
    #
    # Never memoized into Rails.cache: that store can be Redis, and writing the
    # deployment's credentials into it to make redaction faster would be a
    # strictly worse trade than the one this class exists to make.
    #
    # @return [Array<Array(String, String)>]
    def known_secrets
      cached = cached_known_secrets
      return cached if cached

      # Built OUTSIDE the lock on purpose. The build shells out to the AIR
      # catalog, may make Parameter Store round-trips, and reads three tables;
      # holding the lock across it would park every poller thread calling #read
      # behind one slow secret store. Two threads racing past an expiry both
      # build the same set from the same sources, so the duplicated work is
      # bounded and the result is identical either way — a far better trade than
      # head-of-line blocking the transcript pipeline.
      built = build_known_secrets

      previous = nil
      MUTEX.synchronize do
        previous = @known_secrets
        @known_secrets = built
        @known_secrets_fingerprint = fingerprint_for(built)
        @known_secrets_loaded_at = monotonic_now
      end
      record_known_secrets_change(previous, built)

      built
    end

    # The set in force and its fingerprint, read together so they are of one generation.
    #
    # @return [Array(Array<Array(String, String)>, String)]
    def known_secrets_and_fingerprint
      known_secrets
      MUTEX.synchronize { [ @known_secrets || [], @known_secrets_fingerprint ] }
    end

    # A digest of the known-credential set currently in force.
    #
    # The set is NOT a constant, and anything that reuses an earlier redaction
    # has to account for that. It rebuilds on KNOWN_SECRETS_TTL, and every tier
    # that builds it degrades to "missing" rather than raising when its source is
    # unreachable (see .warn_degraded) — so a credential can be absent from one
    # window and present in the next: a Parameter Store blip, an OAuth token
    # refreshed into `.mcp.json` seconds ago, a database hiccup while the stored
    # tokens are read.
    #
    # Re-scanning the whole transcript on every poll hid that: a value that
    # entered the set late was retroactively redacted out of every earlier line
    # the next time the poll persisted the transcript, which is exactly what
    # "redaction falls back to shape patterns for this window" promises. That
    # still holds under the chunk store (#110): a re-redacted transcript differs
    # from the stored one in the middle rather than extending it, so the write
    # takes the replace path and every chunk is rewritten. Redaction is
    # line-preserving, so the regression guard does not stand in its way.
    # TranscriptRedactionCache stamps its cached prefix with this. When it changes,
    # the prefix is re-scanned if anything that joined or left the set occurs in it,
    # so that self-healing survives prefix reuse.
    #
    # @return [String] a digest of the values and labels in force right now
    def known_secrets_fingerprint
      known_secrets
      MUTEX.synchronize { @known_secrets_fingerprint }
    end

    # Where the first multi-line PEM block still open at the end of the text starts:
    # one that text appended later could close, or could turn out not to be a block.
    #
    # Everything else in .redact is line-decomposable — no pattern can match
    # across a newline — so the multi-line armor walk is the ONLY reason a
    # transcript cannot be redacted a piece at a time. Anything that wants to
    # split the text (TranscriptRedactionCache, which reuses an already-redacted
    # prefix rather than re-scanning it every poll) has to know where that walk
    # could reach across a cut, and the answer lives here rather than in the
    # caller so it stays in step with .redact_armored_private_keys' own rule for
    # what opens a block.
    #
    # An opener is settled, and nothing appended can change what the walk makes of it,
    # once its END line is there, or a line that is not armor, or
    # MAX_PRIVATE_KEY_BLOCK_LINES of lines. Only complete lines settle anything: the
    # last one may still be being written. Text cut anywhere at a line start before the
    # returned offset, and not inside a closed block, redacts the same in two pieces.
    #
    # The escaped-in-JSON form, which carries BEGIN and END on one line, is a
    # PATTERNS entry rather than a block and so does not count as an opener.
    #
    # @param text [String] valid-encoding text; .redact scrubs before the walk
    #   sees anything, and TranscriptRedactionCache scrubs before it asks
    # @return [Integer, nil] byte offset of the opening line, or nil when no block is
    #   open at the end of the text
    def open_private_key_block_start(text)
      return nil unless text.is_a?(String)
      # `String#match?` raises ArgumentError on a broken byte sequence. The
      # conservative answer is "an opener at byte 0", which tells a caller that
      # nothing may be split off — never "no opener", which would let one commit
      # past armor it could not see.
      return 0 unless text.valid_encoding?
      # One literal-prefixed scan (13 ms over 32 MB) skips the walk entirely on
      # the overwhelmingly common transcript that mentions no PEM at all.
      return nil unless holds_private_key_marker?(text)

      offset = 0
      waiting = [] # Openers not settled yet, as [offset, line index].
      text.each_line.with_index do |line, index|
        complete = line.end_with?("\n")
        waiting.shift while waiting.any? && index - waiting.first.last > MAX_PRIVATE_KEY_BLOCK_LINES
        if waiting.any? && complete
          body = line.chomp
          waiting.clear if body.match?(PRIVATE_KEY_END) || !body.match?(PRIVATE_KEY_BODY_LINE)
        end
        waiting << [ offset, index ] if line.match?(PRIVATE_KEY_BEGIN) && !line.match?(PRIVATE_KEY_END)

        offset += line.bytesize
      end
      waiting.first&.first
    end

    # Whether the value Zimmer resolved for variable `name` is on the
    # known-value allowlist, and so must not be redacted. See
    # DEFAULT_ALLOWLISTED_VARIABLES.
    #
    # Public because AirCatalogService#redact_secrets runs its own known-value
    # table over the same secret bundle and has to honour the same list.
    #
    # @param name [String] the variable the value was resolved from
    # @param value [String] the resolved value
    # @return [Boolean]
    def allowlisted?(name, value)
      name = name.to_s
      return false if name.match?(SENSITIVE_KEY) || ZIMMER_API_KEY_VARIABLES.include?(name)

      allowlisted_variables.include?(name) || allowlisted_values.include?(value) ||
        config_setting?(name, value) || account_identifier?(name, value)
    end

    # Whether a variable is a configuration setting rather than a credential:
    # a configuration-shaped name holding a configuration word. Only consulted
    # for a name that is not credential-shaped — see CONFIG_WORD_VALUE and
    # .allowlisted?.
    #
    # @param name [String]
    # @param value [String]
    # @return [Boolean]
    def config_setting?(name, value)
      name.to_s.match?(CONFIG_VARIABLE_NAME) && value.is_a?(String) && value.match?(CONFIG_WORD_VALUE)
    end

    # Whether a variable holds an account identifier rather than a credential:
    # an identifier-shaped name holding a single identifier token. Only
    # consulted for a name that is not credential-shaped — see
    # IDENTIFIER_VARIABLE_NAME and .allowlisted?.
    #
    # @param name [String]
    # @param value [String]
    # @return [Boolean]
    def account_identifier?(name, value)
      return false unless name.to_s.match?(IDENTIFIER_VARIABLE_NAME)
      return false unless value.is_a?(String) && value.match?(IDENTIFIER_VALUE)

      !opaque_identifier?(value)
    end

    # A value too random to be a handle a person chose. See
    # OPAQUE_IDENTIFIER_LENGTH.
    def opaque_identifier?(value)
      value.length >= OPAQUE_IDENTIFIER_LENGTH && !value.include?("@") &&
        value.match?(/[A-Z]/) && value.match?(/[a-z]/) && value.match?(/[0-9]/)
    end

    # @return [Array<String>] the defaults plus ALLOWLIST_VARIABLES_ENV
    def allowlisted_variables
      (DEFAULT_ALLOWLISTED_VARIABLES + allowlist_from_env(ALLOWLIST_VARIABLES_ENV)).uniq
    end

    # @return [Array<String>] ALLOWLIST_VALUES_ENV
    def allowlisted_values
      allowlist_from_env(ALLOWLIST_VALUES_ENV)
    end

    # Drop the cached known-credential set. Used by tests and after a rotation.
    def reset_known_secrets!
      MUTEX.synchronize do
        @known_secrets = nil
        @known_secrets_fingerprint = nil
        @known_secrets_loaded_at = nil
      end
    end

    private

    # How often the set changes, and by how much: counts, never a name or a value. Sent to
    # the log store directly, which takes nothing under WARN from Rails.logger.
    def record_known_secrets_change(previous, current)
      return if previous.nil?

      before = previous.map(&:first)
      now = current.map(&:first)
      added = (now - before).size
      removed = (before - now).size
      return if added.zero? && removed.zero?

      OtelLogsExporter.instance&.enqueue(
        timestamp: Time.now.to_f, severity: "INFO", scope: OtelLogsExporter::LOGGER_SCOPE,
        body: "[TranscriptRedactor] known secrets changed added=#{added} removed=#{removed} total=#{now.size}",
        attributes: {}
      )
    rescue StandardError
      nil # The exporter's queue is closed while the process exits, and a read must still finish.
    end

    def allowlist_from_env(variable)
      ENV.fetch(variable, "").split(",").map(&:strip).reject(&:empty?)
    end

    # Record a variable's resolved value in the known-value table unless it is
    # allowlisted. The first label a value is recorded under wins.
    def remember_variable(values, name, value)
      return unless redactable?(value)
      return if allowlisted?(name, value)

      values[value] ||= "ENV:#{name}"
    end

    def cached_known_secrets
      MUTEX.synchronize do
        return nil if @known_secrets.nil? || @known_secrets_loaded_at.nil?
        return nil if (monotonic_now - @known_secrets_loaded_at) > KNOWN_SECRETS_TTL

        @known_secrets
      end
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Fed incrementally rather than through a joined string: the input is the
    # deployment's credentials, and there is no reason to materialize one more
    # copy of all of them at once to hash it.
    def fingerprint_for(pairs)
      digest = Digest::SHA256.new
      pairs.each do |value, label|
        digest.update(label.to_s)
        digest.update("\0")
        digest.update(value.to_s)
        digest.update("\0")
      end
      digest.hexdigest
    end

    # The two line-decomposable stages, over text that starts at a line start.
    def redact_block(text, known)
      # Exact string search, not a regexp, so no timeout applies here at all.
      known.each do |value, label|
        next unless text.include?(value)

        text = text.gsub(value, marker(label, value))
      end
      scan_patterns(text)
    end

    # The text in pieces of about SCAN_BLOCK_BYTES, each ending where a line does.
    def each_block(text)
      return enum_for(__method__, text) unless block_given?

      start = 0
      while start < text.bytesize
        # From a character boundary: byteindex raises on an offset inside one.
        from = start + text.byteslice(start, SCAN_BLOCK_BYTES).scrub("").bytesize
        newline = from < text.bytesize ? text.byteindex("\n", from) : nil
        finish = newline ? newline + 1 : text.bytesize
        yield text.byteslice(start, finish - start)
        start = finish
      end
    end

    # Run every pattern over the text, and never raise while doing it.
    #
    # SCAN_TIMEOUT is sized so that this path does not fire on any transcript
    # this system has produced. It exists because the alternative — letting
    # `Regexp::TimeoutError` escape — is what #472 was: the poller rescues it,
    # logs an ERROR, and drops the transcript update entirely, so one unscannable
    # line costs the session every message that arrived with it.
    #
    # Two tiers, because the cost is almost never spread evenly. A timeout means
    # one region of the text is pathological, so the first retry re-runs the
    # patterns line by line: every other line is scanned normally and only the
    # offending one is left. That line is then replaced whole. Destroying one
    # line of a transcript is worse than redacting it precisely and better than
    # both of the alternatives, which are dropping the update and emitting a line
    # no pattern was able to finish looking at.
    #
    # Both warnings below repeat on every poll for as long as the transcript
    # holds the line, because the poller re-reads and re-redacts the whole file
    # each time (#477). That is deliberate: a transcript this redactor cannot
    # read is worth saying every time, and WARN is a severity below the one the
    # alert rule watches.
    def scan_patterns(text)
      apply_patterns(text)
    rescue Regexp::TimeoutError => e
      Rails.logger.warn(
        "[TranscriptRedactor] pattern scan exceeded #{SCAN_TIMEOUT}s over #{text.bytesize} bytes " \
        "(#{e.class}); retrying line by line"
      )
      text.lines.map { |line| scan_line(line) }.join
    end

    def apply_patterns(text)
      PATTERNS.reduce(text) { |carry, pattern| apply(pattern, carry) }
    end

    # The terminator is preserved, so the line count survives a line this
    # redactor could not scan exactly as it survives one it could.
    def scan_line(line)
      apply_patterns(line)
    rescue Regexp::TimeoutError
      Rails.logger.warn(
        "[TranscriptRedactor] redacting a #{line.bytesize}-byte line whole: no pattern pass finished within #{SCAN_TIMEOUT}s"
      )
      redacted_line("UNSCANNABLE_LINE", line)
    end

    # Replace the lines of every well-formed multi-line PEM block, one marker
    # per line so the line count is untouched.
    #
    # A block counts only when a BEGIN marker is followed, within
    # MAX_PRIVATE_KEY_BLOCK_LINES, by a matching END marker with nothing but
    # base64 armor in between. Both bounds exist to keep prose that merely
    # *mentions* `-----BEGIN PRIVATE KEY-----` from redacting everything after
    # it — an over-redaction that would be far worse than the leak it prevents.
    #
    # The escaped-in-JSON form of a PEM (one JSONL record carrying `\n`
    # separators) opens and closes on the same line and is handled by the
    # single-line PRIVATE_KEY entry in PATTERNS instead.
    #
    # The BEGIN marker is a rare literal, so the whole walk is skipped with one
    # scan on the overwhelmingly common transcript that has no PEM in it.
    def redact_armored_private_keys(content)
      return content unless holds_private_key_marker?(content)

      lines = content.lines
      armored = Set.new
      index = 0

      while index < lines.length
        line = lines[index]
        unless line.match?(PRIVATE_KEY_BEGIN) && !line.match?(PRIVATE_KEY_END)
          index += 1
          next
        end

        closing = find_private_key_end(lines, index)
        if closing
          armored.merge(index..closing)
          index = closing + 1
        else
          index += 1
        end
      end

      return content if armored.empty?

      lines.each_with_index.map do |source, position|
        armored.include?(position) ? redacted_line(pattern_tier("PRIVATE_KEY"), source) : source
      end.join
    end

    # The only other search handed the whole transcript. PRIVATE_KEY_BEGIN is a
    # literal-prefixed alternation, so the engine seeks `-----BEGIN` rather than
    # trying every offset — 13 ms over 32 MB — and reaching SCAN_TIMEOUT here is
    # not a thing that can happen. It is rescued anyway because the answer on
    # timeout is "walk", not "skip": skipping is the optimization, and skipping
    # when a key IS there would be a leak.
    #
    # The walk's own per-line matches (this constant again, PRIVATE_KEY_END,
    # PRIVATE_KEY_BODY_LINE) are not rescued. They are the same shape — literal
    # prefix, or `\A`-anchored so a non-armor line fails at the first character
    # — and they carry SCAN_TIMEOUT like everything else, so the cap #472 was
    # about cannot reach them. What they do not have is a conservative answer
    # that is the same at all four call sites: "assume a timeout means key
    # material" closes a block at one and opens one at another. Rescuing them
    # would mean four different fallbacks for a case none of them can hit, so
    # the contract stops here — .scan_patterns is what cannot raise.
    def holds_private_key_marker?(content)
      content.match?(PRIVATE_KEY_BEGIN)
    rescue Regexp::TimeoutError
      true
    end

    def find_private_key_end(lines, begin_index)
      last = [ begin_index + MAX_PRIVATE_KEY_BLOCK_LINES, lines.length - 1 ].min

      ((begin_index + 1)..last).each do |index|
        body = lines[index].chomp
        return index if body.match?(PRIVATE_KEY_END)
        return nil unless body.match?(PRIVATE_KEY_BODY_LINE)
      end

      nil
    end

    # A marker answers two questions for the human reading the transcript: WHY
    # did this fire, and HOW MUCH did it take out. A marker that names only the
    # internal rule answers neither, and leaves a reader unable to tell a
    # confirmed credential from a guess (session 6512).
    #
    # The vocabulary, and what each one tells a reader:
    #
    #   [REDACTED:ENV:SLACK_BOT_TOKEN:56ch]  this WAS your SLACK_BOT_TOKEN —
    #                                        the text equalled the value Zimmer
    #                                        resolves for that catalog variable
    #   [REDACTED:OAUTH_TOKEN:88ch]          it equalled an OAuth token Zimmer
    #                                        stores in its own database
    #   [REDACTED:MATCH:GITHUB_TOKEN:40ch]   it merely MATCHED a shape; nobody
    #                                        confirmed it was a live credential
    #   [REDACTED:UNSCANNABLE_LINE:9412ch]   no pattern pass finished on this
    #                                        line, so the line went whole
    #
    # `MATCH:` is the load-bearing part: everything carrying it is a guess, so a
    # reader who recognizes the removed span as a resource name has a marker
    # that agrees with them rather than one asserting a secret was there.
    #
    # The character count is disclosed deliberately. Redaction is defense in
    # depth over material already treated as secret, the label usually implies
    # the length anyway (a `ghp_` token is 40 characters), and the count is what
    # lets a reader recognize their own identifier in the gap.
    def marker(label, removed)
      "[REDACTED:#{label}:#{removed.to_s.length}ch]"
    end

    # Tier 2's label, rendered distinctly from the exact-value tier on purpose.
    # The one place `MATCH:` is spelled, so the line walk and the pattern pass
    # cannot drift apart.
    def pattern_tier(label)
      "MATCH:#{label}"
    end

    def pattern_marker(label, removed)
      marker(pattern_tier(label), removed)
    end

    # Replace the whole line's content while keeping its terminator, so the
    # line count and the "does the last line end in a newline" property survive.
    def redacted_line(label, line)
      terminator = line.end_with?("\r\n") ? "\r\n" : (line.end_with?("\n") ? "\n" : "")
      marker(label, line.delete_suffix(terminator)) + terminator
    end

    # No `match?` guard before the `gsub`: a failed `match?` is a full scan of
    # its own, and on a transcript-sized string it measures *slower* than the
    # `gsub` it was meant to avoid.
    def apply(pattern, text)
      text.gsub(pattern.regexp) do |match|
        found = Regexp.last_match
        preceding = nil

        if pattern.preceded_by
          preceding = preceding_window(text, found, pattern.preceded_by)
          next match if preceding.nil?
        end

        removed = pattern.mode == :value ? found[1] : match
        next match if pattern.mode == :value && placeholder?(removed)
        next match if pattern.reject&.call(preceding, removed)

        if pattern.mode == :value
          replace_capture(found, match, pattern_marker(pattern.label, removed))
        else
          pattern_marker(pattern.label, removed)
        end
      end
    end

    # The text immediately before this match, when it ends with a credential
    # name — and nil when it does not.
    #
    # The WINDOW is returned rather than the name `regexp` matched, because a
    # `reject` has to see the name's left-hand context to judge it: the
    # alternation is unanchored on the left, so its match on `GITHUB_TOKEN`
    # begins at `TOKEN` and the tail alone cannot tell a bare noun from a
    # compound ending in one. See REFERENCE_NOUN.
    #
    # Byte offsets and #byteslice, not MatchData#pre_match and not `text[a...b]`.
    # `pre_match` copies everything before the match — megabytes, once per
    # candidate. A character range is O(1) only in principle: measured over a
    # megabyte of transcript it costs ~5x what the equivalent byteslice does.
    # The window is forced to binary because a byte window can land mid-codepoint;
    # the name patterns are pure ASCII, so matching against binary is exact.
    def preceding_window(text, found, regexp)
      start = found.byteoffset(0).first
      window = text.byteslice([ start - PRECEDING_WINDOW, 0 ].max, [ start, PRECEDING_WINDOW ].min)
      return nil if window.nil? || window.empty?

      window = window.force_encoding(Encoding::BINARY)
      window.match?(regexp) ? window : nil
    end

    # Is this a public resource identifier rather than a credential? See
    # PUBLIC_IDENTIFIER_SHAPE for why each condition is here.
    def public_identifier?(value)
      return false unless value.is_a?(String)
      return false if value.bytesize > PUBLIC_IDENTIFIER_MAX_LENGTH
      return false unless value.match?(PUBLIC_IDENTIFIER_SHAPE)

      segments = value.split(PUBLIC_IDENTIFIER_SEPARATOR)
      return false if segments.length < PUBLIC_IDENTIFIER_MIN_SEGMENTS
      return false if segments.any? { |segment| segment.length > PUBLIC_IDENTIFIER_MAX_SEGMENT }
      return false if segments.any? { |segment| segment.match?(UNPRONOUNCEABLE_UPPER_SEGMENT) }

      wordy = segments.count { |segment| segment.match?(NON_HEX_LETTER) }
      wordy * 2 > segments.length
    end

    # Is this captured value a fill-in-the-blank? See PLACEHOLDER_VALUE. Same
    # length cap as public_identifier?, for the same reason: ENV_SECRET can hand
    # this a multi-megabyte base64 run, and no placeholder is that long.
    def placeholder?(value)
      value.is_a?(String) &&
        value.bytesize <= PUBLIC_IDENTIFIER_MAX_LENGTH &&
        value.match?(PLACEHOLDER_VALUE) &&
        !value.match?(PLACEHOLDER_OPAQUE_NAME)
    end

    # Swap capture group 1 out of `match` by offset rather than by
    # `String#sub`, which would replace the wrong span when the captured value
    # also appears earlier inside the match.
    def replace_capture(match_data, match, replacement)
      start = match_data.begin(1) - match_data.begin(0)
      finish = match_data.end(1) - match_data.begin(0)
      match[0...start] + replacement + match[finish..]
    end

    def build_known_secrets
      values = {}
      collect_catalog_variables(values)
      collect_session_secret_bundle(values)
      collect_zimmer_api_keys(values)
      collect_provider_keys(values)
      collect_sensitive_process_env(values)
      collect_stored_oauth_tokens(values)
      add_escaped_forms(values)
      values.sort_by { |value, _label| -value.length }
    end

    # Every secret SessionEnvFile can write into a clone's `.env`. The scoped
    # subset a given session receives is drawn from this bundle, so covering the
    # whole bundle covers every session's `.env` whatever its scope, including a
    # skill-mentioned `${VAR}` no catalog MCP server declares.
    def collect_session_secret_bundle(values)
      SecretsLoader.all.each { |name, value| remember_variable(values, name, value) }
    rescue StandardError => e
      warn_degraded("session secret bundle", e)
    end

    # Zimmer's own API keys: every `API_KEYS` entry, and the instance key
    # SelfSessionInjector writes into every session's runtime MCP config. See
    # ZIMMER_API_KEY_VARIABLES.
    def collect_zimmer_api_keys(values)
      ApiKey.env_keys.each do |key|
        next unless redactable?(key)

        values[key] ||= "ZIMMER_API_KEY"
      end
      ZIMMER_API_KEY_VARIABLES.each do |name|
        value = resolve_variable(name)
        next unless redactable?(value)

        values[value] ||= "ENV:#{name}"
      end
    rescue StandardError => e
      warn_degraded("Zimmer API keys", e)
    end

    def collect_provider_keys(values)
      # Stripped, because the session's copy is: a key saved with a trailing newline works.
      PROVIDER_KEY_VARIABLES.each { |name| remember_variable(values, name, resolve_variable(name).to_s.strip) }
    rescue StandardError => e
      warn_degraded("provider keys", e)
    end

    # The Rails process's own credential-named environment. See
    # MIN_PROCESS_ENV_SECRET_LENGTH.
    def collect_sensitive_process_env(values)
      ENV.each do |name, value|
        next unless name.match?(SENSITIVE_KEY)
        next unless process_env_secret?(value)

        remember_variable(values, name, value)
      end
    rescue StandardError => e
      warn_degraded("process environment", e)
    end

    def process_env_secret?(value)
      return false unless redactable?(value) && value.valid_encoding?
      return false if value.length < MIN_PROCESS_ENV_SECRET_LENGTH
      return false unless value.match?(/[0-9]/) && value.match?(/[A-Za-z]/)
      return false if value.match?(CONFIG_PATH_VALUE) || value.match?(CONFIG_URL_VALUE)
      return false if value.match?(NAME_LIST_VALUE) && value.split(",").all? { |name| ENV.key?(name) }

      true
    end

    # A transcript is JSONL, so a value that holds a `"` or `\` appears in it
    # JSON-escaped, and an exact match on the raw value would miss it. Covers one
    # level of escaping, which is how a tool result sits in a transcript line.
    #
    # `JSON.generate`, not `#to_json`: ActiveSupport's encoder also escapes `&`,
    # `<` and `>`, which the runtimes' own JSON writers do not, so its form would
    # never match. A value that cannot be encoded is skipped rather than allowed
    # to fail the whole table.
    def add_escaped_forms(values)
      values.to_a.each do |value, label|
        next unless value.valid_encoding?

        escaped = JSON.generate(value)[1..-2]
        values[escaped] ||= label unless escaped == value
      rescue JSON::GeneratorError, EncodingError
        next
      end
    rescue StandardError => e
      warn_degraded("JSON-escaped forms", e)
    end

    # Every `${VAR}` the catalog's MCP servers reference, resolved through the
    # same chain that materializes them into a session's `.mcp.json` /
    # `config.toml`. This is the tier that covers Zimmer-specific credentials
    # (ZIMMER_PROD_API_KEY, STRAD_API_KEY, a 1Password service-account token)
    # whose formats no regex knows.
    def collect_catalog_variables(values)
      names = ServersConfig.all.flat_map { |server| server.required_variables + server.optional_variables }.uniq
      names.each { |name| remember_variable(values, name, resolve_variable(name)) }
    rescue StandardError => e
      warn_degraded("catalog variables", e)
    end

    # Deliberately goes to SecretProviders rather than SecretsInterpolator: the
    # interpolator consults XOauthTokenVendor first, which MINTS a fresh access
    # token as a side effect. Building a redaction table must never spend a
    # credential. X tokens are picked up from the database below instead.
    def resolve_variable(name)
      SecretProviders.chain.get(name)
    rescue StandardError
      # A single unreachable provider must not cost us the rest of the table.
      nil
    end

    # OAuth material Zimmer holds itself. Covers refresh tokens and any
    # provider-specific access token shape the PATTERNS above would miss.
    def collect_stored_oauth_tokens(values)
      each_stored_token do |token|
        next unless redactable?(token)

        values[token] ||= "OAUTH_TOKEN"
      end
    rescue StandardError => e
      warn_degraded("stored OAuth tokens", e)
    end

    def each_stored_token(&block)
      McpOauthCredential.pluck(:access_token, :refresh_token).flatten.each(&block)
      XOauthCredential.pluck(:access_token, :refresh_token).flatten.each(&block)
      ClaudeAccount.pluck(:oauth_config).each do |config|
        deep_sensitive_strings(config).each(&block)
      end
      each_brokered_token(&block)
    end

    # The token broker's parent grants, and every child that has not been
    # expired for more than an hour. Encrypted at rest, so read through the
    # model, which decrypts. Last, and per row: a row that cannot be decrypted
    # costs that row, never the tokens of the sources above.
    def each_brokered_token(&block)
      McpBrokerGrant.find_each do |grant|
        [ grant.access_token, grant.refresh_token ].each(&block)
      rescue ActiveRecord::Encryption::Errors::Base
        next
      end
      McpBrokeredToken.where("expires_at > ?", 1.hour.ago).find_each do |row|
        block.call(row.token)
      rescue ActiveRecord::Encryption::Errors::Base
        next
      end
    end

    # ClaudeAccount#oauth_config is a per-runtime jsonb blob (`credentials_json`
    # for Claude Code, `tokens`/`api_key` for Codex), so it is walked by key name
    # rather than by a fixed path that a runtime change would silently outdate.
    def deep_sensitive_strings(node, found = [], depth = 0)
      return found if depth > MAX_JSON_DEPTH

      case node
      when Hash
        node.each do |key, value|
          if value.is_a?(String) && key.to_s.match?(SENSITIVE_KEY)
            found << value
          else
            deep_sensitive_strings(value, found, depth + 1)
          end
        end
      when Array
        node.each { |value| deep_sensitive_strings(value, found, depth + 1) }
      end
      found
    end

    # A known value only earns exact-match redaction if redacting every
    # occurrence of it cannot plausibly destroy ordinary transcript text.
    def redactable?(value)
      value.is_a?(String) &&
        value.length >= MIN_KNOWN_SECRET_LENGTH &&
        value.match?(/\A\S+\z/) &&
        !value.match?(/\A(?:true|false|null|none|\d+)\z/i)
    end

    def warn_degraded(source, error)
      Rails.logger.warn(
        "[TranscriptRedactor] could not load #{source} (#{error.class}: #{error.message}); " \
        "redaction falls back to shape patterns for this window"
      )
    end
  end
end
