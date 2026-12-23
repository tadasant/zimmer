# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class ClaudeMcpCredentialWriterTest < ActiveSupport::TestCase
  TOKEN_ENDPOINT = "https://auth.example.com/token"
  METADATA_URL = "https://auth.example.com/.well-known/oauth-authorization-server"

  setup do
    @working_directory = Dir.mktmpdir("claude-mcp-writer-test")
    @credentials_file = File.join(@working_directory, ".credentials.json")
    # The path is injected and required — there is no host-global default to
    # forget to relocate (issue #618). A constant that a read resolved at call
    # time could be missed, and then the test would read (and rewrite) the
    # developer's real ~/.claude/.credentials.json. Handing the writer its path
    # makes that impossible rather than unlikely.
    @writer = ClaudeMcpCredentialWriter.new(credentials_path: @credentials_file)
    # Keep tests deterministic across platforms: never touch the real Keychain.
    @writer.stubs(:macos?).returns(false)
    OauthMetadataPin.stubs(:url_for).returns(nil)
    OauthMetadataPin.stubs(:url_for).with(TOKEN_ENDPOINT).returns(METADATA_URL)
  end

  teardown do
    FileUtils.rm_rf(@working_directory) if @working_directory && File.exist?(@working_directory)
  end

  test "credential_key_for delegates to McpOauthCredential.compute_credential_key" do
    server_config = { type: "streamable-http", url: "https://mcp.notion.com/v1/mcp", headers: {} }
    expected = McpOauthCredential.compute_credential_key("notion", server_config)

    assert_equal expected, @writer.credential_key_for("notion", server_config)
  end

  test "write! writes the Claude mcpOAuth entry format to the credentials file" do
    expires_at = Time.at(1_768_098_636).utc
    credential = resolved_credential(
      credential_key: "notion|abc123",
      server_name: "notion",
      server_url: "https://mcp.notion.com/v1/mcp",
      client_id: "client-123",
      access_token: "access-token-xyz",
      refresh_token: "refresh-token-123",
      expires_at: expires_at
    )
    write_mcp_config("notion" => { "type" => "http", "url" => "https://mcp.notion.com/v1/mcp" })

    path = @writer.write!(working_directory: @working_directory, credentials: [ credential ])
    assert_equal @credentials_file, path

    data = JSON.parse(File.read(@credentials_file))
    entry = data.dig("mcpOAuth", "notion|abc123")

    assert_equal "notion", entry["serverName"]
    assert_equal "https://mcp.notion.com/v1/mcp", entry["serverUrl"]
    assert_equal "client-123", entry["clientId"]
    assert_equal "access-token-xyz", entry["accessToken"]
    assert_equal "refresh-token-123", entry["refreshToken"]
    assert_equal "", entry["scope"]
    # expiresAt is milliseconds since epoch
    assert_equal (expires_at.to_f * 1000).to_i, entry["expiresAt"]
  end

  test "write! names the authorization server in the session's MCP config, leaving the rest of it alone" do
    write_mcp_config(
      "notion" => { "type" => "http", "url" => "https://mcp.notion.com/v1/mcp", "oauth" => { "scopes" => "read" } },
      "other" => { "command" => "npx" }
    )

    @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential ])

    assert_equal(
      { "notion" => { "type" => "http", "url" => "https://mcp.notion.com/v1/mcp",
                      "oauth" => { "scopes" => "read", "authServerMetadataUrl" => METADATA_URL } },
        "other" => { "command" => "npx" } },
      read_mcp_config
    )
  end

  test "write! replaces a metadata URL already in the config" do
    write_mcp_config("notion" => { "url" => "https://mcp.notion.com/v1/mcp",
                                   "oauth" => { "authServerMetadataUrl" => "https://elsewhere.example.com/meta" } })

    @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential ])

    assert_equal METADATA_URL, read_mcp_config.dig("notion", "oauth", "authServerMetadataUrl")
  end

  {
    "the authorization server has no metadata Zimmer can confirm" =>
      [ { token_endpoint: "https://unconfirmed.example.com/token" }, "https://mcp.notion.com/v1/mcp" ],
    "the config names another URL for the server" => [ {}, "https://moved.example.com/mcp" ],
    "the config has no entry for the server" => [ {}, nil ]
  }.each do |reason, (overrides, configured_url)|
    test "write! stages the access token alone when #{reason}" do
      write_mcp_config(configured_url ? { "notion" => { "url" => configured_url } } : {})

      @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential(**overrides) ])

      entry = JSON.parse(File.read(@credentials_file)).dig("mcpOAuth", "notion|abc123")
      assert_equal "access-token-xyz", entry["accessToken"]
      assert_not_includes File.read(@credentials_file), "refresh-token-123"
      assert_not_includes read_mcp_config.to_s, "authServerMetadataUrl"
    end
  end

  test "write! stages the access token alone when there is no MCP config or it does not parse" do
    @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential ])
    assert_not_includes File.read(@credentials_file), "refresh-token-123"

    File.write(File.join(@working_directory, ".mcp.json"), "{not json")
    @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential ])
    assert_not_includes File.read(@credentials_file), "refresh-token-123"
  end

  test "write! into a live session counts only a pin that is already there" do
    entry = { "url" => "https://mcp.notion.com/v1/mcp" }
    write_mcp_config("notion" => entry)
    @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential ], live: true)
    assert_not_includes File.read(@credentials_file), "refresh-token-123"
    assert_equal({ "notion" => entry }, read_mcp_config, "a running CLI has already read its config")

    write_mcp_config("notion" => entry.merge("oauth" => { "authServerMetadataUrl" => METADATA_URL }))
    @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential ], live: true)
    assert_includes File.read(@credentials_file), "refresh-token-123"
  end

  test "write! decides per server, whatever else is in the config" do
    write_mcp_config(
      "notion" => { "url" => "https://mcp.notion.com/v1/mcp", "oauth" => "not a hash" },
      "other" => { "url" => "https://other.example.com/mcp" }
    )
    other = resolved_credential(server_name: "@team/other", server_url: "https://other.example.com/mcp",
      credential_key: "other|1", refresh_token: "other-refresh", token_endpoint: "https://unconfirmed.example.com/token")
    scoped = resolved_credential(server_name: "@team/notion")

    @writer.write!(working_directory: @working_directory, credentials: [ scoped, other ])

    entries = JSON.parse(File.read(@credentials_file))["mcpOAuth"]
    assert_equal "refresh-token-123", entries.dig("notion|abc123", "refreshToken")
    assert_not entries["other|1"].key?("refreshToken")
    assert_equal({ "authServerMetadataUrl" => METADATA_URL }, read_mcp_config.dig("notion", "oauth"))
  end

  test "an empty batch before a spawn drops leftover refresh tokens, and a live one leaves them" do
    left_over = { "mcpOAuth" => { "gone|1" => { "serverName" => "gone", "accessToken" => "a", "refreshToken" => "r" } } }
    File.write(@credentials_file, JSON.generate(left_over))

    assert_nil @writer.write!(working_directory: @working_directory, credentials: [], live: true)
    assert_equal left_over, JSON.parse(File.read(@credentials_file))

    assert_nil @writer.write!(working_directory: @working_directory, credentials: [])
    assert_equal({ "serverName" => "gone", "accessToken" => "a" },
      JSON.parse(File.read(@credentials_file)).dig("mcpOAuth", "gone|1"))
  end

  test "write! logs which server went without a refresh token, and no token" do
    write_mcp_config("notion" => { "url" => "https://mcp.notion.com/v1/mcp" })
    lines = []
    Rails.logger.stubs(:warn).with { |line| lines << line }

    @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential ])
    assert_empty lines

    unconfirmed = resolved_credential(token_endpoint: "https://unconfirmed.example.com/token")
    @writer.write!(working_directory: @working_directory, credentials: [ unconfirmed ])
    assert_equal 1, lines.size
    assert_includes lines.sole, "No authorization server pin for: notion."
    assert_no_match(/refresh-token-123|access-token-xyz/, lines.sole)
  end

  test "write! drops a refresh token an earlier turn left when it stages none" do
    expires_ms = (2.hours.from_now.to_f * 1000).to_i
    File.write(@credentials_file, JSON.generate("mcpOAuth" => { "notion|abc123" => {
      "serverName" => "notion", "accessToken" => "newer-access", "refreshToken" => "left-over-refresh",
      "expiresAt" => expires_ms
    } }))
    lines = []
    Rails.logger.stubs(:warn).with { |line| lines << line }

    @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential ])
    assert lines.one? { |line| line.include?("Dropped a refresh token newer than Zimmer's for: notion") }

    entry = JSON.parse(File.read(@credentials_file)).dig("mcpOAuth", "notion|abc123")
    assert_equal "newer-access", entry["accessToken"]
    assert_not entry.key?("refreshToken")
  end

  test "write! omits expiresAt and refreshToken when absent" do
    credential = resolved_credential(
      credential_key: "noexpiry|def456",
      refresh_token: nil,
      expires_at: nil
    )

    @writer.write!(working_directory: @working_directory, credentials: [ credential ])

    entry = JSON.parse(File.read(@credentials_file)).dig("mcpOAuth", "noexpiry|def456")
    assert_not entry.key?("expiresAt"), "expiresAt should be omitted when expires_at is nil"
    assert_not entry.key?("refreshToken"), "refreshToken should be omitted when refresh_token is nil"
  end

  test "write! merges with existing credentials and preserves unrelated keys" do
    File.write(@credentials_file, JSON.pretty_generate({
      "claudeAiOauth" => { "accessToken" => "keep-me" },
      "mcpOAuth" => { "existing|key" => { "serverName" => "existing" } }
    }))

    @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential(credential_key: "new|key") ])

    data = JSON.parse(File.read(@credentials_file))
    assert_equal "keep-me", data.dig("claudeAiOauth", "accessToken"), "unrelated top-level keys must be preserved"
    assert data.dig("mcpOAuth", "existing|key").present?, "existing mcpOAuth entries must be preserved"
    assert data.dig("mcpOAuth", "new|key").present?, "new mcpOAuth entry must be merged in"
  end

  test "write! writes the file with 0600 permissions" do
    @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential ])

    mode = File.stat(@credentials_file).mode & 0o777
    assert_equal 0o600, mode
  end

  test "write! returns nil when there are no credentials" do
    assert_nil @writer.write!(working_directory: @working_directory, credentials: [])
    assert_not File.exist?(@credentials_file), "no file should be written when there are no credentials"
  end

  test "write! on macOS writes hex-encoded JSON to the Keychain" do
    @writer.stubs(:macos?).returns(true)
    @writer.stubs(:read_keychain_data).returns({})

    captured_stdin = nil
    success_status = mock("status")
    success_status.stubs(:success?).returns(true)
    Open3.stubs(:capture3).with do |*args, **kwargs|
      captured_stdin = kwargs[:stdin_data] if args == [ "security", "-i" ]
      true
    end.returns([ "", "", success_status ])

    credential = resolved_credential(credential_key: "notion|abc123", access_token: "access-token-xyz")

    @writer.write!(working_directory: @working_directory, credentials: [ credential ])

    assert_match(/add-generic-password -U -a/, captured_stdin)
    # The hex blob decodes back to the merged credentials JSON.
    hex = captured_stdin[/-X "([0-9a-f]+)"/, 1]
    decoded = JSON.parse([ hex ].pack("H*"))
    assert_equal "access-token-xyz", decoded.dig("mcpOAuth", "notion|abc123", "accessToken")
  end

  # --- merge-guard: preserve fresher runtime-written tokens ---

  test "write! preserves an existing entry that is still valid and fresher than Zimmer's" do
    runtime_expiry_ms = (2.hours.from_now.to_f * 1000).to_i
    File.write(@credentials_file, JSON.pretty_generate({
      "mcpOAuth" => {
        "notion|abc123" => {
          "serverName" => "notion",
          "accessToken" => "runtime-fresh-token",
          "expiresAt" => runtime_expiry_ms
        }
      }
    }))

    # Zimmer's incoming token expires sooner than the runtime one.
    zimmer_credential = resolved_credential(
      credential_key: "notion|abc123",
      access_token: "zimmer-stale-token",
      expires_at: 1.hour.from_now
    )

    @writer.write!(working_directory: @working_directory, credentials: [ zimmer_credential ])

    entry = JSON.parse(File.read(@credentials_file)).dig("mcpOAuth", "notion|abc123")
    assert_equal "runtime-fresh-token", entry["accessToken"], "must keep the fresher runtime token"
  end

  test "write! overwrites an existing entry that Zimmer's token is newer than" do
    runtime_expiry_ms = (1.hour.from_now.to_f * 1000).to_i
    File.write(@credentials_file, JSON.pretty_generate({
      "mcpOAuth" => {
        "notion|abc123" => {
          "serverName" => "notion",
          "accessToken" => "runtime-older-token",
          "expiresAt" => runtime_expiry_ms
        }
      }
    }))

    zimmer_credential = resolved_credential(
      credential_key: "notion|abc123",
      access_token: "zimmer-newer-token",
      expires_at: 3.hours.from_now
    )

    @writer.write!(working_directory: @working_directory, credentials: [ zimmer_credential ])

    entry = JSON.parse(File.read(@credentials_file)).dig("mcpOAuth", "notion|abc123")
    assert_equal "zimmer-newer-token", entry["accessToken"], "Zimmer's newer token must win"
  end

  test "write! overwrites an existing entry that has already expired" do
    runtime_expiry_ms = (1.hour.ago.to_f * 1000).to_i
    File.write(@credentials_file, JSON.pretty_generate({
      "mcpOAuth" => {
        "notion|abc123" => {
          "serverName" => "notion",
          "accessToken" => "runtime-expired-token",
          "expiresAt" => runtime_expiry_ms
        }
      }
    }))

    zimmer_credential = resolved_credential(
      credential_key: "notion|abc123",
      access_token: "zimmer-token",
      expires_at: 1.hour.from_now
    )

    @writer.write!(working_directory: @working_directory, credentials: [ zimmer_credential ])

    entry = JSON.parse(File.read(@credentials_file)).dig("mcpOAuth", "notion|abc123")
    assert_equal "zimmer-token", entry["accessToken"], "Zimmer's token must replace the expired runtime token"
  end

  test "write! overwrites an existing entry that has no recorded expiry" do
    File.write(@credentials_file, JSON.pretty_generate({
      "mcpOAuth" => {
        "notion|abc123" => {
          "serverName" => "notion",
          "accessToken" => "runtime-no-expiry-token"
        }
      }
    }))

    zimmer_credential = resolved_credential(
      credential_key: "notion|abc123",
      access_token: "zimmer-token",
      expires_at: 1.hour.from_now
    )

    @writer.write!(working_directory: @working_directory, credentials: [ zimmer_credential ])

    entry = JSON.parse(File.read(@credentials_file)).dig("mcpOAuth", "notion|abc123")
    assert_equal "zimmer-token", entry["accessToken"], "Zimmer's entry must win when existing has no expiry"
  end

  test "write! keeps a still-valid runtime entry when Zimmer's incoming token has no expiry" do
    runtime_expiry_ms = (2.hours.from_now.to_f * 1000).to_i
    File.write(@credentials_file, JSON.pretty_generate({
      "mcpOAuth" => {
        "notion|abc123" => {
          "serverName" => "notion",
          "accessToken" => "runtime-valid-token",
          "expiresAt" => runtime_expiry_ms
        }
      }
    }))

    # Zimmer's incoming token has no recorded expiry — it is not demonstrably fresher
    # than the still-valid runtime entry, so the runtime entry is preserved.
    zimmer_credential = resolved_credential(
      credential_key: "notion|abc123",
      access_token: "zimmer-no-expiry-token",
      expires_at: nil
    )

    @writer.write!(working_directory: @working_directory, credentials: [ zimmer_credential ])

    entry = JSON.parse(File.read(@credentials_file)).dig("mcpOAuth", "notion|abc123")
    assert_equal "runtime-valid-token", entry["accessToken"], "must keep the still-valid runtime token when Zimmer's has no expiry"
  end

  test "read_runtime_credentials parses mcpOAuth entries into snapshots" do
    expires_ms = ((Time.current + 42.minutes).to_f * 1000).to_i
    File.write(@credentials_file, JSON.generate(
      "mcpOAuth" => {
        "notion|abc123" => {
          "serverName" => "notion",
          "accessToken" => "on-disk-access",
          "refreshToken" => "on-disk-refresh",
          "expiresAt" => expires_ms
        }
      }
    ))

    snapshots = @writer.read_runtime_credentials

    snapshot = snapshots["notion|abc123"]
    assert_equal "on-disk-access", snapshot.access_token
    assert_equal "on-disk-refresh", snapshot.refresh_token
    # expiresAt (ms) is parsed back into a Time
    assert_in_delta expires_ms / 1000, snapshot.expires_at.to_i, 1
  end

  test "read_runtime_credentials leaves expires_at nil when the entry has no expiresAt" do
    File.write(@credentials_file, JSON.generate(
      "mcpOAuth" => { "notion|abc123" => { "accessToken" => "a", "refreshToken" => "r" } }
    ))

    snapshots = @writer.read_runtime_credentials

    assert_nil snapshots["notion|abc123"].expires_at
  end

  test "read_runtime_credentials returns {} when the file is absent" do
    missing = File.join(@working_directory, "does-not-exist.json")

    snapshots = @writer.read_runtime_credentials

    assert_empty snapshots
  end

  test "read_runtime_credentials returns {} when the file is corrupt" do
    File.write(@credentials_file, "{ not json")

    snapshots = @writer.read_runtime_credentials

    assert_empty snapshots
  end

  test "read_runtime_credentials round-trips what write! stored" do
    write_mcp_config("notion" => { "url" => "https://mcp.notion.com/v1/mcp" })
    expires_at = Time.at(1_768_098_636).utc
    credential = resolved_credential(
      credential_key: "notion|abc123",
      access_token: "written-access",
      refresh_token: "written-refresh",
      expires_at: expires_at
    )

    @writer.write!(working_directory: @working_directory, credentials: [ credential ])
    snapshots = @writer.read_runtime_credentials

    snapshot = snapshots["notion|abc123"]
    assert_equal "written-access", snapshot.access_token
    assert_equal "written-refresh", snapshot.refresh_token
    assert_equal expires_at.to_i, snapshot.expires_at.to_i
  end

  test "clear_needs_auth_cache removes only the named servers from the host-global cache" do
    cache_path = File.join(@working_directory, "mcp-needs-auth-cache.json")
    File.write(cache_path, {
      "reframe-secrets" => { "timestamp" => 1 },
      "github-rufus" => { "timestamp" => 2 },
      "linear" => { "timestamp" => 3 }
    }.to_json)

    cleared = @writer.clear_needs_auth_cache([ "reframe-secrets", "linear", "not-present" ])
    # Order follows the requested list (names & keys), and "not-present" is dropped.
    assert_equal %w[reframe-secrets linear], cleared

    remaining = JSON.parse(File.read(cache_path))
    assert_equal %w[github-rufus], remaining.keys
  end

  test "clear_needs_auth_cache is a no-op when the cache file is absent" do
    assert_equal [], @writer.clear_needs_auth_cache([ "reframe-secrets" ])
  end

  test "clear_needs_auth_cache is a no-op for an empty server list" do
    cache_path = File.join(@working_directory, "mcp-needs-auth-cache.json")
    File.write(cache_path, { "reframe-secrets" => { "timestamp" => 1 } }.to_json)

    assert_equal [], @writer.clear_needs_auth_cache([])

    # Untouched.
    assert_equal %w[reframe-secrets], JSON.parse(File.read(cache_path)).keys
  end

  test "clear_needs_auth_cache tolerates a corrupt cache file without raising" do
    cache_path = File.join(@working_directory, "mcp-needs-auth-cache.json")
    File.write(cache_path, "{not valid json")

    assert_equal [], @writer.clear_needs_auth_cache([ "reframe-secrets" ])
  end

  # GitHub issue #222: force-expiring a revoked credential in the DB only sticks
  # if the runtime's copy goes too. The on-disk entry keeps its original future
  # expiry, so McpOauthRuntimeReconciler reads it as a strictly newer pair and
  # adopts the dead tokens back on the next spawn.
  test "delete_credentials removes the entry so there is nothing left to adopt" do
    revoked = resolved_credential(credential_key: "notion|abc123", server_name: "notion")
    keeper = resolved_credential(credential_key: "linear|def456", server_name: "linear")

    @writer.write!(working_directory: @working_directory, credentials: [ revoked, keeper ])

    assert_equal [ "notion|abc123" ], @writer.delete_credentials([ "notion|abc123" ])

    remaining = @writer.read_runtime_credentials
    assert_nil remaining["notion|abc123"], "a deleted entry must not be readable by the reconciler"
    assert remaining.key?("linear|def456"), "must not disturb another server's credential"

    data = JSON.parse(File.read(@credentials_file))
    assert_equal [ "linear|def456" ], data["mcpOAuth"].keys
  end

  test "delete_credentials preserves non-mcpOAuth keys in the credential store" do
    File.write(@credentials_file, JSON.generate(
      "claudeAiOauth" => { "accessToken" => "account-token" },
      "mcpOAuth" => { "notion|abc123" => { "accessToken" => "dead" } }
    ))

    assert_equal [ "notion|abc123" ], @writer.delete_credentials([ "notion|abc123" ])

    data = JSON.parse(File.read(@credentials_file))
    assert_equal({ "accessToken" => "account-token" }, data["claudeAiOauth"])
    assert_empty data["mcpOAuth"]
  end

  test "delete_credentials is a no-op for a missing store, unknown key, or empty list" do
    assert_equal [], @writer.delete_credentials([ "notion|abc123" ])

    @writer.write!(working_directory: @working_directory, credentials: [ resolved_credential(credential_key: "notion|abc123") ])

    assert_equal [], @writer.delete_credentials([ "unknown|000" ])
    assert_equal [], @writer.delete_credentials([])
    assert @writer.read_runtime_credentials.key?("notion|abc123")
  end

  test "delete_credentials tolerates a corrupt credential store without raising" do
    File.write(@credentials_file, "{not valid json")

    assert_equal [], @writer.delete_credentials([ "notion|abc123" ])
  end

  private

  def write_mcp_config(servers)
    File.write(File.join(@working_directory, ".mcp.json"), JSON.generate("mcpServers" => servers))
  end

  def read_mcp_config
    JSON.parse(File.read(File.join(@working_directory, ".mcp.json"))).fetch("mcpServers")
  end

  def resolved_credential(**overrides)
    defaults = {
      server_name: "notion",
      server_url: "https://mcp.notion.com/v1/mcp",
      client_id: "client-123",
      access_token: "access-token-xyz",
      refresh_token: "refresh-token-123",
      expires_at: Time.at(1_768_098_636).utc,
      scope: nil,
      headers: {},
      credential_key: "notion|abc123",
      token_endpoint: TOKEN_ENDPOINT
    }
    ResolvedMcpCredential.new(**defaults.merge(overrides))
  end

  # Swaps the frozen credentials-path constant to a temp file for the duration of
  # the block so tests never touch the real ~/.claude/.credentials.json.
end
