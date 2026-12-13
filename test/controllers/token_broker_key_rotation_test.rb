# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The token broker after the Active Record encryption key changed under its rows (a
# rotated SECRET_KEY_BASE, or a database restored into a deployment with another).
# Its grants and tokens have no plaintext copy, so they cannot be read. Nothing may
# raise because of that: sessions fail closed and say why, every page renders, and a
# human can replace the grant with Disconnect and Connect.
class TokenBrokerKeyRotationTest < ActionDispatch::IntegrationTest
  include TokenBrokerTestHelpers
  include ActiveJob::TestHelper

  setup do
    turn_token_broker_on
    @strad = FakeStrad.new
    client = @strad.client
    TokenBroker::Client.stubs(:new).returns(client)
    stub_mcp_catalog("image-diff" => brokered_strad_entry("image-diff"))
    @session = sessions(:active_session)
    @saved_app_host = ENV["APP_HOST"]
    ENV["APP_HOST"] = "zimmer.example.com"
  end

  teardown do
    @saved_app_host.nil? ? ENV.delete("APP_HOST") : ENV["APP_HOST"] = @saved_app_host
  end

  # Genuine ciphertext of another key, written with raw SQL: what a key change leaves.
  def change_the_key_under_the_broker
    provider = ActiveRecord::Encryption::DerivedSecretKeyProvider.new("the key this deployment had before")
    other = ->(value) { ActiveRecord::Encryption::Encryptor.new.encrypt(value, key_provider: provider) }
    connection = McpBrokerGrant.connection
    McpBrokerGrant.find_each do |grant|
      connection.execute(McpBrokerGrant.sanitize_sql([ "UPDATE mcp_broker_grants SET access_token = ?, refresh_token = ? WHERE id = ?",
        other.call("strad_oat_old"), other.call("strad_ort_old"), grant.id ]))
    end
    McpBrokeredToken.find_each do |row|
      connection.execute(McpBrokeredToken.sanitize_sql([ "UPDATE mcp_brokered_tokens SET token = ? WHERE id = ?", other.call("strad_oat_child"), row.id ]))
    end
  end

  def with_a_grant_and_a_child
    with_oauth_client_identity do
      @grant = @strad.create_grant!
      TokenBroker.mint_for_session(@session, %w[image-diff])
      assert_equal 1, McpBrokeredToken.count
      change_the_key_under_the_broker
      @strad.requests.clear
      yield
    end
  end

  test "an unreadable grant and token say so, and a readable one is readable" do
    with_oauth_client_identity do
      grant = @strad.create_grant!
      assert grant.readable?
      change_the_key_under_the_broker
      refute McpBrokerGrant.find(grant.id).readable?
    end
  end

  test "a missing encryption key is a configuration fault, not an unreadable grant" do
    with_oauth_client_identity do
      grant = @strad.create_grant!
      ActiveRecord::Encryption::Cipher.any_instance.stubs(:decrypt).raises(ActiveRecord::Encryption::Errors::Configuration, "no key")
      assert_raises(ActiveRecord::Encryption::Errors::Configuration) { McpBrokerGrant.find(grant.id).readable? }
    end
  end

  test "a missing encryption key is a configuration fault for a token too" do
    with_a_grant_and_a_child do
      ActiveRecord::Encryption::Cipher.any_instance.stubs(:decrypt).raises(ActiveRecord::Encryption::Errors::Configuration, "no key")
      assert_raises(ActiveRecord::Encryption::Errors::Configuration) { McpBrokeredToken.sole.readable? }
    end
  end

  test "the grant itself refuses to hand out an access token it cannot decrypt, whoever asks" do
    with_a_grant_and_a_child do
      error = assert_raises(McpBrokerGrant::Unusable) { McpBrokerGrant.sole.access_token! }
      assert_match(/cannot be decrypted/, error.message)
      assert_empty @strad.requests
    end
  end

  # A readable grant with an unreadable cached child: a database restored from a
  # backup taken under the old key, then re-consented from a dump of the grant.
  test "Zimmer's own calls skip a cached token they cannot decrypt and mint a fresh one" do
    with_oauth_client_identity do
      @strad.create_grant!
      server = ServersConfig.find("image-diff")
      first = TokenBroker.backend_token(server)
      provider = ActiveRecord::Encryption::DerivedSecretKeyProvider.new("the key this deployment had before")
      other = ActiveRecord::Encryption::Encryptor.new.encrypt(first, key_provider: provider)
      McpBrokeredToken.connection.execute(McpBrokeredToken.sanitize_sql([ "UPDATE mcp_brokered_tokens SET token = ?", other ]))

      second = TokenBroker.backend_token(server)

      assert_not_equal first, second
      assert_equal 2, @strad.exchanges.size
      assert_equal "unreadable", McpBrokeredToken.order(:id).first.state, "the unreadable one is closed, not left live"
    end
  end

  test "a session fails closed and names the cause, without calling strad" do
    with_a_grant_and_a_child do
      result = TokenBroker.mint_for_session(@session, %w[image-diff])

      assert_empty result.tokens
      assert_match(/cannot be decrypted.*SECRET_KEY_BASE.*Disconnect it and connect it again/, result.failures["image-diff"])
      assert_empty @strad.exchanges
      assert_match(/cannot be decrypted/, TokenBroker.readiness_problem(ServersConfig.find("image-diff")))
    end
  end

  test "Zimmer's own calls fail closed and name the cause" do
    with_a_grant_and_a_child do
      error = assert_raises(TokenBroker::MintError) { TokenBroker.backend_token(ServersConfig.find("image-diff")) }
      assert_match(/cannot be decrypted/, error.message)
    end
  end

  test "a session coming to rest closes its unreadable child instead of raising" do
    with_a_grant_and_a_child do
      assert_equal 0, TokenBroker.revoke_session_tokens(@session.id)

      row = McpBrokeredToken.sole
      assert_equal "unreadable", row.state
      assert_match(/cannot be decrypted.*expires on its own/, row.last_revoke_error)
      assert_empty @strad.revocations

      # Still valid upstream, so the page says so, even over a readable grant.
      readable = @strad.create_grant!(authorization_server: "https://other.example.com")
      McpBrokeredToken.update_all(mcp_broker_grant_id: readable.id)
      McpBrokerGrant.where(id: @grant.id).delete_all
      get token_broker_path
      assert_includes response.body, "1 token could not be decrypted"
      assert_includes response.body, row.expires_at.utc.strftime("%Y-%m-%d %H:%M UTC")
    end
  end

  test "a child already queued for revocation is closed too" do
    with_a_grant_and_a_child do
      McpBrokeredToken.update_all(state: "revoke_pending", next_revoke_attempt_at: Time.current)
      refute TokenBroker.revoke!(McpBrokeredToken.sole)
      assert_equal "unreadable", McpBrokeredToken.sole.state
    end
  end

  test "the sweep runs, closes unreadable children, and drops them only after they expired" do
    with_a_grant_and_a_child do
      McpBrokeredToken.update_all(created_at: 1.hour.ago)
      @session.update_columns(status: "archived")
      assert_nothing_raised { TokenBrokerSweepJob.perform_now }
      assert_equal "unreadable", McpBrokeredToken.sole.state

      McpBrokeredToken.update_all(expires_at: 1.day.ago)
      TokenBrokerSweepJob.perform_now
      assert_equal 1, McpBrokeredToken.count, "kept for the retention period after it expired"

      McpBrokeredToken.update_all(expires_at: McpBrokeredToken::RETENTION.ago - 1.hour)
      TokenBrokerSweepJob.perform_now
      assert_equal 0, McpBrokeredToken.count
    end
  end

  test "the page renders and says the grant is unreadable" do
    with_a_grant_and_a_child do
      get token_broker_path

      assert_response :success
      assert_includes response.body, "Unreadable"
      assert_includes response.body, "cannot decrypt this grant"
      refute_includes response.body, "Connected"
      refute_includes response.body, "Reconnect", "Disconnect first, so the old grant's fate is said out loud"
    end
  end

  test "/supervisor renders an unreadable grant and token" do
    with_a_grant_and_a_child do
      [ supervisor_mcp_broker_grant_path(@grant), supervisor_mcp_broker_grants_path,
        supervisor_mcp_brokered_token_path(McpBrokeredToken.sole), supervisor_mcp_brokered_tokens_path ].each do |path|
        get path
        assert_response :success, path
      end
      get supervisor_mcp_broker_grant_path(@grant)
      assert_includes response.body, "cannot be decrypted"
    end
  end

  test "Disconnect forgets an unreadable grant and its tokens, and says what is left to do" do
    with_a_grant_and_a_child do
      delete disconnect_token_broker_path, params: { authorization_server: FakeStrad::ORIGIN }

      assert_redirected_to token_broker_path
      assert_equal [ 0, 0 ], [ McpBrokerGrant.count, McpBrokeredToken.count ]
      assert_empty @strad.revocations, "nothing readable to revoke"
      assert_match(/could not be decrypted.*1 token\(s\).*expire on their own within 6 hours.*Revoke the grant/, flash[:notice])
    end
  end

  test "Connect replaces an unreadable grant with the new consent" do
    with_a_grant_and_a_child do
      post connect_token_broker_path, params: { authorization_server: FakeStrad::ORIGIN }
      flow = McpOauthPendingFlow.where.not(broker_authorization_server: nil).sole
      McpOauthService.any_instance.stubs(:exchange_code_for_tokens)
        .returns("access_token" => "strad_oat_parentnew", "refresh_token" => "strad_ort_parentnew", "expires_in" => 3600, "scope" => "mcp")

      get mcp_oauth_callback_path, params: { state: flow.state, code: "the-code" }

      assert_redirected_to token_broker_path
      assert_match(/replaced a grant Zimmer could no longer decrypt.*revoke it on #{Regexp.escape(FakeStrad::ORIGIN)}'s own grants page/, flash[:notice])
      grant = McpBrokerGrant.sole
      assert grant.readable?
      assert_equal [ "strad_oat_parentnew", "strad_ort_parentnew", "active" ], [ grant.access_token, grant.refresh_token, grant.status ]
      assert_equal 0, McpBrokeredToken.count
      assert_equal "strad_oat_parentnew", TokenBroker.mint_for_session(@session, %w[image-diff]).then { @strad.exchanges.last.params["subject_token"] }
    end
  end

  test "a readable grant is untouched by all of this" do
    with_oauth_client_identity do
      grant = @strad.create_grant!
      assert_equal grant.access_token, McpBrokerGrant.find(grant.id).access_token!
      TokenBroker.mint_for_session(@session, %w[image-diff])
      TokenBroker.revoke_session_tokens(@session.id)
      assert_equal "revoked", McpBrokeredToken.sole.state
      assert_equal 1, @strad.revocations.size
    end
  end
end
