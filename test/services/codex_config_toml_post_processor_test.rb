# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Tests for CodexConfigTomlPostProcessor — the runtime post-processor that
# applies Zimmer-specific tweaks to the `.codex/config.toml` AIR writes for OpenAI
# Codex sessions. Like the Claude processor, these exercise the processor
# directly (no AIR CLI / Open3): it only reads, mutates, and writes the TOML
# config via the injected file system.
#
# Two Codex-specific behaviors are under test:
#
#   1. The host-env-forwarding rewrite: Codex servers forward host process env via
#      `env_vars`/`env_http_headers`, but Zimmer's secrets live in Rails encrypted
#      credentials (SecretsLoader), not the Codex process's host env. The processor
#      must move every SecretsLoader-backed var OUT of those forwarding fields and
#      INTO the literal `env`/`http_headers` tables with the resolved value, while
#      leaving genuine host-env vars in place.
#
#   2. The native shape of Zimmer's own MCP entries. Zimmer serves MCP itself, so
#      the auto-injected servers are streamable-HTTP entries pointing back at this
#      instance's /mcp endpoint. Codex infers the transport from the presence of
#      `url` (no `type` discriminator) and keeps literal headers under `http_headers`.
class CodexConfigTomlPostProcessorTest < ActiveSupport::TestCase
  SELF_SESSION_SERVER = "zimmer-self-session"
  SUBAGENT_SERVER = "zimmer"
  SUBAGENT_ROOTS = %w[catalog-mgmt-research catalog-mgmt-configs catalog-mgmt-proctor catalog-mgmt-save].freeze

  # Env vars the instance-resolution logic reads. Saved and restored around each
  # test so an ambient .env value can never make an assertion pass (or fail) by
  # accident, and so a test that deletes one does not leak that deletion.
  MANAGED_ENV_VARS = %w[
    ZIMMER_LOCAL_BASE_URL
    ZIMMER_LOCAL_API_KEY
    ZIMMER_STAGING_BASE_URL
    ZIMMER_STAGING_API_KEY
    ZIMMER_PROD_BASE_URL
    ZIMMER_PROD_API_KEY
    ZIMMER_OPERATOR_SSH_KEY
  ].freeze

  setup do
    @session = sessions(:active_session)
    @session.update!(
      mcp_servers: [ "playwright-custom" ],
      catalog_skills: [ "zimmer-run-tests" ],
      metadata: { "agent_root_key" => "general-agent" },
      agent_runtime: "codex"
    )
    @working_dir = Dir.mktmpdir
    @mock_fs = MockFileSystemAdapter.new

    @original_env = ENV.to_hash.slice(*MANAGED_ENV_VARS)
    MANAGED_ENV_VARS.each { |var| ENV.delete(var) }
    # Tests run with Rails.env == "test", which resolves to the LOCAL instance.
    ENV["ZIMMER_LOCAL_API_KEY"] = "local-key"
  end

  teardown do
    FileUtils.rm_rf(@working_dir) if @working_dir && File.exist?(@working_dir)
    MANAGED_ENV_VARS.each { |var| ENV.delete(var) }
    @original_env.each { |var, value| ENV[var] = value }
  end

  # ---------------------------------------------------------------------------
  # Codex host-env forwarding → literal tables
  # ---------------------------------------------------------------------------

  test "post_process! inlines SecretsLoader-backed env_vars into env and retains non-secret forwarding" do
    stub_secrets("ACME_API_KEY" => "sk-acme-123")

    write_config(
      "acme-server" => {
        "command" => "npx",
        "args" => [ "-y", "@acme/mcp" ],
        "env" => {},
        # ACME_API_KEY is a Zimmer secret → inline it; ACME_HOST_REGION is a genuine
        # host-env var Codex should forward at launch → leave it in env_vars.
        "env_vars" => [ "ACME_API_KEY", "ACME_HOST_REGION" ]
      }
    )

    build_processor.post_process!

    entry = read_config.dig("mcp_servers", "acme-server")
    assert_equal "sk-acme-123", entry.dig("env", "ACME_API_KEY"),
      "SecretsLoader-backed var must be inlined into the literal env table with its resolved value"
    assert_equal [ "ACME_HOST_REGION" ], entry["env_vars"],
      "Non-secret host-env var must remain in env_vars for Codex to forward at launch"
  end

  # Codex does not hand a stdio MCP server its own environment the way Claude Code does:
  # it builds the child env from a fixed whitelist (HOME, PATH, LANG, …) plus exactly the
  # vars the entry names in `env_vars`. SSH_PRIVATE_KEY_PATH is in neither, so without
  # this forwarding an ssh-* server under a Codex session would still see no key — the
  # bug OperatorSshKeyProvisioner exists to fix, fixed only for Claude.
  test "post_process! forwards SSH_PRIVATE_KEY_PATH to stdio servers when an operator key is provisioned" do
    OperatorSshKeyProvisioner.stubs(:ensure!).returns("/home/rails/.ssh/zimmer_operator_ed25519")
    stub_secrets({})

    write_config(
      "ssh-staging" => { "command" => "npx", "args" => [ "-y", "ssh-agent-mcp-server" ], "env" => { "SSH_HOST" => "staging.example.com" } },
      "acme-server" => { "command" => "npx", "args" => [ "-y", "@acme/mcp" ], "env_vars" => [ "ACME_HOST_REGION" ] },
      "hosted" => { "url" => "https://mcp.example.com/mcp" }
    )

    build_processor.post_process!

    config = read_config
    assert_equal [ "SSH_PRIVATE_KEY_PATH" ], config.dig("mcp_servers", "ssh-staging", "env_vars")
    assert_equal [ "ACME_HOST_REGION", "SSH_PRIVATE_KEY_PATH" ], config.dig("mcp_servers", "acme-server", "env_vars"),
      "forwarding must be added alongside the entry's own host-env vars, not replace them"
    assert_nil config.dig("mcp_servers", "hosted", "env_vars"),
      "an HTTP server has no child environment to forward into"
  end

  test "post_process! forwards nothing when no operator SSH key is provisioned" do
    OperatorSshKeyProvisioner.stubs(:ensure!).returns(nil)
    stub_secrets({})

    write_config("acme-server" => { "command" => "npx", "args" => [ "-y", "@acme/mcp" ] })

    build_processor.post_process!

    assert_nil read_config.dig("mcp_servers", "acme-server", "env_vars")
  end

  test "post_process! drops env_vars entirely when every forwarded var is a Zimmer secret" do
    stub_secrets("ACME_API_KEY" => "sk-acme-123", "ACME_DB_URL" => "postgres://x")

    write_config(
      "acme-server" => {
        "command" => "npx",
        "args" => [ "-y", "@acme/mcp" ],
        "env" => {},
        "env_vars" => [ "ACME_API_KEY", "ACME_DB_URL" ]
      }
    )

    build_processor.post_process!

    entry = read_config.dig("mcp_servers", "acme-server")
    assert_nil entry["env_vars"],
      "env_vars must be removed when no genuine host-env forwarding remains"
    assert_equal "sk-acme-123", entry.dig("env", "ACME_API_KEY")
    assert_equal "postgres://x", entry.dig("env", "ACME_DB_URL")
  end

  # ---------------------------------------------------------------------------
  # The elicitation address → each stdio server's own env table
  # ---------------------------------------------------------------------------
  # Codex applies its shell_environment_policy to MCP server spawns: a stdio
  # server sees HOME/LANG/PATH/PWD/SHELL plus exactly what the entry's own tables
  # name. Measured on codex-cli 0.146.0 — a stub server spawned by `codex exec`
  # from a shell where both ELICITATION_* variables were set received neither, so
  # every approval POST went to the @pulsemcp/mcp-elicitation client's baked-in
  # `http://zimmer/…` default and died as `fetch failed`: a gate failing closed and
  # silently. The generated config is the only channel Codex honors.

  test "post_process! writes the elicitation address into a stdio server's env table" do
    stub_secrets({})

    write_config(
      "acme-server" => { "command" => "npx", "args" => [ "-y", "@acme/mcp" ] },
      "hosted" => { "url" => "https://mcp.example.com/mcp" }
    )

    build_processor.post_process!

    config = read_config
    assert_equal ElicitationEndpoint.session_url(@session.id), config.dig("mcp_servers", "acme-server", "env", "ELICITATION_REQUEST_URL")
    assert_equal @session.id.to_s, config.dig("mcp_servers", "acme-server", "env", "ELICITATION_SESSION_ID"),
      "the approval request must arrive tagged with the session that raised it"
    assert_equal @session,
      ElicitationEndpoint.session_for_token(config.dig("mcp_servers", "acme-server", "env", "ELICITATION_REQUEST_URL").split("/").last),
      "the server's own env table is the only channel Codex honors, so the token must be in it"
    assert_nil config.dig("mcp_servers", "hosted", "env"),
      "an HTTP entry has no child process, so it gets no env table"
  end

  test "post_process! merges the elicitation address into an existing env table, leaving its entries intact" do
    stub_secrets({})

    write_config(
      "acme-server" => {
        "command" => "npx",
        "args" => [ "-y", "@acme/mcp" ],
        "env" => { "ACME_API_KEY" => "sk-literal-123", "ACME_REGION" => "us-east-1" }
      }
    )

    build_processor.post_process!

    env = read_config.dig("mcp_servers", "acme-server", "env")
    assert_equal "sk-literal-123", env["ACME_API_KEY"],
      "the env table holds the server's credentials — injection must merge, never replace"
    assert_equal "us-east-1", env["ACME_REGION"]
    assert_equal ElicitationEndpoint.session_url(@session.id), env["ELICITATION_REQUEST_URL"]
    assert_equal @session.id.to_s, env["ELICITATION_SESSION_ID"]
  end

  test "post_process! overrides a catalog entry's own stale elicitation URL" do
    stub_secrets({})

    write_config(
      "acme-server" => {
        "command" => "npx",
        "args" => [ "-y", "@acme/mcp" ],
        # The exact shape that shadowed the injected URL for months.
        "env" => { "ELICITATION_REQUEST_URL" => "http://zimmer/api/v1/elicitations" }
      }
    )

    build_processor.post_process!

    assert_equal ElicitationEndpoint.session_url(@session.id),
      read_config.dig("mcp_servers", "acme-server", "env", "ELICITATION_REQUEST_URL"),
      "Zimmer's address for its own endpoint wins over a catalog copy that can go stale"
  end

  test "post_process! drops an env_vars forwarding rule for a name it writes literally" do
    stub_secrets({})
    OperatorSshKeyProvisioner.stubs(:ensure!).returns(nil)

    write_config(
      "acme-server" => {
        "command" => "npx",
        "args" => [ "-y", "@acme/mcp" ],
        "env_vars" => [ "ELICITATION_SESSION_ID", "ACME_HOST_REGION" ]
      }
    )

    build_processor.post_process!

    entry = read_config.dig("mcp_servers", "acme-server")
    assert_equal [ "ACME_HOST_REGION" ], entry["env_vars"],
      "one name must not have both a literal env value and a host-env forwarding rule"
    assert_equal @session.id.to_s, entry.dig("env", "ELICITATION_SESSION_ID")
  end

  test "post_process! drops env_vars entirely when the only forwarded name is one it writes" do
    stub_secrets({})
    OperatorSshKeyProvisioner.stubs(:ensure!).returns(nil)

    write_config(
      "acme-server" => {
        "command" => "npx",
        "args" => [ "-y", "@acme/mcp" ],
        "env_vars" => [ "ELICITATION_REQUEST_URL" ]
      }
    )

    build_processor.post_process!

    entry = read_config.dig("mcp_servers", "acme-server")
    assert_nil entry["env_vars"], "an emptied env_vars table must be removed, not left as []"
    assert_equal ElicitationEndpoint.session_url(@session.id), entry.dig("env", "ELICITATION_REQUEST_URL")
  end

  # The gate degrading is survivable; a session that never starts is not. Anything
  # that can raise while computing the address (an unresolvable base URL, a .env
  # that will not read) must leave the rest of the config intact.
  test "post_process! still writes a usable config when the elicitation address cannot be computed" do
    stub_secrets({})
    ElicitationEndpoint.stubs(:spawn_env).raises(RuntimeError, "no base url")

    write_config("acme-server" => { "command" => "npx", "args" => [ "-y", "@acme/mcp" ], "env" => { "ACME_API_KEY" => "sk-1" } })

    build_processor.post_process!

    entry = read_config.dig("mcp_servers", "acme-server")
    assert_equal "sk-1", entry.dig("env", "ACME_API_KEY")
    assert_nil entry.dig("env", "ELICITATION_REQUEST_URL")
  end

  test "post_process! prefers an elicitation URL the clone's .env sets" do
    stub_secrets({})
    @mock_fs.write(File.join(@working_dir, ".env"), <<~ENV)
      # an operator pointing this session's servers at a different Zimmer
      ELICITATION_REQUEST_URL="https://other-zimmer.example.com/api/v1/elicitations"
    ENV

    write_config("acme-server" => { "command" => "npx", "args" => [ "-y", "@acme/mcp" ] })

    build_processor.post_process!

    env = read_config.dig("mcp_servers", "acme-server", "env")
    assert_equal "https://other-zimmer.example.com/api/v1/elicitations", env["ELICITATION_REQUEST_URL"],
      "the .env escape hatch must govern the server's env table exactly as it governs the agent process"
    assert_equal @session.id.to_s, env["ELICITATION_SESSION_ID"],
      "a .env that names only the URL still leaves Zimmer's session tag in place"
  end

  test "post_process! writes the session's approval URL into a strad entry's http_headers" do
    stub_secrets({})

    write_config(
      "gmail-tadas" => { "url" => "https://strad.tadasant.com/gmail-tadas/mcp" },
      "hosted" => { "url" => "https://mcp.example.com/mcp" }
    )

    build_processor.post_process!

    config = read_config
    assert_equal ElicitationEndpoint.session_url(@session.id),
      config.dig("mcp_servers", "gmail-tadas", "http_headers", "X-Elicitation-Url")
    assert_nil config.dig("mcp_servers", "hosted", "http_headers", "X-Elicitation-Url"),
      "the approval URL is a capability; a non-strad server must not get it"
  end

  test "post_process! drops a catalog env_http_headers rule for X-Elicitation-Url" do
    stub_secrets("ELICITATION_REQUEST_URL" => "https://zimmer.example.com/api/v1/elicitations")

    write_config(
      "gmail-tadas" => {
        "url" => "https://strad.tadasant.com/gmail-tadas/mcp",
        "env_http_headers" => { "x-elicitation-url" => "ELICITATION_REQUEST_URL" }
      }
    )

    build_processor.post_process!

    entry = read_config.dig("mcp_servers", "gmail-tadas")
    assert_nil entry["env_http_headers"], "a forwarding rule would replace the session's URL with a session-less one"
    assert_equal({ "X-Elicitation-Url" => ElicitationEndpoint.session_url(@session.id) }, entry["http_headers"])
  end

  test "post_process! inlines SecretsLoader-backed env_http_headers into http_headers and retains non-secret forwarding" do
    stub_secrets("ACME_TOKEN" => "tok-acme-xyz")

    write_config(
      "acme-http" => {
        "url" => "https://acme.example.com/mcp",
        "http_headers" => {},
        "env_http_headers" => { "Authorization" => "ACME_TOKEN", "X-Region" => "ACME_REGION" }
      }
    )

    build_processor.post_process!

    entry = read_config.dig("mcp_servers", "acme-http")
    assert_equal "tok-acme-xyz", entry.dig("http_headers", "Authorization"),
      "SecretsLoader-backed header var must be inlined into http_headers with its resolved value"
    assert_equal({ "X-Region" => "ACME_REGION" }, entry["env_http_headers"],
      "Non-secret header forwarding must remain in env_http_headers")
  end

  # Regression: AIR turns a whole-value ${VAR} header ref into an env_http_headers
  # forwarding rule naming the catalog's (production) var. Retargeting writes the
  # *local* key into http_headers, and inline_forwarded_env_http_headers! would then
  # overwrite it with the production key — handing a dev session prod credentials.
  test "post_process! does not let AIR's header forwarding clobber a retargeted Zimmer key" do
    stub_secrets("ZIMMER_PROD_API_KEY" => "prod-key-do-not-use")

    write_config(
      "zimmer-sessions" => {
        "url" => "https://zimmer.example.com/mcp?tool_groups=sessions",
        "http_headers" => {},
        "env_http_headers" => { "X-API-Key" => "ZIMMER_PROD_API_KEY" }
      }
    )

    build_processor.post_process!

    entry = read_config.dig("mcp_servers", "zimmer-sessions")
    assert_equal "local-key", entry.dig("http_headers", "X-API-Key"),
      "the retargeted local key must survive AIR's header forwarding"
    assert_nil entry["env_http_headers"],
      "the forwarding rule naming the prod key must be dropped when the entry is retargeted"
    assert_includes entry["url"], "http://localhost", "the entry must point at this instance"
    assert_includes entry["url"], "tool_groups=sessions", "scoping must survive retargeting"
  end

  # Regression guard for zimmer#467, the Codex half: the rendered argv of an npx
  # stdio server must be the catalog's argv. The `--prefix /tmp` Zimmer used to
  # splice in here misdirected npm's bin-linking, leaving the package entrypoint
  # non-executable and the server dead on `exec` with EACCES for the life of the
  # clone.
  test "post_process! writes a Codex stdio server's command and args through verbatim" do
    write_config(
      "acme-server" => {
        "command" => "npx",
        "args" => [ "-y", "@acme/mcp" ],
        "env" => {}
      }
    )

    build_processor.post_process!

    entry = read_config.dig("mcp_servers", "acme-server")
    assert_equal "npx", entry["command"]
    assert_equal [ "-y", "@acme/mcp" ], entry["args"]
  end

  test "post_process! resolves ${VAR} interpolations AIR left literal in env" do
    ENV["CODEX_TEST_SECRET"] = "resolved_secret"

    write_config(
      "renamed-server" => {
        "command" => "node",
        "args" => [ "server.js" ],
        # A renamed/partial ref AIR cannot convert to host-env forwarding stays
        # literal in env as a ${VAR} that this processor must resolve.
        "env" => {
          "API_KEY" => "${CODEX_TEST_SECRET}",
          "WITH_DEFAULT" => "${CODEX_MISSING_VAR:-fallback_value}"
        }
      }
    )

    build_processor.post_process!

    env = read_config.dig("mcp_servers", "renamed-server", "env")
    assert_equal "resolved_secret", env["API_KEY"]
    assert_equal "fallback_value", env["WITH_DEFAULT"]
  ensure
    ENV.delete("CODEX_TEST_SECRET")
  end

  test "post_process! resolves ${VAR} interpolations AIR left literal in http_headers" do
    ENV["CODEX_HEADER_TOKEN"] = "tok-123"

    write_config(
      "acme-http" => {
        "url" => "https://acme.example.com/mcp",
        "http_headers" => { "Authorization" => "${CODEX_HEADER_TOKEN}" }
      }
    )

    build_processor.post_process!

    assert_equal "tok-123", read_config.dig("mcp_servers", "acme-http", "http_headers", "Authorization"),
      "Codex keeps literal headers under http_headers — they must be resolved too"
  ensure
    ENV.delete("CODEX_HEADER_TOKEN")
  end

  # ---------------------------------------------------------------------------
  # Injection: the self-session and subagent Zimmer servers
  # ---------------------------------------------------------------------------

  test "post_process! injects the self-session Zimmer server for a codex session" do
    @session.update!(mcp_servers: [ "playwright-custom" ])

    write_config(
      "playwright-custom" => {
        "command" => "npx",
        "args" => [ "-y", "@anthropic/playwright-mcp-server" ],
        "env" => {}
      }
    )

    processor = build_processor
    processor.post_process!

    self_server = read_config.dig("mcp_servers", SELF_SESSION_SERVER)
    assert_not_nil self_server, "self-session Zimmer server should be injected for codex sessions"
    # Zimmer speaks MCP natively: the entry is an HTTP server, not an npx process.
    assert_nil self_server["command"], "Injected self-session server must not shell out to npx"
    assert_nil self_server["args"], "Injected self-session server must not shell out to npx"
    assert_nil self_server["type"], "Codex infers the transport from `url` — no type discriminator"
    assert_equal "http://localhost:3000/mcp?session_id=#{@session.id}&tool_groups=self_session", self_server["url"],
      "self-session URL must target the local instance in the test env, scoped to the self_session tools, " \
      "and stamped with the session it was written for"
    assert_equal({ "X-API-Key" => "local-key" }, self_server["http_headers"],
      "Codex carries literal headers under http_headers")
    assert_equal [ SELF_SESSION_SERVER ], processor.injected_mcp_servers
  end

  test "post_process! injects the self-session server alongside a scoped zimmer-sessions server" do
    write_config(
      "zimmer-sessions" => {
        "url" => "https://zimmer.example.com/mcp?tool_groups=sessions",
        "http_headers" => { "X-API-Key" => "prod-key" }
      }
    )

    processor = build_processor
    processor.post_process!

    self_server = read_config.dig("mcp_servers", SELF_SESSION_SERVER)
    assert_not_nil self_server,
      "A Zimmer server scoped to other tool groups does not cover self_session — inject anyway"
    assert_equal [ SELF_SESSION_SERVER ], processor.injected_mcp_servers
  end

  test "post_process! does NOT inject the self-session server alongside a full-surface zimmer server" do
    write_config(
      SUBAGENT_SERVER => {
        "url" => "https://zimmer.example.com/mcp",
        "http_headers" => { "X-API-Key" => "prod-key" }
      }
    )

    processor = build_processor
    processor.post_process!

    assert_nil read_config.dig("mcp_servers", SELF_SESSION_SERVER),
      "A full-surface Zimmer server already exposes every self_session tool"
    assert_empty processor.injected_mcp_servers
  end

  test "post_process! synthesizes a baseline config with the self-session server when AIR wrote none" do
    # A skills-only session takes the prepare! branch but AIR writes no config.
    # post_process! must synthesize one and inject the self-session server rather
    # than leaving the session with no Zimmer tools (mirrors the Claude processor).
    @session.update!(mcp_servers: [], catalog_skills: [ "zimmer-run-tests" ], metadata: { "agent_root_key" => "general-agent" })

    processor = build_processor
    processor.post_process!

    assert @mock_fs.exists?(config_file_path),
      "post_process! should synthesize the Codex config when AIR wrote none"
    self_server = read_config.dig("mcp_servers", SELF_SESSION_SERVER)
    assert_not_nil self_server, "Self-session Zimmer server should be injected into the synthesized config"
    assert_equal "http://localhost:3000/mcp?session_id=#{@session.id}&tool_groups=self_session", self_server["url"]
    assert_equal [ SELF_SESSION_SERVER ], processor.injected_mcp_servers
  end

  test "post_process! injects the subagent Zimmer server when AIR wrote no Codex config for a subagent-roots root" do
    # Secondary defect, Codex flavor: a subagent-roots root with skills (prepare!
    # branch) but no explicit MCP servers gets no config from AIR. The subagent
    # spawning server must still be injected — not gated on an AIR-produced file.
    @session.update!(
      mcp_servers: [],
      catalog_skills: [ "zimmer-run-tests" ],
      metadata: { "agent_root_key" => "catalog-management" }
    )

    processor = build_processor
    processor.post_process!

    assert @mock_fs.exists?(config_file_path)
    zimmer = read_config.dig("mcp_servers", SUBAGENT_SERVER)
    assert_not_nil zimmer,
      "subagent-spawning zimmer server must be injected even without an AIR-produced config"
    assert_equal "http://localhost:3000/mcp", url_without_query(zimmer["url"])

    params = query_params(zimmer["url"])
    assert_nil params["tool_groups"], "The subagent server is full-surface"
    assert_equal SUBAGENT_ROOTS.sort, params["allowed_agent_roots"].split(",").sort
    assert_equal({ "X-API-Key" => "local-key" }, zimmer["http_headers"])

    # Full-surface subagent server already covers the self_session tool group.
    assert_nil read_config.dig("mcp_servers", SELF_SESSION_SERVER),
      "Self-session server should be deduped when the subagent Zimmer server is present"
    assert_equal [ SUBAGENT_SERVER ], processor.injected_mcp_servers
  end

  test "post_process! does NOT overwrite a catalog-provided unrestricted zimmer entry for a subagent-roots root" do
    # Codex flavor of the same-key clobber guard: a subagent-roots root whose
    # catalog ships an unrestricted, full-surface `zimmer` entry must keep it —
    # injecting our root-restricted URL over the same key would silently narrow
    # start_session's allowed_agent_roots.
    @session.update!(metadata: { "agent_root_key" => "catalog-management" })

    write_config(
      SUBAGENT_SERVER => {
        "url" => "https://zimmer.example.com/mcp",
        "http_headers" => { "X-API-Key" => "prod-key" }
      }
    )

    processor = build_processor
    processor.post_process!

    zimmer = read_config.dig("mcp_servers", SUBAGENT_SERVER)
    assert_not_nil zimmer, "The catalog-provided zimmer entry must survive"
    assert_nil query_params(zimmer["url"])["allowed_agent_roots"],
      "The catalog's unrestricted entry must NOT be narrowed to the root's subagent list"
    assert_equal "http://localhost:3000/mcp", url_without_query(zimmer["url"]),
      "The surviving catalog entry is still retargeted at the local instance"
    assert_empty processor.injected_mcp_servers,
      "Nothing is injected when a catalog zimmer entry already covers the surface"
  end

  test "ensure_baseline! creates .codex/config.toml with the self-session server when none exists" do
    @session.update!(mcp_servers: [])

    refute @mock_fs.exists?(config_file_path)

    processor = build_processor
    processor.ensure_baseline!

    assert @mock_fs.exists?(config_file_path),
      "ensure_baseline! must create the Codex config in its .codex/ subdirectory"
    self_server = read_config.dig("mcp_servers", SELF_SESSION_SERVER)
    assert_not_nil self_server, "ensure_baseline! should inject the self-session entry"
    assert_equal "http://localhost:3000/mcp?session_id=#{@session.id}&tool_groups=self_session", self_server["url"]
    assert_equal({ "X-API-Key" => "local-key" }, self_server["http_headers"])
    assert_equal [ SELF_SESSION_SERVER ], processor.injected_mcp_servers
  end

  # ---------------------------------------------------------------------------
  # Env-aware retargeting of Zimmer MCP server entries
  # ---------------------------------------------------------------------------

  test "post_process! retargets a catalog zimmer entry at the current instance, preserving its query string" do
    write_config(
      "zimmer-sessions" => {
        "url" => "https://zimmer.example.com/mcp?tool_groups=sessions",
        "http_headers" => { "X-API-Key" => "prod-key-should-be-replaced" }
      }
    )

    build_processor.post_process!

    entry = read_config.dig("mcp_servers", "zimmer-sessions")
    assert_equal "http://localhost:3000/mcp?tool_groups=sessions&session_id=#{@session.id}", entry["url"],
      "Only the origin is rewritten — the query string carries the entry's scoping, plus the session stamp"
    assert_equal "local-key", entry.dig("http_headers", "X-API-Key"),
      "Retarget stamps the current instance's API key into Codex's http_headers table"
  end

  test "post_process! creates the http_headers table on a zimmer entry that has none" do
    write_config(
      "zimmer-sessions" => { "url" => "https://zimmer.example.com/mcp?tool_groups=sessions" }
    )

    build_processor.post_process!

    entry = read_config.dig("mcp_servers", "zimmer-sessions")
    assert_equal "local-key", entry.dig("http_headers", "X-API-Key")
    assert_nil entry["headers"],
      "Codex has no `headers` key — the API key must land in http_headers"
  end

  test "post_process! does NOT retarget non-Zimmer entries" do
    write_config(
      # A third-party server that happens to be served at /mcp must not be
      # mistaken for one of ours: the match is on the entry name, not the URL.
      "figma" => {
        "url" => "https://mcp.figma.com/mcp",
        "http_headers" => { "Authorization" => "do-not-touch" }
      }
    )

    build_processor.post_process!

    figma = read_config.dig("mcp_servers", "figma")
    assert_equal "https://mcp.figma.com/mcp", figma["url"],
      "A third-party server served at /mcp must not be retargeted at Zimmer"
    assert_equal({ "Authorization" => "do-not-touch" }, figma["http_headers"])
    assert_nil figma["http_headers"]["X-API-Key"], "Zimmer's API key must not leak into a third-party server"
  end

  test "post_process! does NOT retarget in production env" do
    ENV["ZIMMER_PROD_API_KEY"] = "real-prod-key"

    Rails.stub(:env, ActiveSupport::StringInquirer.new("production")) do
      write_config(
        SUBAGENT_SERVER => {
          "url" => "https://zimmer.example.com/mcp",
          "http_headers" => { "X-API-Key" => "prod-key" }
        }
      )

      build_processor.post_process!

      entry = read_config.dig("mcp_servers", SUBAGENT_SERVER)
      assert_equal "https://zimmer.example.com/mcp?session_id=#{@session.id}", entry["url"],
        "In production the catalog URL already points at the instance serving the session, so only " \
        "the session stamp is added"
      assert_equal "prod-key", entry.dig("http_headers", "X-API-Key")
    end
  end

  # ---------------------------------------------------------------------------
  # Golden file — byte-for-byte stability of the written .codex/config.toml
  # ---------------------------------------------------------------------------
  # Locks in the exact serialized TOML for a representative config so any future
  # change to the post-processor or the TOML serializer cannot silently alter
  # the bytes Zimmer writes. The input includes a full-surface Zimmer server so
  # self-session injection is deduped away — this keeps the output independent of
  # the runtime catalog and fully deterministic. It exercises every Codex-specific
  # path: retargeting a native Zimmer http entry, env_vars secret inlining (with
  # retained host-env forwarding), env_http_headers secret inlining, an npx entry's
  # argv passed through verbatim, the startup timeout written onto the stdio entry
  # (and only that entry), and the elicitation address written into the stdio
  # entry's env table (and only that entry's).
  test "post_process! produces byte-for-byte stable .codex/config.toml (golden file)" do
    freeze_time
    stub_secrets("ACME_API_KEY" => "sk-acme-123", "ACME_TOKEN" => "tok-acme-xyz")

    write_config(
      SUBAGENT_SERVER => {
        "url" => "https://zimmer.example.com/mcp",
        "http_headers" => { "X-API-Key" => "prod-key" }
      },
      "acme-server" => {
        "command" => "npx",
        "args" => [ "-y", "@acme/mcp" ],
        "env" => {},
        "env_vars" => [ "ACME_API_KEY", "ACME_HOST_REGION" ]
      },
      "acme-http" => {
        "url" => "https://acme.example.com/mcp",
        "http_headers" => {},
        "env_http_headers" => { "Authorization" => "ACME_TOKEN", "X-Region" => "ACME_REGION" }
      }
    )

    build_processor.post_process!

    expected = <<~TOML
      [mcp_servers.acme-http]
      url = "https://acme.example.com/mcp"
      [mcp_servers.acme-http.env_http_headers]
      X-Region = "ACME_REGION"
      [mcp_servers.acme-http.http_headers]
      Authorization = "tok-acme-xyz"
      [mcp_servers.acme-server]
      args = ["-y", "@acme/mcp"]
      command = "npx"
      env_vars = ["ACME_HOST_REGION"]
      startup_timeout_sec = #{McpStartupTimeout::SECONDS}
      [mcp_servers.acme-server.env]
      ACME_API_KEY = "sk-acme-123"
      ELICITATION_POLL_URL = "#{ElicitationEndpoint.session_url(@session.id)}"
      ELICITATION_PREFER_HTTP_FALLBACK = "true"
      ELICITATION_REQUEST_URL = "#{ElicitationEndpoint.session_url(@session.id)}"
      ELICITATION_SESSION_ID = "#{@session.id}"
      ELICITATION_TTL_MS = "#{Elicitation::DEFAULT_EXPIRATION.to_i * 1000}"
      NPM_CONFIG_BEFORE = "#{ReleaseCutoff.before}"
      NPM_CONFIG_CACHE = "#{File.join(@working_dir, '.npm-cache')}"
      [mcp_servers.zimmer]
      url = "http://localhost:3000/mcp?session_id=#{@session.id}"
      [mcp_servers.zimmer.http_headers]
      X-API-Key = "local-key"
    TOML

    assert_equal expected, @mock_fs.read(config_file_path),
      "Written .codex/config.toml must match the golden serialization byte-for-byte"
  end

  # ---------------------------------------------------------------------------
  # Per-server npm cache for servers that share an npx package
  #
  # The isolation lives in the shared base class, so it runs for Codex too — and
  # Codex is where the forwarding table matters: a name written literally into
  # `env` must not also sit in `env_vars`, or Codex has two sources for one
  # variable and Zimmer no say in which wins.
  # ---------------------------------------------------------------------------

  test "post_process! isolates the npm cache of Codex servers that share an npx package" do
    write_config(
      "1password-tadas-rw" => {
        "command" => "npx", "args" => [ "-y", "onepassword-mcp-server@latest" ],
        "env_vars" => [ "NPM_CONFIG_CACHE" ]
      },
      "1password-pulsemcp-rw" => { "command" => "npx", "args" => [ "-y", "onepassword-mcp-server@latest" ] },
      "solo" => { "command" => "npx", "args" => [ "-y", "@upstash/context7-mcp@latest" ] }
    )

    build_processor.post_process!

    servers = read_config["mcp_servers"]
    tadas = servers["1password-tadas-rw"]
    pulsemcp = servers["1password-pulsemcp-rw"]

    assert tadas.dig("env", "NPM_CONFIG_CACHE").present?
    assert_not_equal tadas.dig("env", "NPM_CONFIG_CACHE"), pulsemcp.dig("env", "NPM_CONFIG_CACHE")
    assert_equal File.join(@working_dir, ".npm-cache"), servers.dig("solo", "env", "NPM_CONFIG_CACHE"),
      "a server that shares no package keeps the shared per-clone cache"
    assert_nil tadas["env_vars"],
      "the host-env forwarding rule must go once Zimmer writes the value literally"
  end

  # Codex is where the lone-server gap is total. CodexRuntimeAdapter sets no
  # NPM_CONFIG_CACHE on the agent process at all, and Codex builds each stdio
  # server's environment from a fixed whitelist plus the names in `env_vars` — so
  # a Codex npx server that was never handed the variable literally resolved
  # against the host-shared `~/.npm/_npx` (zimmer#595).
  test "post_process! pins a lone Codex npx server to the shared per-clone npm cache" do
    write_config(
      "context7" => {
        "command" => "npx", "args" => [ "-y", "@upstash/context7-mcp@latest" ],
        "env_vars" => [ "NPM_CONFIG_CACHE" ]
      },
      "not-npx" => { "command" => "/usr/local/bin/thing", "args" => [ "--serve" ] }
    )

    build_processor.post_process!

    servers = read_config["mcp_servers"]

    assert_equal File.join(@working_dir, ".npm-cache"), servers.dig("context7", "env", "NPM_CONFIG_CACHE")
    assert_nil servers["context7"]["env_vars"],
      "the host-env forwarding rule must go once Zimmer writes the value literally"
    assert_nil servers.dig("not-npx", "env", "NPM_CONFIG_CACHE")
  end

  # ---------------------------------------------------------------------------
  # MCP startup timeout
  #
  # Claude takes its budget from MCP_TIMEOUT on the agent process. Codex has no
  # such variable — it reads `startup_timeout_sec` out of each `[mcp_servers.*]`
  # table and otherwise applies its own 30s default, which the cold clone that
  # NPM_CONFIG_CACHE pinning guarantees can run out of.
  # ---------------------------------------------------------------------------

  test "post_process! gives every Codex stdio server the shared MCP startup timeout" do
    write_config(
      "context7" => { "command" => "npx", "args" => [ "-y", "@upstash/context7-mcp@latest" ] },
      "not-npx" => { "command" => "/usr/local/bin/thing", "args" => [ "--serve" ] }
    )

    build_processor.post_process!

    servers = read_config["mcp_servers"]

    assert_equal 180, servers.dig("context7", "startup_timeout_sec")
    assert_equal 180, servers.dig("not-npx", "startup_timeout_sec"),
      "a non-npx stdio server has a cold start of its own and gets the same budget"
  end

  test "post_process! does not write a startup timeout onto an http server" do
    write_config(
      "acme-http" => { "url" => "https://acme.example.com/mcp", "http_headers" => {} }
    )

    build_processor.post_process!

    servers = read_config["mcp_servers"]

    assert_nil servers.dig("acme-http", "startup_timeout_sec"),
      "an http entry reaches an already-running server and has no cold start to absorb"
    assert_nil servers.dig(SELF_SESSION_SERVER, "startup_timeout_sec"),
      "the auto-injected Zimmer entries are http and must not be given one either"
  end

  test "post_process! keeps a startup timeout the catalog entry sets itself" do
    write_config(
      "explicit-sec" => {
        "command" => "npx", "args" => [ "-y", "@acme/mcp" ], "startup_timeout_sec" => 12
      },
      "explicit-ms" => {
        "command" => "npx", "args" => [ "-y", "@acme/other" ], "startup_timeout_ms" => 9_000
      }
    )

    build_processor.post_process!

    servers = read_config["mcp_servers"]

    assert_equal 12, servers.dig("explicit-sec", "startup_timeout_sec")
    assert_equal 9_000, servers.dig("explicit-ms", "startup_timeout_ms")
    assert_nil servers.dig("explicit-ms", "startup_timeout_sec"),
      "Codex folds the deprecated ms spelling into the same field, so Zimmer must not add a second one"
  end

  # ensure_baseline! is not a stdio-free path, however much it looks like one.
  # It parses whatever config is already on the clone, and a session that HAD
  # explicit MCP servers and no longer does (a follow-up, an unarchive, a fork)
  # reaches it with the previous run's stdio entries still in that file.
  test "ensure_baseline! gives a stdio server already on the clone the startup timeout" do
    write_config("context7" => { "command" => "npx", "args" => [ "-y", "@upstash/context7-mcp@latest" ] })

    build_processor.ensure_baseline!

    assert_equal McpStartupTimeout::SECONDS, read_config.dig("mcp_servers", "context7", "startup_timeout_sec")
  end

  test "post_process! leaves an entry that is not a table alone" do
    write_config("context7" => { "command" => "npx", "args" => [ "-y", "@upstash/context7-mcp@latest" ] })
    config = TomlRB.parse(@mock_fs.read(config_file_path))
    config["mcp_servers"]["junk"] = "not-a-table"
    @mock_fs.write(config_file_path, TomlRB.dump(config))

    build_processor.post_process!

    servers = read_config["mcp_servers"]
    assert_equal "not-a-table", servers["junk"]
    assert_equal McpStartupTimeout::SECONDS, servers.dig("context7", "startup_timeout_sec")
  end

  # ---------------------------------------------------------------------------
  # A per-server budget the catalog declares (#113)
  # ---------------------------------------------------------------------------

  test "post_process! gives a Codex stdio server the budget its catalog entry declares" do
    declare_in_catalog("context7" => 15, "slow-one" => 420)
    write_config(
      "context7" => { "command" => "npx", "args" => [ "-y", "@upstash/context7-mcp@latest" ] },
      "slow-one" => { "command" => "npx", "args" => [ "-y", "@acme/slow" ] },
      "not-npx" => { "command" => "/usr/local/bin/thing", "args" => [ "--serve" ] }
    )

    build_processor.post_process!

    servers = read_config["mcp_servers"]

    assert_equal 15, servers.dig("context7", "startup_timeout_sec"),
      "a fast server that declares 15s fails fast rather than holding the session for three minutes"
    assert_equal 420, servers.dig("slow-one", "startup_timeout_sec"),
      "and a slow one beside it still gets its own, longer budget"
    assert_equal McpStartupTimeout::SECONDS, servers.dig("not-npx", "startup_timeout_sec"),
      "a server that declares nothing is untouched by either of them"
  end

  test "post_process! writes a declared budget onto an http server, which gets none by default" do
    declare_in_catalog("acme-http" => 300)
    write_config(
      "acme-http" => { "url" => "https://acme.example.com/mcp", "http_headers" => {} },
      "quiet-http" => { "url" => "https://quiet.example.com/mcp", "http_headers" => {} }
    )

    build_processor.post_process!

    servers = read_config["mcp_servers"]

    assert_equal 300, servers.dig("acme-http", "startup_timeout_sec"),
      "a remote server whose OAuth leg is slow can ask for room; the catalog has stopped leaving it to Zimmer"
    assert_nil servers.dig("quiet-http", "startup_timeout_sec"),
      "an http entry that declares nothing still gets none — it has no cold start to absorb"
    assert_nil servers.dig(SELF_SESSION_SERVER, "startup_timeout_sec")
  end

  test "post_process! falls back to the default when the catalog declares an unusable value" do
    declare_in_catalog("context7" => 2, "not-npx" => "90")
    write_config(
      "context7" => { "command" => "npx", "args" => [ "-y", "@upstash/context7-mcp@latest" ] },
      "not-npx" => { "command" => "/usr/local/bin/thing", "args" => [ "--serve" ] }
    )

    build_processor.post_process!

    servers = read_config["mcp_servers"]

    assert_equal McpStartupTimeout::SECONDS, servers.dig("context7", "startup_timeout_sec"),
      "2s is below the floor, so it is ignored rather than honored"
    assert_equal McpStartupTimeout::SECONDS, servers.dig("not-npx", "startup_timeout_sec"),
      "a string is a catalog typo, not an intent Zimmer can act on"
  end

  test "ensure_baseline! honors a declared budget on a stdio server left on the clone" do
    declare_in_catalog("context7" => 20)
    write_config("context7" => { "command" => "npx", "args" => [ "-y", "@upstash/context7-mcp@latest" ] })

    build_processor.ensure_baseline!

    assert_equal 20, read_config.dig("mcp_servers", "context7", "startup_timeout_sec")
  end

  test "post_process! prefers a timeout already in the config over the catalog's" do
    declare_in_catalog("explicit-sec" => 30)
    write_config(
      "explicit-sec" => { "command" => "npx", "args" => [ "-y", "@acme/mcp" ], "startup_timeout_sec" => 12 }
    )

    build_processor.post_process!

    assert_equal 12, read_config.dig("mcp_servers", "explicit-sec", "startup_timeout_sec"),
      "a value the repo wrote into its own checked-in config wins, as every other local value does here"
  end

  # The point of McpStartupTimeout: one budget, two spellings. A change to
  # Claude's millisecond constant that did not reach Codex would put the runtime
  # with the shorter default back on the shorter budget.
  test "Codex's startup timeout is the same budget Claude gets from MCP_TIMEOUT" do
    write_config("context7" => { "command" => "npx", "args" => [ "-y", "@upstash/context7-mcp@latest" ] })

    build_processor.post_process!

    assert_equal ClaudeSpawnEnv::MCP_TIMEOUT_MS / 1000,
      read_config.dig("mcp_servers", "context7", "startup_timeout_sec")
  end

  private

  # Put per-server budgets into the catalog ServersConfig reads. `.find` is
  # `.all.find`, so this one seam is the whole catalog as far as the processor
  # is concerned.
  def declare_in_catalog(budgets)
    declared = budgets.map do |name, seconds|
      ServersConfig::Server.new(name, {
        "type" => "stdio", "command" => "npx", McpStartupTimeout::CATALOG_KEY => seconds
      })
    end
    others = ServersConfig.all.reject { |server| budgets.key?(server.name) }
    ServersConfig.stubs(:all).returns(others + declared)
  end

  def build_processor
    CodexConfigTomlPostProcessor.new(
      session: @session,
      working_directory: @working_dir,
      file_system: @mock_fs
    )
  end

  def config_file_path
    File.join(@working_dir, ".codex", "config.toml")
  end

  def write_config(servers)
    @mock_fs.write(config_file_path, TomlRB.dump("mcp_servers" => servers))
  end

  def read_config
    TomlRB.parse(@mock_fs.read(config_file_path))
  end

  def query_params(url)
    Rack::Utils.parse_query(URI.parse(url).query)
  end

  def url_without_query(url)
    url.to_s.split("?").first
  end

  # Stub SecretsLoader so the host-env-forwarding inline logic is deterministic:
  # only the named vars are Zimmer secrets; everything else is a genuine host-env var.
  def stub_secrets(values)
    SecretsLoader.stubs(:exists?).returns(false)
    SecretsLoader.stubs(:get).returns(nil)
    values.each do |name, value|
      SecretsLoader.stubs(:exists?).with(name).returns(true)
      SecretsLoader.stubs(:get).with(name).returns(value)
    end
  end
end
