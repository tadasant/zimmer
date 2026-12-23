# frozen_string_literal: true

require "test_helper"
require "minitest/mock"
require "mocha/minitest"

class McpOauthCredentialInjectorTest < ActiveSupport::TestCase
  # The runtime credential stores are HOST-GLOBAL files — ~/.claude/.credentials.json
  # is the developer's (and, on a Zimmer box, the running fleet's) real one. The
  # injector resolves a REAL writer for any session carrying a real runtime bundle,
  # so a test that lets a credential resolve and forgets to stub the writer merges
  # fixture tokens straight into it. That is not hypothetical: writing this file's
  # per-runtime coverage put `notion|<fixture key>` — client id
  # `agent-orchestrator-test`, access token `test-access-token-12345` — into a live
  # store next to the real credentials.
  #
  # So no test here opts IN to isolation; every test gets it, for both runtimes and
  # for the session-scoped Claude config dir, and a test that wants specific
  # on-disk entries layers with_claude_runtime_store / with_codex_runtime_store on
  # top of an already-redirected path.
  # Claude Code is absent from this map deliberately: its store is not a constant
  # but the session's own CLAUDE_CONFIG_DIR, redirected through the
  # CLAUDE_SESSION_CONFIG_DIR env var below (issue #618).
  REDIRECTED_CREDENTIAL_STORES = {
    CodexMcpCredentialWriter => :CODEX_CREDENTIALS_PATH
  }.freeze

  setup do
    @session = sessions(:active_session)
    @working_directory = Dir.mktmpdir("mcp-oauth-test")
    @runtime_store_dir = Dir.mktmpdir("mcp-oauth-runtime-stores")
    redirect_runtime_credential_stores(@runtime_store_dir)
  end

  teardown do
    restore_runtime_credential_stores
    FileUtils.rm_rf(@runtime_store_dir) if @runtime_store_dir
    FileUtils.rm_rf(@working_directory) if @working_directory && File.exist?(@working_directory)
  end

  # Points every runtime credential store at a per-test temp directory. The paths
  # are constants read at writer-construction time, so swapping them before any
  # writer is built is enough; #macos? goes with them, because the Claude writer
  # mirrors to the login Keychain, which no test may touch either.
  def redirect_runtime_credential_stores(dir)
    @original_credential_store_paths = {}

    REDIRECTED_CREDENTIAL_STORES.each do |klass, const|
      @original_credential_store_paths[klass] = klass.const_get(const)
      klass.send(:remove_const, const)
      klass.const_set(const, File.join(dir, klass.name, ".credentials.json"))
      klass.any_instance.stubs(:macos?).returns(false)
    end

    # The only path a Claude writer resolves to: .for_session reads the session's
    # own config dir. #macos? goes with it — the Claude writer mirrors to the
    # login Keychain, which no test may touch either.
    ClaudeMcpCredentialWriter.any_instance.stubs(:macos?).returns(false)
    @original_session_config_dir = ENV["CLAUDE_SESSION_CONFIG_DIR"]
    ENV["CLAUDE_SESSION_CONFIG_DIR"] = File.join(dir, "session-config")

    # Pi's store is not a constant — PiMcpCredentialWriter resolves it per call,
    # honouring the adapter's own MCP_OAUTH_DIR override ahead of Pi's agent
    # directory. Redirecting through that override is what keeps a Pi credential
    # out of the box's REAL ~/.pi/agent/mcp-oauth; writing this file's Pi
    # coverage put a fixture entry there once already.
    @original_mcp_oauth_dir = ENV["MCP_OAUTH_DIR"]
    ENV["MCP_OAUTH_DIR"] = File.join(dir, "pi-mcp-oauth")
  end

  def restore_runtime_credential_stores
    ENV["MCP_OAUTH_DIR"] = @original_mcp_oauth_dir
    ENV["CLAUDE_SESSION_CONFIG_DIR"] = @original_session_config_dir

    @original_credential_store_paths&.each do |klass, path|
      const = REDIRECTED_CREDENTIAL_STORES[klass]
      klass.send(:remove_const, const)
      klass.const_set(const, path)
    end
  end

  # Test that check_credentials_status attempts refresh for expired tokens with refresh_token
  test "check_credentials_status attempts refresh for expired token with refresh_token" do
    credential = mcp_oauth_credentials(:expired_with_refresh)

    # Use a mock session that returns our test server without validation
    mock_session = mock_claude_session([ "refreshable-server" ])

    server_config = mock_server_config(
      name: "refreshable-server",
      type: "streamable-http",
      url: "https://refreshable.example.com/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "refreshable-server" ? server_config : nil }) do
      # Update the credential's key to match what compute_credential_key would generate
      expected_key = McpOauthCredential.compute_credential_key("refreshable-server", {
        type: "streamable-http",
        url: "https://refreshable.example.com/mcp",
        headers: {}
      })
      credential.update_column(:credential_key, expected_key)

      # Stub the HTTP refresh call to return a successful response
      successful_refresh_response = Net::HTTPSuccess.new("1.1", "200", "OK")
      successful_refresh_response.stubs(:code).returns("200")
      successful_refresh_response.stubs(:body).returns({
        access_token: "new-access-token",
        refresh_token: "new-refresh-token",
        expires_in: 3600
      }.to_json)

      stub_token_post(successful_refresh_response) do
        injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)

        # Before check_credentials_status, the credential is expired
        assert_not credential.active?, "Credential should be expired before refresh"

        status = injector.check_credentials_status

        # After check_credentials_status, token should be refreshed
        credential.reload
        assert credential.active?, "Credential should be active after refresh"
        assert_equal "new-access-token", credential.access_token
        assert_equal "new-refresh-token", credential.refresh_token

        # Status should reflect the refreshed credential as valid
        server_status = status["refreshable-server"]
        assert server_status[:has_credential], "Should have credential after refresh"
        assert server_status[:credential_valid], "Credential should be valid after refresh"
      end
    end
  end

  test "check_credentials_status marks credential as invalid when refresh fails" do
    credential = mcp_oauth_credentials(:expired_with_refresh)

    mock_session = mock_claude_session([ "refreshable-server" ])

    server_config = mock_server_config(
      name: "refreshable-server",
      type: "streamable-http",
      url: "https://refreshable.example.com/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "refreshable-server" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("refreshable-server", {
        type: "streamable-http",
        url: "https://refreshable.example.com/mcp",
        headers: {}
      })
      credential.update_column(:credential_key, expected_key)

      # Stub the HTTP refresh call to return a failure
      failed_refresh_response = Net::HTTPUnauthorized.new("1.1", "401", "Unauthorized")
      failed_refresh_response.stubs(:code).returns("401")
      failed_refresh_response.stubs(:body).returns({ error: "invalid_grant" }.to_json)

      stub_token_post(failed_refresh_response) do
        injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
        status = injector.check_credentials_status

        # Credential should still exist but be invalid (refresh failed)
        server_status = status["refreshable-server"]
        assert server_status[:has_credential], "Should still have credential"
        assert_not server_status[:credential_valid], "Credential should be invalid after failed refresh"
      end
    end
  end

  test "check_credentials_status does not attempt refresh for expired token without refresh_token" do
    credential = mcp_oauth_credentials(:expired)

    mock_session = mock_claude_session([ "expired-server" ])

    server_config = mock_server_config(
      name: "expired-server",
      type: "streamable-http",
      url: "https://expired.example.com/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "expired-server" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("expired-server", {
        type: "streamable-http",
        url: "https://expired.example.com/mcp",
        headers: {}
      })
      credential.update_column(:credential_key, expected_key)

      # The refresh post should NOT be attempted since there's no refresh token
      stub_token_post(->(*) { raise "Should not attempt refresh without refresh_token" }) do
        injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
        status = injector.check_credentials_status

        # Credential should exist but be invalid (can't refresh)
        server_status = status["expired-server"]
        assert server_status[:has_credential], "Should have credential record"
        assert_not server_status[:credential_valid], "Credential should be invalid (expired, no refresh)"
      end
    end
  end

  test "check_credentials_status skips refresh for active (non-expired) tokens" do
    credential = mcp_oauth_credentials(:notion)

    mock_session = mock_claude_session([ "notion" ])

    server_config = mock_server_config(
      name: "notion",
      type: "streamable-http",
      url: "https://mcp.notion.com/v1/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "notion" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("notion", {
        type: "streamable-http",
        url: "https://mcp.notion.com/v1/mcp",
        headers: {}
      })
      credential.update_column(:credential_key, expected_key)

      # The refresh post should NOT be attempted for active tokens
      stub_token_post(->(*) { raise "Should not refresh active token" }) do
        injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
        status = injector.check_credentials_status

        # Credential should be valid without refresh
        server_status = status["notion"]
        assert server_status[:has_credential], "Should have credential"
        assert server_status[:credential_valid], "Credential should be valid (not expired)"
      end
    end
  end

  test "check_credentials_status returns empty hash when no mcp_servers configured" do
    mock_session = mock_claude_session(nil)

    injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
    status = injector.check_credentials_status

    assert_equal({}, status)
  end

  test "check_credentials_status only checks remote server types" do
    mock_session = mock_claude_session([ "local-server" ])

    server_config = mock_server_config(
      name: "local-server",
      type: "stdio",  # stdio is local, not remote
      url: nil
    )

    ServersConfig.stub(:find, ->(name) { name == "local-server" ? server_config : nil }) do
      injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
      status = injector.check_credentials_status

      # Local server types should be skipped entirely
      assert_not status.key?("local-server"), "Should skip local server types"
    end
  end

  test "check_credentials_status preserves existing refresh_token when server does not return new one" do
    credential = mcp_oauth_credentials(:expired_with_refresh)
    original_refresh_token = credential.refresh_token

    mock_session = mock_claude_session([ "refreshable-server" ])

    server_config = mock_server_config(
      name: "refreshable-server",
      type: "streamable-http",
      url: "https://refreshable.example.com/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "refreshable-server" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("refreshable-server", {
        type: "streamable-http",
        url: "https://refreshable.example.com/mcp",
        headers: {}
      })
      credential.update_column(:credential_key, expected_key)

      # Stub response WITHOUT a new refresh token
      successful_refresh_response = Net::HTTPSuccess.new("1.1", "200", "OK")
      successful_refresh_response.stubs(:code).returns("200")
      successful_refresh_response.stubs(:body).returns({
        access_token: "new-access-token",
        # No refresh_token in response - server keeps the same one
        expires_in: 3600
      }.to_json)

      stub_token_post(successful_refresh_response) do
        injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
        injector.check_credentials_status

        credential.reload
        # Original refresh token should be preserved
        assert_equal original_refresh_token, credential.refresh_token
        assert_equal "new-access-token", credential.access_token
      end
    end
  end

  test "check_credentials_status handles network timeout gracefully" do
    credential = mcp_oauth_credentials(:expired_with_refresh)

    mock_session = mock_claude_session([ "refreshable-server" ])

    server_config = mock_server_config(
      name: "refreshable-server",
      type: "streamable-http",
      url: "https://refreshable.example.com/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "refreshable-server" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("refreshable-server", {
        type: "streamable-http",
        url: "https://refreshable.example.com/mcp",
        headers: {}
      })
      credential.update_column(:credential_key, expected_key)

      # Stub the HTTP call to raise a timeout error
      stub_token_post(->(*) { raise Timeout::Error, "Connection timed out" }) do
        injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)

        # Should not raise, should handle gracefully
        status = injector.check_credentials_status

        # Credential should still exist but be invalid
        server_status = status["refreshable-server"]
        assert server_status[:has_credential], "Should still have credential"
        assert_not server_status[:credential_valid], "Credential should be invalid after timeout"
      end
    end
  end

  test "check_credentials_status sets requires_reauth when refresh is permanently invalid" do
    credential = mcp_oauth_credentials(:expired_with_refresh)

    mock_session = mock_claude_session([ "refreshable-server" ])

    server_config = mock_server_config(
      name: "refreshable-server",
      type: "streamable-http",
      url: "https://refreshable.example.com/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "refreshable-server" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("refreshable-server", {
        type: "streamable-http",
        url: "https://refreshable.example.com/mcp",
        headers: {}
      })
      credential.update_column(:credential_key, expected_key)

      # Stub the HTTP refresh call to return a failure
      failed_refresh_response = Net::HTTPUnauthorized.new("1.1", "401", "Unauthorized")
      failed_refresh_response.stubs(:code).returns("401")
      failed_refresh_response.stubs(:body).returns({ error: "invalid_grant" }.to_json)

      PreregisteredOauthConfig.stub(:find_for_server, nil) do
        stub_token_post(failed_refresh_response) do
          injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
          status = injector.check_credentials_status

          server_status = status["refreshable-server"]
          assert server_status[:has_credential], "Should have credential"
          assert_not server_status[:credential_valid], "Should be invalid"
          assert_not server_status[:refresh_failed], "Permanent invalidation clears refresh capability"
          assert server_status[:requires_reauth], "Should require re-auth when refresh token is invalid"
        end
      end
    end
  end

  test "check_credentials_status does not set refresh_failed for active tokens" do
    credential = mcp_oauth_credentials(:notion)

    mock_session = mock_claude_session([ "notion" ])

    server_config = mock_server_config(
      name: "notion",
      type: "streamable-http",
      url: "https://mcp.notion.com/v1/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "notion" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("notion", {
        type: "streamable-http",
        url: "https://mcp.notion.com/v1/mcp",
        headers: {}
      })
      credential.update_column(:credential_key, expected_key)

      PreregisteredOauthConfig.stub(:find_for_server, nil) do
        stub_token_post(->(*) { raise "Should not refresh active token" }) do
          injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
          status = injector.check_credentials_status

          server_status = status["notion"]
          assert server_status[:credential_valid], "Should be valid"
          assert_not server_status[:refresh_failed], "Should not flag refresh_failed for active token"
          assert_not server_status[:requires_reauth], "Should not require re-auth for active token"
        end
      end
    end
  end

  test "check_credentials_status does not set refresh_failed for expired token without refresh capability" do
    credential = mcp_oauth_credentials(:expired)

    mock_session = mock_claude_session([ "expired-server" ])

    server_config = mock_server_config(
      name: "expired-server",
      type: "streamable-http",
      url: "https://expired.example.com/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "expired-server" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("expired-server", {
        type: "streamable-http",
        url: "https://expired.example.com/mcp",
        headers: {}
      })
      credential.update_column(:credential_key, expected_key)

      PreregisteredOauthConfig.stub(:find_for_server, nil) do
        stub_token_post(->(*) { raise "Should not attempt refresh" }) do
          injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
          status = injector.check_credentials_status

          server_status = status["expired-server"]
          assert_not server_status[:credential_valid], "Should be invalid"
          assert_not server_status[:refresh_failed], "Should not flag refresh_failed without refresh capability"
          assert server_status[:requires_reauth], "Should require re-auth without refresh capability"
        end
      end
    end
  end

  test "check_credentials_status requires reauth for expired token missing token_endpoint" do
    credential = mcp_oauth_credentials(:expired_with_refresh)
    credential.update!(token_endpoint: nil)

    mock_session = mock_claude_session([ "refreshable-server" ])

    server_config = mock_server_config(
      name: "refreshable-server",
      type: "streamable-http",
      url: "https://refreshable.example.com/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "refreshable-server" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("refreshable-server", {
        type: "streamable-http",
        url: "https://refreshable.example.com/mcp",
        headers: {}
      })
      credential.update_column(:credential_key, expected_key)

      PreregisteredOauthConfig.stub(:find_for_server, nil) do
        stub_token_post(->(*) { raise "Should not attempt refresh without token_endpoint" }) do
          injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
          status = injector.check_credentials_status

          server_status = status["refreshable-server"]
          assert_not server_status[:credential_valid], "Should be invalid"
          assert_not server_status[:refresh_failed], "Should not flag refresh_failed without refresh capability"
          assert server_status[:requires_reauth], "Should require re-auth without token_endpoint"
        end
      end
    end
  end

  test "check_credentials_status skips servers with a static Authorization header" do
    mock_session = mock_claude_session([ "static-bearer-server" ])

    server_config = mock_server_config(
      name: "static-bearer-server",
      type: "streamable-http",
      url: "https://mcp.example.com/mcp",
      headers: { "Authorization" => "Bearer some-static-token" }
    )

    ServersConfig.stub(:find, ->(name) { name == "static-bearer-server" ? server_config : nil }) do
      # OAuth probing must NOT happen when a static Authorization header is configured.
      # Stubbing Net::HTTP to raise ensures any probe attempt fails the test.
      Net::HTTP.stub(:new, ->(*) { raise "Should not probe a server with static Authorization header" }) do
        injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
        status = injector.check_credentials_status

        assert_not status.key?("static-bearer-server"),
          "Server with static Authorization header should be omitted from OAuth status (gate skipped)"
      end
    end
  end

  test "check_credentials_status matches Authorization header case-insensitively" do
    mock_session = mock_claude_session([ "lowercase-auth-server" ])

    server_config = mock_server_config(
      name: "lowercase-auth-server",
      type: "streamable-http",
      url: "https://mcp.example.com/mcp",
      headers: { "authorization" => "Bearer some-token" }
    )

    ServersConfig.stub(:find, ->(name) { name == "lowercase-auth-server" ? server_config : nil }) do
      injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
      status = injector.check_credentials_status

      assert_not status.key?("lowercase-auth-server"),
        "Server with lowercase 'authorization' header should be skipped (HTTP headers are case-insensitive)"
    end
  end

  test "check_credentials_status does not skip servers with empty Authorization header value" do
    mock_session = mock_claude_session([ "empty-auth-server" ])

    server_config = mock_server_config(
      name: "empty-auth-server",
      type: "streamable-http",
      url: "https://mcp.example.com/mcp",
      headers: { "Authorization" => "" }
    )

    ServersConfig.stub(:find, ->(name) { name == "empty-auth-server" ? server_config : nil }) do
      PreregisteredOauthConfig.stub(:find_for_server, nil) do
        injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
        status = injector.check_credentials_status

        # Empty value is a misconfiguration, not intent — keep the OAuth gate active
        assert status.key?("empty-auth-server"),
          "Server with empty Authorization header value must NOT be skipped"
      end
    end
  end

  test "check_credentials_status skips servers whose Authorization header still contains ${VAR} placeholders" do
    # Locks in the documented contract: presence of an Authorization entry signals
    # operator intent to use a static header credential, regardless of whether
    # ${VAR} placeholders have been resolved. AirPrepareService runs before the
    # OAuth gate and would raise on missing env vars, so an unresolved placeholder
    # reaching this code means the operator configured one and we should respect
    # their intent, not fall through to OAuth discovery.
    mock_session = mock_claude_session([ "placeholder-server" ])

    server_config = mock_server_config(
      name: "placeholder-server",
      type: "streamable-http",
      url: "https://mcp.example.com/mcp",
      headers: { "Authorization" => "Bearer ${SOME_TOKEN}" }
    )

    ServersConfig.stub(:find, ->(name) { name == "placeholder-server" ? server_config : nil }) do
      Net::HTTP.stub(:new, ->(*) { raise "Should not probe a server with static Authorization header" }) do
        injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
        status = injector.check_credentials_status

        assert_not status.key?("placeholder-server"),
          "Server with ${VAR} placeholder Authorization header should still be skipped (operator intent)"
      end
    end
  end

  test "check_credentials_status still gates servers without an Authorization header" do
    mock_session = mock_claude_session([ "no-auth-server" ])

    server_config = mock_server_config(
      name: "no-auth-server",
      type: "streamable-http",
      url: "https://mcp.example.com/mcp",
      headers: { "X-Other-Header" => "value" }
    )

    ServersConfig.stub(:find, ->(name) { name == "no-auth-server" ? server_config : nil }) do
      PreregisteredOauthConfig.stub(:find_for_server, nil) do
        injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
        status = injector.check_credentials_status

        # Server has no static auth credential, so it must remain in the status hash
        # so the gate sites can probe and (if needed) require OAuth.
        assert status.key?("no-auth-server"),
          "Server without Authorization header must continue to be checked by the OAuth gate"
        assert_not status["no-auth-server"][:has_credential],
          "Server without OAuth credential should report has_credential: false"
      end
    end
  end

  test "inject_credentials! resolves active credentials and routes them through the runtime writer" do
    credential = mcp_oauth_credentials(:notion)

    mock_session = mock_claude_session([ "notion" ])

    server_config = mock_server_config(
      name: "notion",
      type: "streamable-http",
      url: "https://mcp.notion.com/v1/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "notion" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("notion", {
        type: "streamable-http",
        url: "https://mcp.notion.com/v1/mcp",
        headers: {}
      })
      credential.update_column(:credential_key, expected_key)

      # Capture what the injector hands to the writer instead of touching disk.
      captured = nil
      fake_writer = Object.new
      fake_writer.define_singleton_method(:credential_key_for) { |name, config| McpOauthCredential.compute_credential_key(name, config) }
      fake_writer.define_singleton_method(:write!) do |working_directory:, credentials:, live:|
        captured = credentials
        "/tmp/fake-credentials.json"
      end

      injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
      injector.stubs(:credential_writer).returns(fake_writer)

      result = injector.inject_credentials!

      assert_equal "/tmp/fake-credentials.json", result
      assert_equal 1, captured.size
      resolved = captured.first
      assert_instance_of ResolvedMcpCredential, resolved
      assert_equal "notion", resolved.server_name
      assert_equal credential.access_token, resolved.access_token
      assert_equal expected_key, resolved.credential_key
    end
  end

  test "inject_credentials! returns nil when no active credentials resolve" do
    mock_session = mock_claude_session([ "no-credential-server" ])

    server_config = mock_server_config(
      name: "no-credential-server",
      type: "streamable-http",
      url: "https://no-credential.example.com/mcp"
    )

    ServersConfig.stub(:find, ->(name) { name == "no-credential-server" ? server_config : nil }) do
      injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
      assert_nil injector.inject_credentials!
    end
  end

  # A runtime whose bundle has no mcp_credential_writer_class (Pi keeps MCP OAuth
  # tokens inside the pi-mcp-adapter extension's own state) must DEGRADE, not
  # raise. McpOauthController#reinject_and_resume calls injection and the resume
  # service inside one `rescue`, so a raise here would skip the resume and leave
  # a session parked on an OAuth gate permanently un-resumable.
  #
  # The credential is deliberately one that RESOLVES — its key matches what the
  # server config hashes to. An earlier version of this test left the fixture's
  # own key in place, so nothing ever resolved, `collect_credentials` returned
  # before it needed a runtime key, and the writer was never touched: the test
  # passed against code that raised the moment a Pi session actually had a
  # credential for one of its servers.
  test "inject_credentials! is a no-op for a runtime with no Zimmer-written credential store" do
    credential = mcp_oauth_credentials(:notion)
    credential.update!(expires_at: 1.hour.from_now, credential_key: notion_credential_key)

    mock_session = mock_writerless_session([ "notion" ])

    ServersConfig.stub(:find, ->(name) { name == "notion" ? notion_server_config : nil }) do
      injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)

      assert_nil injector.inject_credentials!
      assert_equal [], injector.clear_runtime_needs_auth_cache([ "notion" ])
    end
  end

  # The exact production failure (GlitchTip issue 87): a Pi session with one
  # OAuth-credentialed MCP server raised `NoMethodError: undefined method
  # 'credential_key_for' for nil` out of AgentSessionJob's spawn gate and died
  # nine seconds in, before producing a line of output.
  #
  # The gate calls #check_credentials_status, not #inject_credentials!, and that
  # path needs the runtime key too — to read back a token the runtime may have
  # rotated. Guarding only the two write paths left this one dereferencing nil.
  test "check_credentials_status does not raise for a runtime with no Zimmer-written credential store" do
    credential = mcp_oauth_credentials(:notion)
    credential.update!(expires_at: 1.hour.from_now, credential_key: notion_credential_key)

    injector = McpOauthCredentialInjector.new(
      mock_writerless_session([ "notion" ]), working_directory: @working_directory
    )

    status = nil
    ServersConfig.stub(:find, ->(name) { name == "notion" ? notion_server_config : nil }) do
      assert_nothing_raised { status = injector.check_credentials_status }
    end

    # Degraded, not skipped: this runtime has no store Zimmer writes, but the
    # gate still has to report what Zimmer knows, or every such session would be
    # blocked on an Authorize button for a credential it already holds.
    assert status.key?("notion"), "the gate must still report on a server the runtime has no store for"
    assert status["notion"][:has_credential]
    assert status["notion"][:credential_valid]
  end

  test "each credential reaches the writer with the token endpoint it was issued by" do
    credential = mcp_oauth_credentials(:notion)
    credential.update!(expires_at: 1.hour.from_now, credential_key: notion_credential_key)
    written = nil
    ClaudeMcpCredentialWriter.any_instance.stubs(:write!).with { |**arguments| written = arguments }

    ServersConfig.stub(:find, ->(name) { name == "notion" ? notion_server_config : nil }) do
      McpOauthCredentialInjector.new(mock_claude_session([ "notion" ]), working_directory: @working_directory).inject_credentials!
    end

    assert_equal credential.token_endpoint, written[:credentials].sole.token_endpoint
    assert_not written[:live]
  end

  # Zimmer is the only party that refreshes a Pi session's credential, so every
  # spawn after the access token expired has to stage a fresh one.
  test "a Pi session whose access token expired is staged a refreshed one, without the refresh token" do
    mcp_oauth_credentials(:notion).update!(
      expires_at: 5.minutes.ago, refresh_token: "zimmer-held-refresh", credential_key: notion_credential_key
    )
    injector = McpOauthCredentialInjector.new(mock_pi_session([ "notion" ]), working_directory: @working_directory)
    response = Net::HTTPOK.new("1.1", "200", "OK")
    response.define_singleton_method(:body) do
      JSON.generate(access_token: "refreshed-access", refresh_token: "rotated-refresh", expires_in: 3600)
    end

    ServersConfig.stub(:find, ->(name) { name == "notion" ? notion_server_config : nil }) do
      sent = stub_token_post(response) { injector.inject_credentials! }
      assert_equal "zimmer-held-refresh", sent[:refresh_token], "Zimmer sends the refresh token itself"
    end

    staged = File.read(Dir.glob(File.join(ENV["MCP_OAUTH_DIR"], "*", "tokens.json")).sole)
    assert_equal "refreshed-access", JSON.parse(staged).dig("tokens", "accessToken")
    assert_not_includes staged, "zimmer-held-refresh"
    assert_not_includes staged, "rotated-refresh"
    assert_equal "rotated-refresh", mcp_oauth_credentials(:notion).reload.refresh_token
  end

  # Neither of the two paths above may raise for ANY registered runtime — the
  # generalization of the bug, so a runtime added later with a nil
  # mcp_credential_writer_class fails here rather than in production.
  RuntimeRegistry.registered_runtimes.each do |runtime|
    test "the MCP OAuth spawn gate and injection survive a #{runtime} session holding a credential" do
      credential = mcp_oauth_credentials(:notion)
      credential.update!(expires_at: 1.hour.from_now, credential_key: notion_credential_key)

      injector = McpOauthCredentialInjector.new(
        mock_session_on([ "notion" ], runtime: runtime), working_directory: @working_directory
      )

      ServersConfig.stub(:find, ->(name) { name == "notion" ? notion_server_config : nil }) do
        assert_nothing_raised do
          injector.check_credentials_status
          injector.inject_credentials!
        end
      end
    end
  end

  test "inject_credentials! clears the runtime needs-auth cache for the injected servers" do
    credential = mcp_oauth_credentials(:notion)

    mock_session = mock_claude_session([ "notion" ])

    server_config = mock_server_config(name: "notion", type: "streamable-http", url: "https://mcp.notion.com/v1/mcp")

    ServersConfig.stub(:find, ->(name) { name == "notion" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("notion", { type: "streamable-http", url: "https://mcp.notion.com/v1/mcp", headers: {} })
      credential.update_column(:credential_key, expected_key)

      cleared = nil
      fake_writer = Object.new
      fake_writer.define_singleton_method(:credential_key_for) { |name, config| McpOauthCredential.compute_credential_key(name, config) }
      fake_writer.define_singleton_method(:write!) { |working_directory:, credentials:, live:| "/tmp/fake-credentials.json" }
      fake_writer.define_singleton_method(:clear_needs_auth_cache) { |names| cleared = names; names }

      injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
      injector.stubs(:credential_writer).returns(fake_writer)

      injector.inject_credentials!

      assert_equal [ "notion" ], cleared, "injecting a token must clear its needs-auth cache entry so the CLI retries"
    end
  end

  test "inject_credentials! is unaffected when clearing the needs-auth cache raises" do
    credential = mcp_oauth_credentials(:notion)

    mock_session = mock_claude_session([ "notion" ])

    server_config = mock_server_config(name: "notion", type: "streamable-http", url: "https://mcp.notion.com/v1/mcp")

    ServersConfig.stub(:find, ->(name) { name == "notion" ? server_config : nil }) do
      expected_key = McpOauthCredential.compute_credential_key("notion", { type: "streamable-http", url: "https://mcp.notion.com/v1/mcp", headers: {} })
      credential.update_column(:credential_key, expected_key)

      fake_writer = Object.new
      fake_writer.define_singleton_method(:credential_key_for) { |name, config| McpOauthCredential.compute_credential_key(name, config) }
      fake_writer.define_singleton_method(:write!) { |working_directory:, credentials:, live:| "/tmp/fake-credentials.json" }
      fake_writer.define_singleton_method(:clear_needs_auth_cache) { |_names| raise "cache boom" }

      injector = McpOauthCredentialInjector.new(mock_session, working_directory: @working_directory)
      injector.stubs(:credential_writer).returns(fake_writer)

      assert_equal "/tmp/fake-credentials.json", injector.inject_credentials!
    end
  end

  # A credential issued to Zimmer's hosted OAuth client identity can be refreshed
  # only with an assertion Zimmer signs, so the runtime gets the access token and
  # never the refresh token. Any other credential is handed over whole.
  test "inject_credentials! withholds the refresh token of a hosted-identity credential from the runtime" do
    credential = mcp_oauth_credentials(:notion)
    written = nil
    fake_writer = Object.new
    fake_writer.define_singleton_method(:credential_key_for) { |name, config| McpOauthCredential.compute_credential_key(name, config) }
    fake_writer.define_singleton_method(:write!) { |working_directory:, credentials:, live:| written = credentials; "/tmp/fake-credentials.json" }
    fake_writer.define_singleton_method(:clear_needs_auth_cache) { |names| names }

    with_oauth_client_identity do
      ServersConfig.stub(:find, ->(name) { name == "notion" ? notion_server_config : nil }) do
        credential.update!(credential_key: notion_credential_key, expires_at: 1.hour.from_now, refresh_token: "rt",
          client_id: OauthClientIdentity.client_id)
        injector = McpOauthCredentialInjector.new(mock_claude_session([ "notion" ]), working_directory: @working_directory)
        injector.stubs(:credential_writer).returns(fake_writer)
        injector.inject_credentials!
        assert_nil written.first.refresh_token
        assert_equal credential.access_token, written.first.access_token

        credential.update!(client_id: "agent-orchestrator-test")
        injector.inject_credentials!
        assert_equal "rt", written.first.refresh_token
      end
    end
  end

  # --- .oauth_capable_server? -------------------------------------------------
  #
  # The single source of truth for "can this server actually be authorized via OAuth?",
  # shared by the pre-spawn gate and AgentSessionJob's post-spawn failure classifier.
  # These assert against the REAL catalog so the predicate stays honest about the
  # servers actually registered in mcp.json.

  test "oauth_capable_server? is true for a remote server with no static credential header" do
    # notion/figma are hosted OAuth servers: remote, no headers in the catalog.
    assert McpOauthCredentialInjector.oauth_capable_server?("notion")
    assert McpOauthCredentialInjector.oauth_capable_server?("figma")
  end

  test "oauth_capable_server? is false for a server authenticated by a static credential header" do
    # Zimmer's own `zimmer*` entries authenticate with `X-API-Key: ${ZIMMER_PROD_API_KEY}`.
    # That header IS the credential — there is no OAuth flow to run, so a 401 from these
    # servers must never be routed to the OAuth banner.
    refute McpOauthCredentialInjector.oauth_capable_server?("zimmer")
    refute McpOauthCredentialInjector.oauth_capable_server?("zimmer-sessions")
    refute McpOauthCredentialInjector.oauth_capable_server?("zimmer-self-session")
  end

  test "oauth_capable_server? is false for a stdio server" do
    # stdio servers are local processes authenticated via env vars — no OAuth flow exists.
    refute McpOauthCredentialInjector.oauth_capable_server?("playwright-custom")
    refute McpOauthCredentialInjector.oauth_capable_server?("linear")
  end

  test "oauth_capable_server? is false for a server missing from the catalog" do
    # Without a catalog entry there is no server_url, so an OAuth banner would render a
    # dead "Authorize" button that can never resolve.
    refute McpOauthCredentialInjector.oauth_capable_server?("does-not-exist-in-catalog")
  end

  test "static_credential_header? ignores blank and non-credential headers" do
    assert McpOauthCredentialInjector.static_credential_header?(headers: { "Authorization" => "Bearer x" })
    assert McpOauthCredentialInjector.static_credential_header?(headers: { "X-API-Key" => "abc" })
    # HTTP header names are case-insensitive (RFC 7230)
    assert McpOauthCredentialInjector.static_credential_header?(headers: { "authorization" => "Bearer x" })
    assert McpOauthCredentialInjector.static_credential_header?(headers: { "x-api-key" => "abc" })

    refute McpOauthCredentialInjector.static_credential_header?(headers: { "Authorization" => "  " })
    refute McpOauthCredentialInjector.static_credential_header?(headers: { "X-Trace-Id" => "abc" })
    refute McpOauthCredentialInjector.static_credential_header?(headers: {})
    refute McpOauthCredentialInjector.static_credential_header?(headers: nil)
  end

  # Vendors spell their API-key header however they like, and the spelling has no
  # bearing on whether an OAuth flow exists. Recognising only `X-API-Key` sent
  # every other vendor's key header down the OAuth path, where the answer is an
  # Authorize button no consent screen can satisfy.
  test "static_credential_header? recognises a vendor-spelled API-key header" do
    assert McpOauthCredentialInjector.static_credential_header?(
      headers: { "X-Goog-Api-Key" => "${GOOGLE_MAPS_API_KEY}" }
    ), "Google's key header is a credential just as much as X-API-Key is"

    assert McpOauthCredentialInjector.static_credential_header?(headers: { "apikey" => "abc" })
    assert McpOauthCredentialInjector.static_credential_header?(headers: { "X-Figma-Token" => "abc" })
    assert McpOauthCredentialInjector.static_credential_header?(headers: { "PRIVATE-TOKEN" => "abc" })
    assert McpOauthCredentialInjector.static_credential_header?(headers: { "X-Auth-Email" => "a@b.c" })
    assert McpOauthCredentialInjector.static_credential_header?(headers: { "X-Client-Secret" => "abc" })
  end

  # The rule has to stay narrow in the other direction. Reading a non-credential
  # header as static auth hides the Authorize button on a server that genuinely
  # needs one — the worse of the two failures, because there is then no way to
  # authorize it at all.
  test "static_credential_header? does not read routine headers as credentials" do
    refute McpOauthCredentialInjector.static_credential_header?(headers: { "Idempotency-Key" => "abc" })
    refute McpOauthCredentialInjector.static_credential_header?(headers: { "Content-Type" => "application/json" })
    refute McpOauthCredentialInjector.static_credential_header?(headers: { "User-Agent" => "zimmer" })
    refute McpOauthCredentialInjector.static_credential_header?(headers: { "X-Author" => "zimmer" })
    refute McpOauthCredentialInjector.static_credential_header?(headers: { "Accept" => "text/event-stream" })
  end

  # GitHub issue #222: retiring a revoked credential has to leave the runtime
  # stores with nothing for McpOauthRuntimeReconciler to adopt back into the DB.
  #
  # This asserts the part that is easy to get silently wrong: each runtime's entry
  # must be looked up under the key THAT runtime's writer computes. Codex hashes
  # its key with a literal type "http" and empty headers, so it differs from
  # Claude's (and from McpOauthCredential.compute_credential_key) by construction —
  # a shared key would leave the Codex copy behind and every test would still pass.
  test "delete_runtime_credentials removes the entry from every runtime's store, under that runtime's own key" do
    server_config = { type: "sse", url: "https://mcp.notion.com/sse", headers: { "X-Trace" => "1" } }
    ServersConfig.stubs(:credential_config).with("notion").returns(server_config)

    claude_writer = ClaudeMcpCredentialWriter.for_session(@session)
    claude_key = claude_writer.credential_key_for("notion", server_config)
    codex_key = CodexMcpCredentialWriter.new.credential_key_for("notion", server_config)
    assert_not_equal claude_key, codex_key, "the two runtimes must key this config differently for the test to bite"

    with_claude_runtime_store(claude_key => { "accessToken" => "a", "refreshToken" => "r", "expiresAt" => 1 }) do
      with_codex_runtime_store(codex_key => { "access_token" => "a", "refresh_token" => "r", "expires_at" => 1 }) do
        injector = McpOauthCredentialInjector.new(@session, working_directory: @working_directory)

        removed = injector.delete_runtime_credentials([ "notion" ])

        assert_includes removed, claude_key
        assert_includes removed, codex_key
        assert_empty claude_writer.read_runtime_credentials
        assert_empty CodexMcpCredentialWriter.new.read_runtime_credentials
      end
    end
  end

  test "delete_runtime_credentials is a no-op for blank names and off-catalog servers" do
    ServersConfig.stubs(:credential_config).with("off-catalog").returns(nil)
    injector = McpOauthCredentialInjector.new(@session, working_directory: @working_directory)

    assert_equal [], injector.delete_runtime_credentials([])
    assert_equal [], injector.delete_runtime_credentials([ "off-catalog" ])
  end

  # --- the OAuth-required determination ---------------------------------------
  #
  # Whether a remote server needs OAuth used to be a guess: no static credential
  # header and no stored token meant "it might", every time. These three tests
  # pin the three branches that replaced it — the server said yes, the server
  # said no, and nobody could tell — with the third one being the regression
  # guard: undetermined has to keep meaning "assume it might be".

  test "check_credentials_status reports an advertised OAuth requirement as a fact" do
    key = with_remote_server("determined-yes")
    McpServerOauthRequirement.record!(
      server_name: "determined-yes", credential_key: key,
      determination: McpServerOauthRequirement::ADVERTISED_REQUIRED
    )

    status = injector_for("determined-yes").check_credentials_status

    assert_equal true, status["determined-yes"][:oauth_required]
    assert_equal McpServerOauthRequirement::ADVERTISED_REQUIRED,
      status["determined-yes"][:oauth_determination]
  end

  test "check_credentials_status reports an advertised absence of an OAuth requirement" do
    key = with_remote_server("determined-no")
    McpServerOauthRequirement.record!(
      server_name: "determined-no", credential_key: key,
      determination: McpServerOauthRequirement::ADVERTISED_NOT_REQUIRED
    )

    status = injector_for("determined-no").check_credentials_status

    assert_equal false, status["determined-no"][:oauth_required]
    assert_equal McpServerOauthRequirement::ADVERTISED_NOT_REQUIRED,
      status["determined-no"][:oauth_determination]
  end

  test "check_credentials_status leaves an unprobed server undetermined rather than deciding" do
    with_remote_server("never-probed")

    status = injector_for("never-probed").check_credentials_status

    assert_nil status["never-probed"][:oauth_required],
      "nil is what preserves 'we could not tell'; false would silently deny credentials"
    assert_equal McpServerOauthRequirement::UNDETERMINED,
      status["never-probed"][:oauth_determination]
  end

  test "missing_credentials asks for authorization when the server advertised it" do
    key = with_remote_server("determined-yes")
    McpServerOauthRequirement.record!(
      server_name: "determined-yes", credential_key: key,
      determination: McpServerOauthRequirement::ADVERTISED_REQUIRED
    )

    missing = injector_for("determined-yes").missing_credentials

    assert_equal [ "determined-yes" ], missing.map { |entry| entry[:server_name] }
    assert_equal McpServerOauthRequirement::ADVERTISED_REQUIRED, missing.first[:oauth_determination]
  end

  test "missing_credentials does not ask for authorization the server said it does not need" do
    key = with_remote_server("determined-no")
    McpServerOauthRequirement.record!(
      server_name: "determined-no", credential_key: key,
      determination: McpServerOauthRequirement::ADVERTISED_NOT_REQUIRED
    )

    assert_empty injector_for("determined-no").missing_credentials
  end

  # The regression guard for the constraint that matters: erring strict is the
  # dangerous direction. With nothing recorded — no probe has ever run, or the
  # one that ran could not reach the server — the old assumption still applies.
  test "missing_credentials still assumes OAuth might be required when nothing is known" do
    with_remote_server("never-probed")

    missing = injector_for("never-probed").missing_credentials

    assert_equal [ "never-probed" ], missing.map { |entry| entry[:server_name] }
    assert_equal McpServerOauthRequirement::UNDETERMINED, missing.first[:oauth_determination]
  end

  test "missing_credentials still assumes OAuth might be required when an advertised no has gone stale" do
    key = with_remote_server("stale-no")
    record = McpServerOauthRequirement.record!(
      server_name: "stale-no", credential_key: key,
      determination: McpServerOauthRequirement::ADVERTISED_NOT_REQUIRED
    )
    record.update_column(:determined_at, (McpServerOauthRequirement::NOT_REQUIRED_TTL + 1.day).ago)

    missing = injector_for("stale-no").missing_credentials

    assert_equal [ "stale-no" ], missing.map { |entry| entry[:server_name] }
  end

  # An explicit requirement from the caller still wins: it was established for
  # this call, and the recorded determination is only what the server last said.
  test "missing_credentials prefers a requirement the caller established itself" do
    key = with_remote_server("determined-no")
    McpServerOauthRequirement.record!(
      server_name: "determined-no", credential_key: key,
      determination: McpServerOauthRequirement::ADVERTISED_NOT_REQUIRED
    )

    missing = injector_for("determined-no").missing_credentials("determined-no" => true)

    assert_equal [ "determined-no" ], missing.map { |entry| entry[:server_name] }
  end

  private

  # Points CodexMcpCredentialWriter's credential-store constant at a temp file
  # holding the given flat-map entries for the duration of the block.
  def with_codex_runtime_store(entries)
    CodexMcpCredentialWriter.any_instance.stubs(:macos?).returns(false)
    dir = Dir.mktmpdir("codex-runtime-store")
    path = File.join(dir, ".credentials.json")
    File.write(path, JSON.generate(entries))

    klass = CodexMcpCredentialWriter
    original = klass::CODEX_CREDENTIALS_PATH
    klass.send(:remove_const, :CODEX_CREDENTIALS_PATH)
    klass.const_set(:CODEX_CREDENTIALS_PATH, path)
    yield
  ensure
    klass.send(:remove_const, :CODEX_CREDENTIALS_PATH)
    klass.const_set(:CODEX_CREDENTIALS_PATH, original)
    FileUtils.rm_rf(dir) if dir
  end

  test "check_credentials_status captures a runtime-rotated refresh token back into the DB" do
    credential = mcp_oauth_credentials(:notion)
    server_config = mock_server_config(name: "notion", type: "streamable-http", url: "https://mcp.notion.com/mcp")

    ServersConfig.stub(:find, ->(name) { name == "notion" ? server_config : nil }) do
      key = McpOauthCredential.compute_credential_key(
        "notion", { type: "streamable-http", url: "https://mcp.notion.com/mcp", headers: {} }
      )
      # The DB holds a stale, already-rotated-away pair whose access token has lapsed.
      credential.update!(
        credential_key: key,
        access_token: "stale-access",
        refresh_token: "rotated-away-refresh",
        expires_at: 2.hours.ago
      )

      # A prior Claude Code session refreshed + rotated the token and left a newer
      # pair on disk (fresh access token valid for 30 more minutes).
      rotated_expiry_ms = ((Time.current + 30.minutes).to_f * 1000).to_i
      entries = {
        key => {
          "serverName" => "notion",
          "accessToken" => "runtime-fresh-access",
          "refreshToken" => "runtime-rotated-refresh",
          "expiresAt" => rotated_expiry_ms
        }
      }

      session = mock_claude_session([ "notion" ])
      injector = McpOauthCredentialInjector.new(session, working_directory: @working_directory)

      status = with_claude_runtime_store(entries, session) { injector.check_credentials_status }

      credential.reload
      assert_equal "runtime-rotated-refresh", credential.refresh_token,
        "the rotated refresh token from disk must be persisted back to the DB"
      assert_equal "runtime-fresh-access", credential.access_token
      assert credential.active?, "adopting the fresher pair makes the credential active again"
      assert status["notion"][:credential_valid], "status must reflect the recovered credential as valid"
      assert_not status["notion"][:requires_reauth]
    end
  end

  # A remote catalog server, and the credential key its config hashes to. Pairing
  # them is what makes a fixture credential actually resolve for that server —
  # without it the injector short-circuits long before it needs a runtime key.
  def notion_server_config
    mock_server_config(name: "notion", type: "streamable-http", url: "https://mcp.notion.com/mcp")
  end

  def notion_credential_key
    McpOauthCredential.compute_credential_key(
      "notion", { type: "streamable-http", url: "https://mcp.notion.com/mcp", headers: {} }
    )
  end

  # A session stub that resolves to the Claude runtime credential writer, so the
  # injector's reconciler reads Claude Code's on-disk store.
  def mock_claude_session(servers)
    mock_session_on(servers, runtime: "claude_code")
  end

  # A session stub on Pi, which is handed an access token and no refresh token.
  def mock_pi_session(servers)
    mock_session_on(servers, runtime: "pi")
  end

  # A session on a runtime whose bundle has NO credential writer.
  #
  # No registered runtime is in that state any more — Pi was, and
  # PiMcpCredentialWriter ended it — but the nil case is still part of the
  # RuntimeMcpCredentialWriter seam, and the guards that survive it are the ones
  # whose absence killed every Pi session with an OAuth-credentialed server
  # (GlitchTip issue 87). So the coverage moves onto a synthetic bundle rather
  # than being deleted with the runtime that used to supply it.
  def mock_writerless_session(servers)
    session = mock_session_on(servers, runtime: "pi")
    bundle = RuntimeRegistry::Bundle.new(
      **RuntimeRegistry.for("pi").to_h.merge(mcp_credential_writer_class: nil)
    )
    session.define_singleton_method(:runtime) { bundle }
    session
  end

  # The injector asks a session for three things: its MCP servers, its id, and
  # its runtime — which is how it resolves the credential writer, on every path
  # that needs a runtime credential key. A double that omits the runtime is not
  # Session-shaped, and a test built on one cannot see a writer bug at all.
  def mock_session_on(servers, runtime:)
    bundle = RuntimeRegistry.for(runtime)

    session = Object.new
    session.define_singleton_method(:id) { 4_242 }
    session.define_singleton_method(:mcp_servers) { servers }
    session.define_singleton_method(:agent_runtime) { runtime }
    session.define_singleton_method(:runtime) { bundle }
    session
  end

  # Seeds the session's own CLAUDE_CONFIG_DIR store with the given mcpOAuth
  # entries — the file the CLI reads and writes back to, and the only Claude
  # credential store there is (issue #618). The base redirect is already in
  # place, so this writes into the temp tree rather than the real ~/.claude.
  # `session` is POSITIONAL, not a keyword: every caller passes `entries` as a
  # bare hash literal, and a method with any keyword parameter would swallow that
  # literal into kwargs and leave `entries` empty.
  def with_claude_runtime_store(entries, session = @session)
    ClaudeMcpCredentialWriter.any_instance.stubs(:macos?).returns(false)
    path = ClaudeSessionConfigDirectory.credentials_path_for(session.id)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate("mcpOAuth" => entries))
    yield
  ensure
    FileUtils.rm_f(path) if path
  end

  # Helper to create a mock server config object
  # A remote catalog server with no static credential header and no stored
  # credential — the shape whose OAuth requirement used to be pure guesswork.
  # Returns the credential key its determination is filed under.
  def with_remote_server(name, url: "https://#{name}.example.com/mcp")
    ServersConfig.stubs(:find).returns(nil)
    ServersConfig.stubs(:find).with(name).returns(
      mock_server_config(name: name, type: "streamable-http", url: url)
    )
    McpOauthCredential.compute_credential_key(name, { type: "streamable-http", url: url, headers: {} })
  end

  def injector_for(*server_names)
    McpOauthCredentialInjector.new(mock_claude_session(server_names), working_directory: @working_directory)
  end

  def mock_server_config(name:, type:, url:, headers: {})
    config = Object.new
    config.define_singleton_method(:name) { name }
    config.define_singleton_method(:type) { type }
    config.define_singleton_method(:url) { url }
    config.define_singleton_method(:headers) { headers }
    config
  end
end
