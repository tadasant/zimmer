# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "tmpdir"

class TranscriptRedactorTest < ActiveSupport::TestCase
  setup do
    TranscriptRedactor.reset_known_secrets!
  end

  teardown do
    TranscriptRedactor.reset_known_secrets!
  end

  # --- Credential shapes this system actually handles -----------------------

  # Each entry is [label, a sample of the shape, the redaction label expected].
  # The samples are synthetic but structurally faithful; none is a live value.
  SHAPES = {
    "Anthropic OAuth access token" => [
      "sk-ant-oat01-#{'A1b2C3d4E5' * 4}",
      "ANTHROPIC_OAUTH_TOKEN"
    ],
    "Anthropic OAuth refresh token" => [
      "sk-ant-ort01-#{'Z9y8X7w6V5' * 4}",
      "ANTHROPIC_OAUTH_TOKEN"
    ],
    "Anthropic API key" => [
      "sk-ant-api03-#{'Qq1Ww2Ee3R' * 5}",
      "ANTHROPIC_API_KEY"
    ],
    "OpenAI project key" => [
      "sk-proj-#{'aB3dE6gH9j' * 4}",
      "OPENAI_API_KEY"
    ],
    "OpenRouter key (a PiSessionKeys minted key has the same shape)" => [
      "sk-or-v1-#{'0a1b2c3d4e5f6a7b' * 4}",
      "OPENROUTER_API_KEY"
    ],
    "GitHub personal access token" => [
      "ghp_#{'a1B2c3D4e5' * 4}",
      "GITHUB_TOKEN"
    ],
    "GitHub fine-grained token" => [
      "github_pat_#{'11ABCDEFG0' * 3}",
      "GITHUB_TOKEN"
    ],
    "Slack bot token" => [
      "xoxb-1234567890-1234567890123-#{'AbCdEfGhIj' * 2}",
      "SLACK_TOKEN"
    ],
    "Slack app-level token" => [
      "xapp-1-A012BCDEFGH-1234567890123-#{'0a1b2c3d4e' * 2}",
      "SLACK_APP_TOKEN"
    ],
    "Google API key" => [
      "AIza#{'Sy0aBcDeFg' * 3}HiJkL",
      "GOOGLE_API_KEY"
    ],
    "AWS access key id" => [
      "AKIAIOSFODNN7EXAMPLE",
      "AWS_ACCESS_KEY_ID"
    ],
    "npm token" => [
      "npm_#{'aBcDeFgHiJ' * 4}",
      "NPM_TOKEN"
    ],
    "Zimmer minted API key" => [
      "zmr_#{'0123456789abcdef' * 4}",
      "ZIMMER_API_KEY"
    ],
    "1Password service account token" => [
      "ops_#{'eyJzaWduSW' * 6}",
      "OP_SERVICE_ACCOUNT_TOKEN"
    ],
    "Stripe key" => [
      "sk_live_#{'4eC39HqLyj' * 3}",
      "STRIPE_KEY"
    ],
    "JWT" => [
      "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1gFWFOEjXk",
      "JWT"
    ]
  }.freeze

  SHAPES.each do |description, (sample, label)|
    test "redacts a #{description}" do
      line = %({"type":"user","content":"the value is #{sample}"})

      redacted = TranscriptRedactor.redact(line)

      assert_includes redacted, "[REDACTED:MATCH:#{label}:", "expected a #{label} redaction in: #{redacted}"
      refute_includes redacted, sample
    end

    test "leaves nothing reversible behind for a #{description}" do
      redacted = TranscriptRedactor.redact("value: #{sample}")

      # No run of the original long enough to be useful may survive. 8 is well
      # under any real credential's entropy floor and well over the length of
      # the structural prefixes ("sk-", "ghp_") a reader needs to see.
      leaked = sample.chars.each_cons(8).map(&:join).select { |chunk| redacted.include?(chunk) }
      assert_empty leaked, "redacted output still contains fragments of the secret: #{leaked.first(3)}"
    end
  end

  test "redacts a bearer token but keeps the header readable" do
    redacted = TranscriptRedactor.redact(%(-H "Authorization: Bearer abcdef0123456789abcdef0123456789"))

    assert_includes redacted, "Authorization: Bearer [REDACTED:MATCH:BEARER_TOKEN:32ch]"
    refute_includes redacted, "abcdef0123456789"
  end

  test "redacts an AWS secret access key" do
    redacted = TranscriptRedactor.redact(%(aws_secret_access_key = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"))

    assert_includes redacted, "[REDACTED:MATCH:AWS_SECRET_ACCESS_KEY:40ch]"
    refute_includes redacted, "wJalrXUtnFEMI/K7MDENG"
  end

  test "redacts an X-API-Key header value" do
    redacted = TranscriptRedactor.redact(%({"X-API-Key": "zk_live_9f8e7d6c5b4a39281706"}))

    assert_includes redacted, "[REDACTED:MATCH:API_KEY_HEADER:"
    refute_includes redacted, "9f8e7d6c5b4a39281706"
  end

  test "redacts an Authorization Basic value but not the word basic elsewhere" do
    redacted = TranscriptRedactor.redact(%(-H "Authorization: Basic dXNlcjpwYXNzd29yZDEyMzQ1Ng=="))

    assert_includes redacted, "Basic [REDACTED:MATCH:BASIC_AUTH:"
    refute_includes redacted, "dXNlcjpwYXNzd29yZDEyMzQ1Ng"
  end

  test "redacts a token in the userinfo-only form of a git remote" do
    token = "ghs_abcdefghijklmnopqrstuvwxyz012345"
    redacted = TranscriptRedactor.redact("https://#{token}@github.com/tadasant/zimmer.git")

    refute_includes redacted, token
    assert_includes redacted, "@github.com/tadasant/zimmer.git"
  end

  test "redacts credentials embedded in an authenticated git remote" do
    redacted = TranscriptRedactor.redact("https://x-access-token:ghs_abcdefghijklmnop@github.com/tadasant/zimmer.git")

    refute_includes redacted, "ghs_abcdefghijklmnop"
    assert_includes redacted, "github.com/tadasant/zimmer.git", "the host and repo must survive for debugging"
  end

  test "redacts a database password but keeps scheme, user and host" do
    redacted = TranscriptRedactor.redact("postgres://zimmer:s3cr3t-p4ssw0rd@db.internal:5432/zimmer_production")

    refute_includes redacted, "s3cr3t-p4ssw0rd"
    assert_includes redacted, "postgres://zimmer:"
    assert_includes redacted, "@db.internal:5432/zimmer_production"
  end

  # --- Placeholders are not credentials --------------------------------------

  # The exact shape from session 24427: a walkthrough step telling a human what
  # to fill in. Redacting the blank made the step unreadable and hid nothing.
  WEBSHARE_TEMPLATE = "http://<proxy-username>:<proxy-password-from-your-dashboard>@p.webshare.io:80"

  test "leaves the Webshare proxy template from session 24427 readable" do
    TranscriptRedactor.stub(:known_secrets, []) do
      assert_equal WEBSHARE_TEMPLATE, TranscriptRedactor.redact(WEBSHARE_TEMPLATE)
    end
  end

  # A prompt a human pastes is a `user` record in the same transcript, so it goes
  # through this same redactor. Both encoders: JSON.generate writes `<` raw (as
  # Claude Code's JSONL does), ActiveSupport's to_json writes `\u003c`.
  test "leaves the Webshare template readable when it arrives as a user prompt in a JSONL record" do
    record = { type: "user", message: { role: "user", content: "Set HTTPS_PROXY to #{WEBSHARE_TEMPLATE}" } }
    [ JSON.generate(record), record.to_json ].each do |line|
      TranscriptRedactor.stub(:known_secrets, []) do
        assert_equal line, TranscriptRedactor.redact(line)
      end
    end
  end

  # Every placeholder convention, in the two framings whose value class admits
  # its delimiters. Bearer, X-API-Key and ENV_SECRET exclude `<`, `$`, `{` and
  # `%`, so only the repeated-character filler can reach them — tested below.
  PLACEHOLDER_VALUES = [
    "<proxy-password>",
    "<proxy-password...>",
    "<proxy-password…>",
    "<YOUR_PASSWORD_HERE>",
    "<YourPassword>",
    "${PROXY_PASSWORD}",
    "$PROXY_PASSWORD",
    "$proxy_password",
    "{{proxy_password}}",
    "%PROXY_PASSWORD%",
    "xxxxxxxxxxxxxxxx",
    "****************"
  ].freeze

  PLACEHOLDER_VALUES.each do |value|
    test "leaves a URL credential placeholder alone: #{value}" do
      line = "https://proxyuser:#{value}@proxy.example.com:8080"
      TranscriptRedactor.stub(:known_secrets, []) do
        assert_equal line, TranscriptRedactor.redact(line)
      end
    end

    test "leaves a database URL placeholder alone: #{value}" do
      line = "postgres://zimmer:#{value}@db.internal:5432/zimmer_production"
      TranscriptRedactor.stub(:known_secrets, []) do
        assert_equal line, TranscriptRedactor.redact(line)
      end
    end
  end

  test "leaves a filler value after a credential name alone" do
    [ "password=xxxxxxxxxxxxxxxxxxxx", "api_key: xxxxxxxxxxxxxxxxxxxx", "Authorization: Bearer xxxxxxxxxxxxxxxxxxxxxxxx" ].each do |line|
      TranscriptRedactor.stub(:known_secrets, []) do
        assert_equal line, TranscriptRedactor.redact(line)
      end
    end
  end

  # The counterweight: a placeholder has to BE the whole value, and a value that
  # only resembles one stays redacted.
  NOT_PLACEHOLDERS = {
    "a real password" => "https://user:realtoken123@proxy.example.com",
    "a git remote token" => "https://x-access-token:ghs_abcdefghijklmnop@github.com/tadasant/zimmer.git",
    "angle brackets around part of the value" => "https://user:abc<def>ghi123@proxy.example.com",
    "a mixed-case value behind a dollar sign" => "https://user:$ecretPassw0rd@proxy.example.com",
    "a dollar-brace that is not a variable name" => "https://user:${1nv4lid}@proxy.example.com",
    "a shell default, which is routinely the real password" => "postgres://app:${POSTGRES_PASSWORD:-Zx81kLmq0PqRt}@db:5432/app",
    "an assign-default" => "https://user:${PW:=Hunter2Secret99}@proxy.example.com",
    "an opaque value in angle brackets" => "https://user:<Xk9mQ2vL8pR4tZ>@proxy.example.com",
    "an opaque value in template braces" => "https://user:{{Xk9mQ2vL8pR4tZ}}@proxy.example.com",
    "a slash inside angle brackets" => "redis://default:<k9mqvlprtz/abcdef>@cache:6379",
    "a mixed-case value between percent signs" => "https://user:%Fk9mQ2vL8pR4tZ%@proxy.example.com",
    "a nearly-uniform filler" => "https://user:xxxxxxxxy@proxy.example.com",
    "a database password" => "postgres://zimmer:s3cr3t-p4ssw0rd@db.internal:5432/zimmer_production"
  }.freeze

  NOT_PLACEHOLDERS.each do |name, line|
    test "still redacts #{name}" do
      TranscriptRedactor.stub(:known_secrets, []) do
        refute_equal line, TranscriptRedactor.redact(line)
        assert_includes TranscriptRedactor.redact(line), "[REDACTED:MATCH:"
      end
    end
  end

  test "a full-length token inside angle brackets is still caught by its own shape" do
    token = "ghp_#{'A1b2C3d4E5' * 4}"
    TranscriptRedactor.stub(:known_secrets, []) do
      refute_includes TranscriptRedactor.redact("https://user:<#{token}>@github.com"), token
    end
  end

  test "a placeholder check never runs on a transcript-scale value" do
    huge = "x" * (TranscriptRedactor::PUBLIC_IDENTIFIER_MAX_LENGTH + 1)
    TranscriptRedactor.stub(:known_secrets, []) do
      refute_includes TranscriptRedactor.redact("password=#{huge}"), huge
    end
  end

  test "redacts a named secret value while keeping the name" do
    redacted = TranscriptRedactor.redact(%(RAILS_MASTER_KEY=0123456789abcdef0123456789abcdef))

    assert_includes redacted, "RAILS_MASTER_KEY=[REDACTED:MATCH:ENV_SECRET:32ch]"
  end

  test "redacts a PEM private key escaped inside a JSON string" do
    line = %({"private_key":"-----BEGIN PRIVATE KEY-----\\nMIIEvQIBADANBgkqhkiG9w0BAQ\\n-----END PRIVATE KEY-----\\n"})

    redacted = TranscriptRedactor.redact(line)

    assert_includes redacted, "[REDACTED:"
    refute_includes redacted, "MIIEvQIBADANBgkqhkiG9w0BAQ"
  end

  test "redacts a real multi-line PEM block without changing the line count" do
    content = <<~TEXT
      $ cat ~/.ssh/id_rsa
      -----BEGIN OPENSSH PRIVATE KEY-----
      b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAABlwAAAAdzc2gt
      cnNhAAAAAwEAAQAAAYEAwvUwGkPtHkKGZ7YnQqEXAMPLEEXAMPLEEXAMPLEEXAMPLE
      -----END OPENSSH PRIVATE KEY-----
      $ echo done
    TEXT

    redacted = TranscriptRedactor.redact(content)

    assert_equal content.lines.length, redacted.lines.length
    refute_includes redacted, "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQ"
    assert_includes redacted, "$ cat ~/.ssh/id_rsa"
    assert_includes redacted, "$ echo done"
    assert_equal 4, redacted.lines.count { |line| line.start_with?("[REDACTED:MATCH:PRIVATE_KEY:") }
  end

  test "an unclosed BEGIN marker in prose does not swallow the rest of the transcript" do
    content = <<~TEXT
      The file should start with -----BEGIN PRIVATE KEY----- and then the body.
      Here is the next thing I did, which must survive.
      And another line of ordinary output.
    TEXT

    redacted = TranscriptRedactor.redact(content)

    assert_includes redacted, "Here is the next thing I did, which must survive."
    assert_includes redacted, "And another line of ordinary output."
  end

  # --- Ordinary transcript content must survive intact ----------------------

  ORDINARY = [
    %({"type":"assistant","message":{"content":[{"type":"text","text":"I'll update the README next."}]}}),
    %({"type":"tool_use","id":"toolu_01A09q90qw90lq917835lq9","name":"Read","input":{"file_path":"/app/models/session.rb"}}),
    %(  const apiKey = process.env.ANTHROPIC_API_KEY;),
    %(export ANTHROPIC_API_KEY=$SOME_OTHER_VAR),
    %(commit 98fdded1c2b3a4e5f60718293a4b5c6d7e8f9012 (HEAD -> main)),
    %(  Failures: 0, Errors: 0, Skips: 3 — finished in 41.882714s),
    %(diff --git a/app/services/open_transcript.rb b/app/services/open_transcript.rb),
    %(See https://docs.zimmer.tadasant.com/sessions/transcripts/ for the pipeline diagram.),
    %(The password field should be validated for presence before save.),
    # Hyphenated prose containing "risk-": the `sk-` key patterns must not fire
    # mid-token. Without a left boundary these redact to "ri[REDACTED:…]".
    %(we discussed risk-assessment-frameworks and risk-management-and-oversight),
    %(  modified:   docs/risk-mitigation-strategy-notes.md),
    %(task-sk-something-else-entirely-here),
    # "basic" is an English word and its value class must include `/` for base64,
    # so the Basic-auth rule has to be anchored on the Authorization header.
    %(basic app/models/session works, as does the basic authentication/authorization flow),
    # A URL with an ordinary username and no credential must survive.
    %(git remote add origin https://tadasant@github.com/tadasant/zimmer.git)
  ].freeze

  ORDINARY.each_with_index do |line, index|
    test "leaves ordinary transcript content ##{index} untouched" do
      # Stubbed empty so this asserts only what the shape patterns do. Otherwise
      # the assertion silently depends on fixture credential values
      # (claude_accounts.yml) not colliding with the sample text.
      TranscriptRedactor.stub(:known_secrets, []) do
        assert_equal line, TranscriptRedactor.redact(line)
      end
    end
  end

  test "leaves a whole ordinary transcript byte-identical" do
    content = ORDINARY.join("\n") + "\n"

    TranscriptRedactor.stub(:known_secrets, []) do
      assert_equal content, TranscriptRedactor.redact(content)
    end
  end

  # --- Resource names are not credentials ------------------------------------

  # The literal string and the literal command line from the incident. An
  # orchestrator session handed a human this command to run and the redactor
  # blanked the `--secret=` argument, so the instruction identified no secret
  # and the human could not run it. The value is the NAME of a Secret Manager
  # secret — what `gcloud secrets list` prints to anyone with read access on the
  # project. The credential is the version's payload, which was never in the
  # message.
  SECRET_RESOURCE_NAME = "strad-prod-mcp-google-sheets-owner-ro-static-google-ada4ec8f"
  GCLOUD_ACCESS_COMMAND = <<~COMMAND
    gcloud secrets versions access latest --project=strad-secrets-prod \\
      --secret=#{SECRET_RESOURCE_NAME}
  COMMAND

  test "leaves a Secret Manager resource name in a gcloud command runnable" do
    TranscriptRedactor.stub(:known_secrets, []) do
      assert_equal GCLOUD_ACCESS_COMMAND, TranscriptRedactor.redact(GCLOUD_ACCESS_COMMAND)
    end
  end

  # The nouns the cloud CLIs use for the resource, in the framings they actually
  # appear in. Every value here is an identifier a `list` call hands out.
  # Every entry must be one the rule WOULD match — a credential noun followed
  # immediately by `:` or `=` and a long enough value. A framing with a space
  # after the noun (`kubectl create secret generic NAME`) never reached the rule
  # in the first place and would pass with the whole guard deleted.
  PUBLIC_IDENTIFIERS = [
    %(gcloud secrets versions access latest --secret=strad-prod-mcp-google-sheets-owner-ro),
    %(--secret=projects/strad-secrets-prod/secrets/google-sheets-ro/versions/latest),
    %(https://console.cloud.google.com/security/secret-manager?secret=strad-prod-mcp-google-sheets),
    %(vault kv get -format=json secret=strad-prod-google-sheets-ro),
    %(  secret: zimmer-production-tls-certificate),
    %({"token": "github-actions-deploy-workflow"}),
    # Secrets named after the environment variable they feed: a lowercase
    # prefix and one trailing UPPER_SNAKE run, or the UPPER_SNAKE name alone.
    %(--secret=projects/example-project/secrets/STRAD_STAGING_TOKENS),
    %(gcloud secrets versions access latest --secret=STRAD_ADMIN_BOOTSTRAP_TOKEN),
    %(  secret: prod/DATABASE_URL_READONLY)
  ].freeze

  # The command from the incident, as written in a walkthrough handed to a
  # human: the bootstrap token's Secret Manager name came back as
  # `--secret=[REDACTED:MATCH:ENV_SECRET:35ch]` (session 29971). Strad names
  # its staging secrets `strad-staging-<ENV_VAR_NAME>`, so the value is a
  # lowercase prefix ending in the variable's UPPER_SNAKE name.
  ENV_NAMED_SECRET_COMMAND =
    "gcloud secrets versions access latest --secret=strad-staging-ADMIN_BOOTSTRAP_TOKEN --project=example-project | pbcopy"

  test "leaves a secret named after its environment variable runnable" do
    assert_equal 35, "strad-staging-ADMIN_BOOTSTRAP_TOKEN".length

    TranscriptRedactor.stub(:known_secrets, []) do
      assert_equal ENV_NAMED_SECRET_COMMAND, TranscriptRedactor.redact(ENV_NAMED_SECRET_COMMAND)
    end
  end

  PUBLIC_IDENTIFIERS.each_with_index do |line, index|
    test "leaves public identifier ##{index} untouched" do
      TranscriptRedactor.stub(:known_secrets, []) do
        assert_equal line, TranscriptRedactor.redact(line)
      end
    end
  end

  # The counterweight. Narrowing the two ambiguous nouns must not open a hole in
  # any of these, and the second half of the list is deliberately adversarial:
  # values that are lowercase and hyphenated, like an identifier, but are real
  # credential formats.
  # Each entry under "isolates" fails exactly ONE condition of
  # `public_identifier?` and satisfies every other, so deleting that condition
  # makes the case leak. A fixture that fails two conditions proves nothing
  # about either.
  STILL_REDACTED = {
    "an opaque value after a bare SECRET=" => "SECRET=aB3xK9mQ2pL7vR4tY8nW",
    "a hex value after a bare secret=" => "secret=0123456789abcdef0123456789abcdef",
    "a value noun is never excused: client_secret" => %({"client_secret": "configured-client-secret"}),
    "a value noun is never excused: password" => "password=correct-horse-battery-staple",
    "a value noun is never excused: api_key" => "api_key: my-team-service-account",
    # A compound ENDING in a bare noun is a value noun too. `preceded_by` is
    # unanchored on the left, so its match on `GITHUB_TOKEN` starts at `TOKEN`;
    # judging that tail alone would excuse every one of these.
    "a compound ending in token: GITHUB_TOKEN" => "GITHUB_TOKEN=my-github-deploy-token-value",
    "a compound ending in secret: WEBHOOK_SECRET" => "WEBHOOK_SECRET=tinsel-baffle-unroll-frisky",
    "a compound ending in secret: JWT_SECRET" => "JWT_SECRET=change-me-in-production-now",
    "a compound ending in secret: SLACK_SIGNING_SECRET" => "SLACK_SIGNING_SECRET=abc-def-ghi-jkl-mno-pqr",
    "a compound ending in token: api_token" => "api_token=my-service-account-token",
    "a camelCase compound: apiToken" => %({"apiToken": "my-service-account-token"}),
    # Isolates the wordiness condition: lowercase, 5 segments, all short.
    "isolates wordiness: a UUID session token" => "token=550e8400-e29b-41d4-a716-446655440000",
    "isolates wordiness: a hyphen-grouped hex key" => "secret=deadbeef-cafe-f00d-babe-0ff1ce5dead",
    # Isolates the lowercase condition: 4 segments, all short, all wordy.
    "isolates case: an uppercase segment" => "secret=Prod-Api-Key-Store",
    # Isolates the three-segment floor: lowercase, short, wordy.
    "isolates the segment floor: two segments" => "secret=alphabet-charlies",
    # Isolates MAX_SEGMENT: lowercase, 3 segments, wordy, one segment over 12.
    "isolates max segment: a long opaque tail" => "secret=prod-api-abcdefghijklmnopqrst",
    # The UPPER_SNAKE tail is a carve-out for env-var names, not for upper case.
    # A value noun still never reaches the shape test, whatever the case.
    "a value noun is never excused: client_secret with an env-var-shaped value" => "client_secret=STRAD_ADMIN_BOOTSTRAP_TOKEN",
    "a compound ending in secret, env-var-shaped value: WEBHOOK_SECRET" => "WEBHOOK_SECRET=STRAD_ADMIN_BOOTSTRAP_TOKEN",
    # Each of these fails exactly one condition and satisfies the rest.
    # Isolates env-var spelling: upper segments joined by hyphens, licence-key style.
    "isolates env-var spelling: an upper group joined by hyphens" => "secret=ABCD-EFGH-IJKL-MNOP",
    # Isolates position: the upper run must come last.
    "isolates position: an upper run before a lowercase segment" => "secret=prod-KEYS-store-name",
    # Isolates case within a segment: mixed case inside the upper run.
    "isolates case: a mixed-case segment in the upper run" => "secret=strad-staging-ADMIN_Bootstrap_TOKEN",
    # Isolates wordiness, upper case: underscore-grouped hex has no letter in [G-Z].
    "isolates wordiness: an underscore-grouped upper hex key" => "secret=DEAD_BEEF_CAFE_FACE",
    # Isolates the segment floor, upper case: two segments, short, wordy.
    "isolates the segment floor: two upper segments" => "secret=ADMIN_BOOTSTRAPS",
    # Isolates MAX_SEGMENT, upper case: one segment over 12.
    "isolates max segment: a long opaque upper tail" => "secret=prod-api-ABCDEFGHIJKLMNOPQRST",
    # Isolates letters-or-digits: a base32 TOTP secret grouped with `_`. Every
    # group but the first mixes letters and digits; nothing else fails.
    "isolates letters-or-digits: an underscore-grouped base32 secret" => "secret=JBSE_Y3DP_EHPK_3PXP",
    "isolates letters-or-digits: an underscore-grouped alphanumeric key" => "SECRET=K7QW_M3ZP_X9RT_V2LN",
    # Isolates pronounceable: letter-only random groups, wordy, short, one with
    # no vowel.
    "isolates pronounceable: a vowelless letter group" => "token=QWRT_BAKE_LOVE_MANE"
  }.freeze

  STILL_REDACTED.each do |description, line|
    test "still redacts #{description}" do
      TranscriptRedactor.stub(:known_secrets, []) do
        redacted = TranscriptRedactor.redact(line)

        assert_includes redacted, "[REDACTED:MATCH:", "expected a redaction in: #{redacted}"
        assert_equal line.split(/[:=]/, 2).first, redacted.split(/[:=]/, 2).first,
          "the name must survive so the redaction stays readable"
      end
    end
  end

  # The shape test is never handed a long string, because the transcript this
  # file is otherwise built around can put megabytes after a `token=`. The
  # segment repeated here ("prod") satisfies every OTHER condition, so these two
  # isolate the length cap rather than passing for an unrelated reason.
  test "an over-long identifier-shaped value is still redacted rather than scanned" do
    oversized = ([ "prod" ] * 80).join("-")
    assert_operator oversized.length, :>, TranscriptRedactor::PUBLIC_IDENTIFIER_MAX_LENGTH

    TranscriptRedactor.stub(:known_secrets, []) do
      assert_includes TranscriptRedactor.redact("token=#{oversized}"), "[REDACTED:MATCH:ENV_SECRET:"
    end
  end

  test "the same value under the cap is recognized as an identifier" do
    under = ([ "prod" ] * 51).join("-")
    assert_operator under.length, :<=, TranscriptRedactor::PUBLIC_IDENTIFIER_MAX_LENGTH
    line = "token=#{under}"

    TranscriptRedactor.stub(:known_secrets, []) do
      assert_equal line, TranscriptRedactor.redact(line)
    end
  end

  # --- A marker a human can act on ------------------------------------------

  # The incident's second half: `[REDACTED:ENV_SECRET]` named an internal rule
  # and said nothing about what was removed, so a reader could not tell a
  # confirmed credential from a guess. The tier has to be legible from the
  # marker alone.
  test "an exact known value is marked with the variable it was" do
    TranscriptRedactor.stub(:known_secrets, [ [ "zmr-8f3a91b0c7d24e65", "ENV:STRAD_API_KEY" ] ]) do
      assert_equal "[REDACTED:ENV:STRAD_API_KEY:20ch]", TranscriptRedactor.redact("zmr-8f3a91b0c7d24e65")
    end
  end

  test "a shape match is marked as a match rather than as a confirmed credential" do
    TranscriptRedactor.stub(:known_secrets, []) do
      redacted = TranscriptRedactor.redact("ghp_#{'a1B2c3D4e5' * 4}")

      assert_equal "[REDACTED:MATCH:GITHUB_TOKEN:44ch]", redacted
    end
  end

  test "every marker carries the length of what it stood in for" do
    TranscriptRedactor.stub(:known_secrets, []) do
      redacted = TranscriptRedactor.redact("SECRET=aB3xK9mQ2pL7vR4tY8nW")

      assert_equal "SECRET=[REDACTED:MATCH:ENV_SECRET:20ch]", redacted
    end
  end

  # A marker that still looked like a credential to a later pattern would be
  # re-redacted on the next poll, and the transcript would drift on every pass.
  test "a marker is not itself redactable" do
    TranscriptRedactor.stub(:known_secrets, []) do
      once = TranscriptRedactor.redact("SECRET=aB3xK9mQ2pL7vR4tY8nW
token=#{'Zz9' * 12}
")

      assert_equal once, TranscriptRedactor.redact(once)
    end
  end

  # --- Structural invariants the transcript pipeline depends on -------------

  test "preserves line count and the trailing-newline property" do
    with_newline = "a\nsk-ant-oat01-#{'A1b2C3d4E5' * 4}\nb\n"
    without_newline = "a\nsk-ant-oat01-#{'A1b2C3d4E5' * 4}\nb"

    assert_equal 3, TranscriptRedactor.redact(with_newline).lines.length
    assert TranscriptRedactor.redact(with_newline).end_with?("\n")

    assert_equal 3, TranscriptRedactor.redact(without_newline).lines.length
    refute TranscriptRedactor.redact(without_newline).end_with?("\n")
  end

  test "keeps every redacted line valid JSON" do
    line = %({"type":"user","content":"key sk-ant-api03-#{'Qq1Ww2Ee3R' * 5} here"})

    parsed = JSON.parse(TranscriptRedactor.redact(line))

    assert_includes parsed["content"], "[REDACTED:MATCH:ANTHROPIC_API_KEY:"
  end

  test "is idempotent" do
    content = "token: #{'a1b2c3d4e5' * 4}\nBearer #{'f6g7h8i9j0' * 4}\n"

    once = TranscriptRedactor.redact(content)

    assert_equal once, TranscriptRedactor.redact(once)
  end

  test "passes nil and empty content through" do
    assert_nil TranscriptRedactor.redact(nil)
    assert_equal "", TranscriptRedactor.redact("")
  end

  test "survives invalid UTF-8 without raising" do
    content = "ok\n\xC3\x28 sk-ant-oat01-#{'A1b2C3d4E5' * 4}\n".dup.force_encoding("UTF-8")

    redacted = TranscriptRedactor.redact(content)

    assert_includes redacted, "[REDACTED:MATCH:ANTHROPIC_OAUTH_TOKEN:"
  end

  # --- Known-value redaction ------------------------------------------------

  test "redacts an exact known secret value with no recognizable shape" do
    value = "zmr-8f3a91b0c7d24e65"
    TranscriptRedactor.stub(:known_secrets, [ [ value, "ENV:STRAD_API_KEY" ] ]) do
      redacted = TranscriptRedactor.redact(%(curl -H "X-Custom: #{value}" https://strad.example.com))

      assert_includes redacted, "[REDACTED:ENV:STRAD_API_KEY:20ch]"
      refute_includes redacted, value
    end
  end

  test "redacts the longest known value first when one contains another" do
    known = [ [ "abcdefghijkl-mnopqrstuvwx", "ENV:LONG" ], [ "abcdefghijkl", "ENV:SHORT" ] ]

    TranscriptRedactor.stub(:known_secrets, known) do
      assert_equal "[REDACTED:ENV:LONG:25ch]", TranscriptRedactor.redact("abcdefghijkl-mnopqrstuvwx")
    end
  end

  test "known secrets resolve from the catalog's MCP variables" do
    server = ServersConfig::Server.new("fake", { "type" => "stdio", "env" => { "TOKEN" => "${FAKE_SECRET_VAR}" } })

    ServersConfig.stub(:all, [ server ]) do
      SecretProviders.chain.stub(:get, ->(name) { name == "FAKE_SECRET_VAR" ? "s3cret-value-not-a-shape" : nil }) do
        TranscriptRedactor.reset_known_secrets!

        assert_includes TranscriptRedactor.known_secrets, [ "s3cret-value-not-a-shape", "ENV:FAKE_SECRET_VAR" ]
      end
    end
  end

  test "known secrets skip values too short or too ambiguous to redact safely" do
    server = ServersConfig::Server.new("fake", {
      "type" => "stdio",
      "env" => { "A" => "${SHORT_VAR}", "B" => "${BOOL_VAR}", "C" => "${SPACED_VAR}" }
    })
    values = { "SHORT_VAR" => "abc123", "BOOL_VAR" => "true", "SPACED_VAR" => "not a secret at all" }

    ServersConfig.stub(:all, [ server ]) do
      SecretProviders.chain.stub(:get, ->(name) { values[name] }) do
        TranscriptRedactor.reset_known_secrets!

        assert_empty TranscriptRedactor.known_secrets.map(&:first) & values.values
      end
    end
  end

  test "known secrets include OAuth tokens Zimmer stores itself" do
    ClaudeAccount.create!(
      email: "redaction-test@example.com",
      runtime: "claude_code",
      oauth_config: {
        "credentials_json" => {
          "claudeAiOauth" => {
            "accessToken" => "opaque-access-token-value-0001",
            "refreshToken" => "opaque-refresh-token-value-0002",
            "subscriptionType" => "redaction-test-subscription-tier"
          }
        }
      }
    )

    TranscriptRedactor.reset_known_secrets!
    values = TranscriptRedactor.known_secrets.map(&:first)

    assert_includes values, "opaque-access-token-value-0001"
    assert_includes values, "opaque-refresh-token-value-0002"
    refute_includes values, "redaction-test-subscription-tier",
      "a field whose key does not name a credential must not be pulled into the table"
  end

  test "a failing secret source degrades to shape patterns instead of raising" do
    ServersConfig.stub(:all, ->(*) { raise ParameterStore::StoreError.new("store unreachable", 503) }) do
      TranscriptRedactor.reset_known_secrets!

      redacted = TranscriptRedactor.redact("sk-ant-oat01-#{'A1b2C3d4E5' * 4}")

      assert_includes redacted, "[REDACTED:MATCH:ANTHROPIC_OAUTH_TOKEN:"
    end
  end

  # --- A session printing its own injected MCP config ----------------------
  #
  # Sessions 28990 and 28991 `cat`ed the runtime MCP config Zimmer wrote into
  # their clone, and the credentials in it reached the stored transcript. These
  # tests rebuild that config from fixture values (none is a live credential)
  # and run the agent's tool result through the same entry point the transcript
  # poller uses.

  INJECTED_ZIMMER_KEY = "fixture0zimmer0instance0key0a1b2c3d4e5f6"
  INJECTED_API_KEYS_ENTRY = "fixture0api0keys0entry0f6e5d4c3b2a1"
  INJECTED_STRAD_TOKEN = "fixture:strad:token:0011223344556677"
  INJECTED_SKILL_SECRET = "fixture/skill/secret/8899aabbccdd"

  # The config as Zimmer writes it: the self-session entry from the real
  # SelfSessionInjector, a catalog server carrying a bearer token, and a stdio
  # server carrying a value in its env table.
  def injected_mcp_config
    interpolator = Object.new
    interpolator.define_singleton_method(:get_env_value) do |name|
      name == "ZIMMER_PROD_API_KEY" ? INJECTED_ZIMMER_KEY : "https://zimmer.example.test"
    end
    injector = SelfSessionInjector.new(env: "production", secrets_interpolator: interpolator)
    injector.stubs(:self_target).returns(base_url: "https://zimmer.example.test", api_key: INJECTED_ZIMMER_KEY)

    JSON.pretty_generate(
      "mcpServers" => {
        "zimmer-self-session" => {
          "type" => "http",
          "url" => injector.endpoint_url(tool_groups: "self_session", session_id: 1),
          "headers" => injector.headers
        },
        "strad" => {
          "type" => "http",
          "url" => "https://strad.example.test/mcp",
          "headers" => { "Authorization" => "Bearer #{INJECTED_STRAD_TOKEN}" }
        },
        "zimmer-admin" => {
          "type" => "http",
          "url" => "https://zimmer.example.test/mcp",
          "headers" => { "X-API-Key" => INJECTED_API_KEYS_ENTRY }
        },
        "local-tool" => {
          "type" => "stdio",
          "command" => "npx",
          "env" => { "SKILL_SECRET" => INJECTED_SKILL_SECRET }
        }
      }
    )
  end

  # One Claude Code transcript event whose tool result is `cat .mcp.json`: the
  # file's text sits JSON-escaped inside a string, which is the shape the
  # header patterns used to miss.
  def transcript_of_cat(file_text)
    JSON.generate(
      "type" => "user",
      "message" => { "role" => "user", "content" => [
        { "type" => "tool_result", "tool_use_id" => "toolu_fixture", "content" => file_text }
      ] }
    ) + "\n"
  end

  def with_injected_secret_sources(&block)
    ServersConfig.stubs(:all).returns([])
    SecretsLoader.stubs(:all).returns("SKILL_SECRET" => INJECTED_SKILL_SECRET, "STRAD_API_KEY" => INJECTED_STRAD_TOKEN)
    SecretProviders.chain.stubs(:get).returns(nil)
    SecretProviders.chain.stubs(:get).with("ZIMMER_PROD_API_KEY").returns(INJECTED_ZIMMER_KEY)
    ApiKey.stubs(:env_keys).returns([ INJECTED_API_KEYS_ENTRY ])
    TranscriptRedactor.reset_known_secrets!
    block.call
  end

  test "a session printing its own injected MCP config yields a transcript with every injected credential redacted" do
    with_injected_secret_sources do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "session.jsonl")
        File.write(path, transcript_of_cat(injected_mcp_config))

        redacted = ClaudeTranscriptSource.new(file_system: RealFileSystemAdapter.new).read(path)

        [ INJECTED_ZIMMER_KEY, INJECTED_API_KEYS_ENTRY, INJECTED_STRAD_TOKEN, INJECTED_SKILL_SECRET ].each do |value|
          refute_includes redacted, value
        end
        assert_includes redacted, "[REDACTED:ENV:ZIMMER_PROD_API_KEY:"
        assert_includes redacted, "[REDACTED:ZIMMER_API_KEY:"
        assert_includes redacted, "[REDACTED:ENV:STRAD_API_KEY:"
        assert_includes redacted, "[REDACTED:ENV:SKILL_SECRET:"
        assert JSON.parse(redacted), "redaction must leave the event parseable"
      end
    end
  end

  test "known secrets include Zimmer's own API keys and the session secret bundle" do
    with_injected_secret_sources do
      known = TranscriptRedactor.known_secrets.to_h

      assert_equal "ENV:ZIMMER_PROD_API_KEY", known[INJECTED_ZIMMER_KEY]
      assert_equal "ZIMMER_API_KEY", known[INJECTED_API_KEYS_ENTRY]
      assert_equal "ENV:STRAD_API_KEY", known[INJECTED_STRAD_TOKEN]
      assert_equal "ENV:SKILL_SECRET", known[INJECTED_SKILL_SECRET]
    end
  end

  # --- The known-value allowlist --------------------------------------------
  #
  # Session 29283's status summary turned a session link into
  # `[REDACTED:ENV:ZIMMER_PROD_BASE_URL:27ch]/sessions/N`: the base URL sat in the
  # secret bundle, so tier 1 matched it like a credential. It is public.

  ALLOWLIST_BASE_URL = "https://zimmer.example.test"
  ALLOWLIST_WEBHOOK = "https://zimmer.example.test/hooks/fixture0webhook0path0a1b2"

  def with_bundle(bundle, env: {})
    SecretsLoader.stubs(:all).returns(bundle)
    ServersConfig.stubs(:all).returns([])
    SecretProviders.chain.stubs(:get).returns(nil)
    ApiKey.stubs(:env_keys).returns([])
    original = env.keys.to_h { |name| [ name, ENV[name] ] }
    env.each { |name, value| ENV[name] = value }
    TranscriptRedactor.reset_known_secrets!
    yield
  ensure
    original&.each do |name, value|
      if value.nil?
        ENV.delete(name)
      else
        ENV[name] = value
      end
    end
  end

  test "the instance's base URL is never redacted, so session links survive" do
    with_bundle({ "ZIMMER_PROD_BASE_URL" => ALLOWLIST_BASE_URL, "STRAD_API_KEY" => INJECTED_STRAD_TOKEN }) do
      text = "See #{ALLOWLIST_BASE_URL}/sessions/29284 (token #{INJECTED_STRAD_TOKEN})"

      assert_equal "See #{ALLOWLIST_BASE_URL}/sessions/29284 (token [REDACTED:ENV:STRAD_API_KEY:#{INJECTED_STRAD_TOKEN.length}ch])",
        TranscriptRedactor.redact(text)
      refute TranscriptRedactor.known_secrets.to_h.key?(ALLOWLIST_BASE_URL)
    end
  end

  test "the base URL is allowlisted when it comes from the catalog's variables too" do
    server = ServersConfig::Server.new("fake", {
      "type" => "http",
      "url" => "${ZIMMER_STAGING_BASE_URL}/mcp",
      "headers" => { "X-Hook" => "${FIXTURE_HOOK_URL}" }
    })
    with_bundle({}) do
      ServersConfig.stubs(:all).returns([ server ])
      SecretProviders.chain.stubs(:get).with("ZIMMER_STAGING_BASE_URL").returns(ALLOWLIST_BASE_URL)
      SecretProviders.chain.stubs(:get).with("FIXTURE_HOOK_URL").returns(ALLOWLIST_WEBHOOK)
      TranscriptRedactor.reset_known_secrets!
      known = TranscriptRedactor.known_secrets.to_h

      assert_equal "ENV:FIXTURE_HOOK_URL", known[ALLOWLIST_WEBHOOK], "the catalog collector ran"
      refute known.key?(ALLOWLIST_BASE_URL)
      assert_equal "#{ALLOWLIST_BASE_URL}/sessions/1", TranscriptRedactor.redact("#{ALLOWLIST_BASE_URL}/sessions/1")
    end
  end

  test "a credential that contains the allowlisted base URL is still redacted whole" do
    with_bundle({ "ZIMMER_PROD_BASE_URL" => ALLOWLIST_BASE_URL, "FIXTURE_WEBHOOK_URL" => ALLOWLIST_WEBHOOK }) do
      redacted = TranscriptRedactor.redact("posting to #{ALLOWLIST_WEBHOOK} from #{ALLOWLIST_BASE_URL}/sessions/7")

      assert_equal "posting to [REDACTED:ENV:FIXTURE_WEBHOOK_URL:#{ALLOWLIST_WEBHOOK.length}ch] from #{ALLOWLIST_BASE_URL}/sessions/7",
        redacted
    end
  end

  test "credentials embedded in a URL on the allowlisted host are still redacted" do
    with_bundle({ "ZIMMER_PROD_BASE_URL" => ALLOWLIST_BASE_URL }) do
      redacted = TranscriptRedactor.redact("curl https://agent:fixture0password0x9@zimmer.example.test/api/v1/sessions")

      refute_includes redacted, "fixture0password0x9"
      assert_includes redacted, "[REDACTED:MATCH:URL_CREDENTIALS:"
    end
  end

  test "the allowlist extends by variable name and by literal value through the environment" do
    bundle = {
      "FIXTURE_DOCS_URL" => "https://docs.fixture.example.test",
      "FIXTURE_STATUS_URL" => "https://status.fixture.example.test",
      "FIXTURE_OTHER_URL" => "https://other.fixture.example.test"
    }
    env = {
      TranscriptRedactor::ALLOWLIST_VARIABLES_ENV => " FIXTURE_DOCS_URL , ",
      TranscriptRedactor::ALLOWLIST_VALUES_ENV => "https://status.fixture.example.test"
    }
    with_bundle(bundle, env: env) do
      known = TranscriptRedactor.known_secrets.to_h

      refute known.key?("https://docs.fixture.example.test"), "allowlisted by name"
      refute known.key?("https://status.fixture.example.test"), "allowlisted by value"
      assert_equal "ENV:FIXTURE_OTHER_URL", known["https://other.fixture.example.test"], "not on the list"
    end
  end

  # #1603: a mode word sat in the secret bundle under GITHUB_TRIGGER_INGEST_MODE,
  # and exact-matching it rewrote an MCP tool name that spelled the same word
  # into one the API rejects.
  test "a configuration word under a non-credential name is not a known secret, so tool names survive" do
    bundle = {
      "GITHUB_TRIGGER_INGEST_MODE" => "webhook_rehearsal",
      "FIXTURE_DEPLOY_REGION" => "production-primary",
      "STRAD_API_KEY" => INJECTED_STRAD_TOKEN
    }
    with_bundle(bundle) do
      known = TranscriptRedactor.known_secrets.to_h
      refute known.key?("webhook_rehearsal")
      refute known.key?("production-primary")
      assert_equal "ENV:STRAD_API_KEY", known[INJECTED_STRAD_TOKEN], "the bundle collector ran"

      line = %({"type":"tool_use","name":"mcp__zimmer__compare_github_webhook_rehearsal","input":{"mode":"webhook_rehearsal"}})
      assert_equal line, TranscriptRedactor.redact(line)
    end
  end

  test "a configuration word from the catalog's variables is not a known secret either" do
    server = ServersConfig::Server.new("fake", {
      "type" => "http", "url" => "https://mcp.example.test/mcp", "headers" => { "X-Mode" => "${FIXTURE_INGEST_MODE}" }
    })
    with_bundle({}) do
      ServersConfig.stubs(:all).returns([ server ])
      SecretProviders.chain.stubs(:get).with("FIXTURE_INGEST_MODE").returns("webhook_rehearsal")
      TranscriptRedactor.reset_known_secrets!

      refute TranscriptRedactor.known_secrets.to_h.key?("webhook_rehearsal")
    end
  end

  test "a configuration word is still redacted unless the name says configuration too" do
    bundle = {
      "FIXTURE_ADMIN_PASSWORD" => "correct-horse-battery-staple",
      "SMTP_PASS" => "abcdefghijklmnop",
      "BACKUP_PASSPHRASE" => "tangerine-otter-violin-quartz",
      "FIXTURE_SECRET_MODE" => "hidden_shadow_mode"
    }
    with_bundle(bundle) do
      known = TranscriptRedactor.known_secrets.to_h
      bundle.each { |name, value| assert_equal "ENV:#{name}", known[value], name }
      refute_includes TranscriptRedactor.redact("pw is correct-horse-battery-staple"), "correct-horse-battery-staple"
    end
  end

  # Session 31960: a plain username in the secret bundle beside its password
  # came back as `[REDACTED:ENV:<NAME>_USERNAME:18ch]` wherever it was typed.
  test "a username, login, email or account id is not a known secret, but its password still is" do
    bundle = {
      "FIXTURE_PORTAL_USERNAME" => "fixture.owner.42",
      "FIXTURE_PORTAL_PASSWORD" => "Fixture-Portal-Pass-9z",
      "FIXTURE_SMTP_USER" => "mailer-fixture-01",
      "FIXTURE_ADMIN_LOGIN" => "fixture_admin_login",
      "FIXTURE_ACCOUNT_EMAIL" => "someone+fixture@example.test",
      "FIXTURE_CLOUD_ACCOUNT_ID" => "acct-0f1e2d3c4b5a"
    }
    with_bundle(bundle) do
      known = TranscriptRedactor.known_secrets.to_h
      %w[fixture.owner.42 mailer-fixture-01 fixture_admin_login someone+fixture@example.test acct-0f1e2d3c4b5a].each do |value|
        refute known.key?(value), value
      end
      assert_equal "ENV:FIXTURE_PORTAL_PASSWORD", known["Fixture-Portal-Pass-9z"]

      typed = %({"type":"user","message":{"content":"log in as fixture.owner.42 with Fixture-Portal-Pass-9z"}})
      assert_equal %({"type":"user","message":{"content":"log in as fixture.owner.42 with [REDACTED:ENV:FIXTURE_PORTAL_PASSWORD:22ch]"}}),
        TranscriptRedactor.redact(typed)
    end
  end

  test "an identifier-named variable still redacts a value that is not a single identifier, or a credential-named one" do
    bundle = {
      "FIXTURE_PROXY_USER" => "proxyuser:Pr0xyPassw0rd",
      "FIXTURE_FEED_LOGIN" => "https://feed.example.test/u/abc123",
      "FIXTURE_TOKEN_USER" => "fixture-token-user-01",
      "FIXTURE_USER_PASSWORD" => "fixture-user-password-01",
      "FIXTURE_SVC_USER" => "c3ZjdXNlcjpzdmNwYXNz==",
      "FIXTURE_REGISTRY_LOGIN" => "Rg7kQ2mZx9LpW4vTn8Hs"
    }
    with_bundle(bundle) do
      known = TranscriptRedactor.known_secrets.to_h
      bundle.each { |name, value| assert_equal "ENV:#{name}", known[value], name }
    end
  end

  test "a bare identifier name is exempt, and a value shared with a password is still that password" do
    bundle = {
      "EMAIL" => "fixture.person@example.test",
      "FIXTURE_SHARED_USER" => "shared-value-fixture",
      "FIXTURE_SHARED_PASSWORD" => "shared-value-fixture"
    }
    with_bundle(bundle) do
      known = TranscriptRedactor.known_secrets.to_h
      refute known.key?("fixture.person@example.test")
      assert_equal "ENV:FIXTURE_SHARED_PASSWORD", known["shared-value-fixture"]
    end
  end

  test "a value with a digit or a capital under a non-credential name is still a known secret" do
    with_bundle({ "FIXTURE_WEBHOOK_PATH" => "hooks_a1b2c3d4e5", "FIXTURE_OPAQUE" => "MixedCaseOpaqueValue" }) do
      known = TranscriptRedactor.known_secrets.to_h
      assert_equal "ENV:FIXTURE_WEBHOOK_PATH", known["hooks_a1b2c3d4e5"]
      assert_equal "ENV:FIXTURE_OPAQUE", known["MixedCaseOpaqueValue"]
    end
  end

  test "a credential-named variable or a Zimmer API key can never be allowlisted" do
    bundle = { "FIXTURE_DEPLOY_TOKEN" => "fixture0deploy0token0value0z9" }
    env = {
      TranscriptRedactor::ALLOWLIST_VARIABLES_ENV => "FIXTURE_DEPLOY_TOKEN,ZIMMER_PROD_API_KEY",
      TranscriptRedactor::ALLOWLIST_VALUES_ENV => "fixture0deploy0token0value0z9,#{INJECTED_ZIMMER_KEY},#{INJECTED_API_KEYS_ENTRY}"
    }
    with_bundle(bundle, env: env) do
      SecretProviders.chain.stubs(:get).with("ZIMMER_PROD_API_KEY").returns(INJECTED_ZIMMER_KEY)
      ApiKey.stubs(:env_keys).returns([ INJECTED_API_KEYS_ENTRY ])
      TranscriptRedactor.reset_known_secrets!
      known = TranscriptRedactor.known_secrets.to_h

      assert_equal "ENV:FIXTURE_DEPLOY_TOKEN", known["fixture0deploy0token0value0z9"]
      assert_equal "ENV:ZIMMER_PROD_API_KEY", known[INJECTED_ZIMMER_KEY]
      assert_equal "ZIMMER_API_KEY", known[INJECTED_API_KEYS_ENTRY]
    end
  end

  test "known secrets include credential-named process environment, but not configuration that only looks like it" do
    env = {
      "FIXTURE_DEPLOY_SECRET_KEY" => "fixture0deploy0secret0key0value",
      "FIXTURE_BASE32_TOKEN" => "JBSWY3DPEHPK3PXPJBSWY3DP",
      "FIXTURE_SLASHED_SECRET" => "/a9Bc8De7Fg6Hi5Jk4Lm3",
      "FIXTURE_QUERY_TOKEN_URL" => "https://hooks.example.test/x?token=abc123def456ghi7",
      "FIXTURE_EXTRA_KEYS" => "FIXTURE_DEPLOY_SECRET_KEY,FIXTURE_PLAIN",
      "FIXTURE_KEY_PATH" => "/home/rails/.ssh/fixture_ed25519",
      "FIXTURE_TOKEN_URL" => "https://oauth.example.test/token",
      "FIXTURE_SECRETS_STORE" => "zimmer-prod-secrets",
      "FIXTURE_PLAIN" => "fixture0not0credential0named"
    }
    with_injected_secret_sources do
      ENV.stubs(:each).multiple_yields(*env.to_a)
      ENV.stubs(:key?).returns(false)
      env.each_key { |name| ENV.stubs(:key?).with(name).returns(true) }
      known = TranscriptRedactor.known_secrets.to_h

      assert_equal "ENV:FIXTURE_DEPLOY_SECRET_KEY", known["fixture0deploy0secret0key0value"]
      assert_equal "ENV:FIXTURE_BASE32_TOKEN", known["JBSWY3DPEHPK3PXPJBSWY3DP"], "an all-caps value is not a name list unless every item is a variable"
      assert_equal "ENV:FIXTURE_SLASHED_SECRET", known["/a9Bc8De7Fg6Hi5Jk4Lm3"], "a leading slash does not make a value a path"
      assert_equal "ENV:FIXTURE_QUERY_TOKEN_URL", known["https://hooks.example.test/x?token=abc123def456ghi7"]
      refute known.key?("FIXTURE_DEPLOY_SECRET_KEY,FIXTURE_PLAIN"), "a list of variable names is not a credential"
      refute known.key?("/home/rails/.ssh/fixture_ed25519"), "a path is not a credential"
      refute known.key?("https://oauth.example.test/token"), "a URL without userinfo is not a credential"
      refute known.key?("zimmer-prod-secrets"), "a store name with no digits is not a credential"
      refute known.key?("fixture0not0credential0named"), "the name has to say credential"
    end
  end

  test "a known value holding a quote is also redacted in its JSON-escaped form" do
    value = %(fixture"quoted\\secret0value)
    # Exercise the real escaped-form expansion rather than stubbing its output.
    values = { value => "ENV:QUOTED" }
    TranscriptRedactor.send(:add_escaped_forms, values)

    TranscriptRedactor.stub(:known_secrets, values.sort_by { |v, _| -v.length }) do
      redacted = TranscriptRedactor.redact(JSON.generate("text" => "value is #{value}"))

      refute_includes redacted, value.to_json[1..-2]
      assert_includes redacted, "[REDACTED:ENV:QUOTED:"
    end
  end

  test "the escaped form matches what a runtime writes, and an unencodable value cannot fail the table" do
    values = { %(fixture"a&b<c>secret0value) => "ENV:AMP", "fixture\xFF0bad0encoding0value".b.force_encoding("UTF-8") => "ENV:BAD" }
    TranscriptRedactor.send(:add_escaped_forms, values)

    assert_equal "ENV:AMP", values[%(fixture\\"a&b<c>secret0value)], "`&`, `<`, `>` stay literal, as Node writes them"
    assert_equal 3, values.size
  end

  test "ordinary JSONL fields are not mistaken for an escaped assignment" do
    TranscriptRedactor.stub(:known_secrets, []) do
      text = %(\\"token_type\\": \\"Bearer\\", \\"input_tokens\\": 123456789012345678)

      assert_equal text, TranscriptRedactor.redact(text)
    end
  end

  test "header and assignment shapes match through JSON-escaped quotes" do
    TranscriptRedactor.stub(:known_secrets, []) do
      {
        %(\\"X-API-Key\\": \\"fixture0header0value0abcdef\\") => "API_KEY_HEADER",
        %(\\"api_key\\": \\"fixture0assigned0value0abcdef\\") => "ENV_SECRET",
        %(\\"Authorization\\": \\"Basic Zml4dHVyZTpmaXh0dXJlLWJhc2lj\\") => "BASIC_AUTH"
      }.each do |text, label|
        redacted = TranscriptRedactor.redact(text)

        assert_includes redacted, "[REDACTED:MATCH:#{label}:", "#{label} missed #{text}"
        refute_match(/fixture0|Zml4dHVyZTpmaXh0dXJlLWJhc2lj/, redacted)
      end
    end
  end

  # --- The global regexp cap must not be able to abort a scan ---------------
  #
  # Rails 8 sets `Regexp.timeout = 1` process-wide. A transcript is megabytes, so
  # a single search reaches that cap on a large enough one — measured on a real
  # 32 MB transcript, DB_CONNECTION_STRING's gap scan raised at exactly 1.000 s
  # and ENV_SECRET's 3.5 MB match at 2.2 s. The error escaped
  # `TranscriptSource#read` into the poller, which dropped the whole transcript
  # update and paged `#alerts` (#472).
  #
  # These tests shrink the cap instead of growing the fixture: the failure mode
  # is "the global cap aborts the scan", and a 1 ms cap over a small transcript
  # exercises it exactly, in milliseconds rather than by materializing tens of
  # megabytes in CI.

  # Redaction shapes that must survive the whole exercise, in a transcript big
  # enough that every pattern has real text to scan through.
  def transcript_with_credentials(padding_bytes: 512 * 1024)
    filler = %({"type":"assistant","message":{"content":[{"type":"text","text":"#{'ordinary transcript output. ' * 40}"}]}}\n)
    [
      %({"type":"user","content":"key sk-ant-oat01-#{'A1b2C3d4E5' * 4}"}\n),
      filler * (padding_bytes / filler.bytesize),
      %(  remote: https://x-access-token:ghs_abcdefghijklmnop@github.com/tadasant/zimmer.git\n),
      %(  RAILS_MASTER_KEY=0123456789abcdef0123456789abcdef\n),
      %(  -H "Authorization: Bearer abcdef0123456789abcdef0123456789"\n)
    ].join
  end

  def with_regexp_timeout(seconds)
    previous = Regexp.timeout
    Regexp.timeout = seconds
    yield
  ensure
    Regexp.timeout = previous
  end

  test "every pattern carries its own timeout so the global cap cannot abort it" do
    TranscriptRedactor::PATTERNS.each do |pattern|
      assert_equal TranscriptRedactor::SCAN_TIMEOUT, pattern.regexp.timeout,
        "#{pattern.label} is still on the global Regexp.timeout, which a large transcript reaches"
    end

    [ :PRIVATE_KEY_BEGIN, :PRIVATE_KEY_END, :PRIVATE_KEY_BODY_LINE ].each do |name|
      assert_equal TranscriptRedactor::SCAN_TIMEOUT, TranscriptRedactor.const_get(name).timeout,
        "#{name} is matched against a whole transcript or a whole line and must carry its own timeout"
    end
  end

  test "a transcript still redacts when the global regexp cap is far below the cost of scanning it" do
    content = transcript_with_credentials

    redacted = TranscriptRedactor.stub(:known_secrets, []) do
      with_regexp_timeout(0.001) { TranscriptRedactor.redact(content) }
    end

    assert_includes redacted, "[REDACTED:MATCH:ANTHROPIC_OAUTH_TOKEN:"
    assert_includes redacted, "[REDACTED:MATCH:URL_CREDENTIALS:"
    assert_includes redacted, "[REDACTED:MATCH:ENV_SECRET:"
    assert_includes redacted, "[REDACTED:MATCH:BEARER_TOKEN:"
    assert_equal content.lines.length, redacted.lines.length
  end

  # The patterns are off the global cap by construction, so this is really about
  # the `preceded_by` regexps, which are deliberately left on it. They decide
  # whether an ENV_SECRET or BASIC_AUTH candidate is a credential or ordinary
  # prose, so a cap that could abort one would change what is redacted rather
  # than merely raise.
  test "the global cap changes nothing about what is redacted" do
    content = transcript_with_credentials

    TranscriptRedactor.stub(:known_secrets, []) do
      under_production_cap = with_regexp_timeout(1) { TranscriptRedactor.redact(content) }
      under_no_cap = with_regexp_timeout(nil) { TranscriptRedactor.redact(content) }

      assert_equal under_no_cap, under_production_cap
    end
  end

  # --- Degrading rather than raising ----------------------------------------

  # The retry is only safe because scanning line by line finds exactly what
  # scanning the whole string finds — no pattern can match across a newline, and
  # every `preceded_by` name is `\z`-anchored, so nothing straddles a line
  # boundary. That is the property a future pattern could silently break, so it
  # is asserted against the real, undegraded output rather than spot-checked.
  test "a pattern pass that times out retries line by line and finds exactly what it would have found" do
    content = "sk-ant-oat01-#{'A1b2C3d4E5' * 4}\nUNSCANNABLE\n" + transcript_with_credentials(padding_bytes: 8 * 1024)
    # Times out on the whole transcript (it contains the poison line) but
    # succeeds on each line that does not.
    original = TranscriptRedactor.method(:apply_patterns)
    scanner = lambda do |text|
      raise Regexp::TimeoutError, "regexp match timeout" if text.include?("UNSCANNABLE") && text.lines.length > 1

      original.call(text)
    end

    TranscriptRedactor.stub(:known_secrets, []) do
      undegraded = TranscriptRedactor.redact(content)

      TranscriptRedactor.stub(:apply_patterns, scanner) do
        redacted = TranscriptRedactor.redact(content)

        assert_equal undegraded, redacted
        assert_includes redacted, "[REDACTED:MATCH:ANTHROPIC_OAUTH_TOKEN:"
        assert_includes redacted, "[REDACTED:MATCH:ENV_SECRET:"
        assert_includes redacted, "UNSCANNABLE"
        assert_equal content.lines.length, redacted.lines.length
      end
    end
  end

  test "a line no pattern pass can finish is replaced whole rather than emitted or dropped" do
    content = "ok before\nPOISON secret-looking-value\nok after\n"
    original = TranscriptRedactor.method(:apply_patterns)
    scanner = lambda do |text|
      raise Regexp::TimeoutError, "regexp match timeout" if text.include?("POISON")

      original.call(text)
    end

    TranscriptRedactor.stub(:known_secrets, []) do
      TranscriptRedactor.stub(:apply_patterns, scanner) do
        redacted = TranscriptRedactor.redact(content)

        refute_includes redacted, "POISON"
        assert_includes redacted, "[REDACTED:UNSCANNABLE_LINE:"
        assert_includes redacted, "ok before"
        assert_includes redacted, "ok after"
        assert_equal content.lines.length, redacted.lines.length
        assert redacted.end_with?("\n")
      end
    end
  end

  # --- Large text, and where it can be cut ----------------------------------

  test "text over the block size redacts as it does in one piece" do
    known = [ [ "fake-known-value-0123456789", "ENV:FAKE" ] ]
    lines = Array.new(400) do |n|
      case n % 9
      when 0 then "known #{known[0][0]} é漢字 #{n}\n"
      when 3 then "token ghp_#{'a1B2c3D4e5' * 4}\n"
      when 5 then "-----BEGIN PRIVATE KEY-----\n#{"MIIEvQIBADANBgkq\n" * 4}-----END PRIVATE KEY-----\n"
      when 7 then "\n"
      else "#{'filler ' * (n % 40)}\n"
      end
    end
    text = lines.join + "no newline at the end ghp_#{'a1B2c3D4e5' * 4}"
    whole = TranscriptRedactor.redact(text, known: known)
    assert_not_includes whole, "ghp_"
    assert_not_includes whole, known[0][0]

    [ 1, 7, 64, 1000 ].each do |size|
      with_block_size(size) { assert_equal whole, TranscriptRedactor.redact(text, known: known), "blocks of #{size}" }
    end
  end

  test "a PEM block is open until its end, a line that is not armor, or the line limit" do
    opener = "-----BEGIN PRIVATE KEY-----\n"
    body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC\n"
    ending = "-----END PRIVATE KEY-----"
    limit = TranscriptRedactor::MAX_PRIVATE_KEY_BLOCK_LINES
    {
      "a\nb\n" => nil,
      "a\n#{opener}" => 2,
      "a\n#{opener.chomp}" => 2,
      "a\n#{opener}#{body}" => 2,
      "a\n#{opener}#{body}#{ending}\n" => nil,
      "a\n#{opener}#{body}#{ending}" => 2,
      "a\n#{opener}#{body}not armor\n" => nil,
      "a\n#{opener}#{body}not armor" => 2,
      "a\n#{opener}#{body * limit}" => 2,
      "a\n#{opener}#{body * (limit + 1)}" => nil,
      "a\n#{opener}#{body}#{opener}#{body}" => 2 + opener.bytesize + body.bytesize
    }.each { |text, open_at| assert_same_offset(open_at, text) }
  end

  test "text cut where no PEM block is open redacts the same in two pieces" do
    random = Random.new(1981)
    pieces = [
      "-----BEGIN PRIVATE KEY-----\n", "-----END PRIVATE KEY-----\n", "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSj\n",
      "Proc-Type: 4,ENCRYPTED\n", "\n", "plain words here\n"
    ]
    300.times do
      lines = Array.new(random.rand(2..14)) { pieces.sample(random: random) }
      text = lines.join
      lines.each_index do |n|
        read = lines.first(n + 1).join
        cut = TranscriptRedactor.open_private_key_block_start(read) || read.bytesize
        halves = [ text.byteslice(0, cut), text.byteslice(cut, text.bytesize) ]
        assert_equal TranscriptRedactor.redact(text, known: []), halves.map { |half| TranscriptRedactor.redact(half, known: []) }.join, text
      end
    end
  end

  private

  def assert_same_offset(expected, text)
    actual = TranscriptRedactor.open_private_key_block_start(text)
    expected.nil? ? assert_nil(actual, text) : assert_equal(expected, actual, text)
  end

  def with_block_size(size)
    original = TranscriptRedactor::SCAN_BLOCK_BYTES
    silence_warnings { TranscriptRedactor.const_set(:SCAN_BLOCK_BYTES, size) }
    yield
  ensure
    silence_warnings { TranscriptRedactor.const_set(:SCAN_BLOCK_BYTES, original) }
  end
end
