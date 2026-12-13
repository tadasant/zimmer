# frozen_string_literal: true

require "test_helper"

# SECRET_KEY_BASE changes under existing encrypted twins: the twins stop
# decrypting, RepairEncryptedTwinsAfterKeyChange re-encrypts them from the
# plaintext, and the contract guard refuses until it has.
class EncryptedTwinsTest < ActiveSupport::TestCase
  TASK = "RepairEncryptedTwinsAfterKeyChange"

  setup do
    @context = ActiveRecord::Encryption.default_context
    @original_provider = @context.key_provider
  end

  teardown { @context.key_provider = @original_provider }

  # Swap the keys the way a new SECRET_KEY_BASE does: the initializer derives the
  # primary key from it, so the running process gets a different key provider.
  def rotate_secret_key_base!
    generator = ActiveSupport::KeyGenerator.new(
      "a new secret_key_base #{SecureRandom.hex(16)}", iterations: 1000, hash_digest_class: OpenSSL::Digest::SHA256
    )
    primary = generator.generate_key("zimmer/active_record_encryption/primary_key", 32).unpack1("H*")
    @context.key_provider = ActiveRecord::Encryption::DerivedSecretKeyProvider.new(primary)
  end

  # The stored bytes. `pick` would decrypt an encrypted column.
  def raw(credential, column) = raw_column(McpOauthCredential, credential.id, column)

  def raw_column(model, id, column)
    model.connection.select_value(model.sanitize_sql([ "SELECT #{column} FROM #{model.table_name} WHERE id = ?", id ]))
  end

  def twins_written_under_the_old_key
    McpOauthCredential.find_each(&:mirror_plaintext_secrets!)
    credential = mcp_oauth_credentials(:notion)
    credential.update!(refresh_token: "rt-before", client_secret: "cs-before")
    assert_equal "test-access-token-12345", McpOauthCredential.find(credential.id).access_token_ciphertext
    credential
  end

  def run_task
    entry = PostDeployTask::Registry.all.find { |e| e.task_name == TASK }
    assert entry, "the task file must ship in db/post_deploy"
    run = PostDeployTaskRun.create!(version: "#{entry.version}-#{SecureRandom.hex(4)}", name: entry.task_name, status: "pending")
    assert run.claim!(owner: "test")
    log = StringIO.new
    outcome = entry.task_class.new(run: run, logger: ActiveSupport::Logger.new(log)).up
    assert_nil outcome
    [ run.reload.stats, log.string ]
  end

  test "after a key change the twin is unreadable, the repair re-encrypts it from the plaintext, and a second run is a no-op" do
    credential = twins_written_under_the_old_key
    rows = McpOauthCredential.count
    rotate_secret_key_base!

    fresh = McpOauthCredential.find(credential.id)
    assert raw(credential, "access_token_ciphertext").present?, "the ciphertext is still there"
    assert_nil fresh.access_token_ciphertext, "and no longer decrypts"
    assert_equal "test-access-token-12345", fresh.access_token, "reads still take the plaintext"
    assert_equal "unreadable", EncryptedTwins.state(fresh, "access_token")

    stats, log = run_task

    repaired = McpOauthCredential.find(credential.id)
    assert_equal "test-access-token-12345", repaired.access_token_ciphertext
    assert_equal "rt-before", repaired.refresh_token_ciphertext
    assert_equal "cs-before", repaired.client_secret_ciphertext
    assert_equal "test-access-token-12345", raw(credential, "access_token"), "the plaintext is untouched"
    McpOauthCredential.find_each do |c|
      McpOauthCredential::SECRET_COLUMNS.each { |column| assert_equal "ok", EncryptedTwins.state(c, column) }
    end

    assert_equal rows, stats["mcp_oauth_credentials.access_token_ciphertext checked"]
    assert_equal rows, stats["mcp_oauth_credentials.access_token_ciphertext unreadable"]
    assert_equal rows, stats["mcp_oauth_credentials.access_token_ciphertext repaired"]
    assert_equal 0, stats["mcp_oauth_credentials.access_token_ciphertext unrepairable"]
    assert_match(/\[#{TASK}\] mcp_oauth_credentials\.access_token_ciphertext checked=#{rows} unreadable=#{rows} missing=0 stale=0 repaired=#{rows} unrepairable=0/, log)
    assert_no_match(/test-access-token-12345|rt-before|cs-before/, log, "counts only, never a value")
    assert_not stats.to_json.include?("rt-before")

    again, = run_task
    assert_equal rows, again["mcp_oauth_credentials.access_token_ciphertext checked"]
    assert_equal 0, again["mcp_oauth_credentials.access_token_ciphertext unreadable"]
    assert_equal 0, again["mcp_oauth_credentials.access_token_ciphertext repaired"]
  end

  test "the contract guard trips with a count while a twin is unreadable, and passes after the repair" do
    twins_written_under_the_old_key
    rows = McpOauthCredential.count
    rotate_secret_key_base!

    error = assert_raises(EncryptedTwins::NotReadyForContract) { EncryptedTwins.assert_ready_for_contract! }
    assert_equal rows, error.counts["access_token_ciphertext"]["unreadable"]
    assert_includes error.message, "access_token_ciphertext: unreadable=#{rows}"
    assert_no_match(/test-access-token-12345/, error.message)

    run_task

    counts = EncryptedTwins.assert_ready_for_contract!
    assert_equal rows, counts["access_token_ciphertext"]["checked"]
  end

  test "the guard also refuses a missing or a stale twin" do
    assert_raises(EncryptedTwins::NotReadyForContract) { EncryptedTwins.assert_ready_for_contract! } # fixtures: plaintext only

    McpOauthCredential.find_each(&:mirror_plaintext_secrets!)
    assert EncryptedTwins.assert_ready_for_contract!

    credential = mcp_oauth_credentials(:notion)
    credential.update_column(:access_token, "written by an old container") # plaintext only
    error = assert_raises(EncryptedTwins::NotReadyForContract) { EncryptedTwins.assert_ready_for_contract! }
    assert_equal 1, error.counts["access_token_ciphertext"]["stale"]
  end

  test "a save that writes no secret does not re-encrypt an unreadable twin; writing the token does" do
    credential = twins_written_under_the_old_key
    rotate_secret_key_base!

    McpOauthCredential.find(credential.id).update!(scopes: "read write")
    assert_equal "unreadable", EncryptedTwins.state(McpOauthCredential.find(credential.id), "refresh_token")

    fresh = McpOauthCredential.find(credential.id)
    fresh.update!(refresh_token: fresh.refresh_token)
    assert_equal "ok", EncryptedTwins.state(McpOauthCredential.find(credential.id), "refresh_token")
  end

  test "an unreadable twin whose plaintext was cleared is cleared, and nothing is invented" do
    credential = twins_written_under_the_old_key
    rotate_secret_key_base!
    credential.update_column(:refresh_token, nil)

    stats, = run_task

    assert_nil raw(credential, "refresh_token_ciphertext")
    assert_nil McpOauthCredential.find(credential.id).refresh_token
    assert_equal 0, stats["mcp_oauth_credentials.refresh_token_ciphertext unrepairable"]
  end

  test "a run resumed after its slice ran out of time counts every row once" do
    twins_written_under_the_old_key
    rows = McpOauthCredential.count
    rotate_secret_key_base!
    entry = PostDeployTask::Registry.all.find { |e| e.task_name == TASK }
    run = PostDeployTaskRun.create!(version: "#{entry.version}-#{SecureRandom.hex(4)}", name: entry.task_name, status: "pending")
    assert run.claim!(owner: "test")

    assert_equal PostDeployTask::CONTINUE, entry.task_class.new(run: run, deadline: 1.minute.ago).up
    assert_nil entry.task_class.new(run: run.reload).up

    assert_equal rows, run.reload.stats["mcp_oauth_credentials.access_token_ciphertext checked"]
    assert_equal rows, run.stats["mcp_oauth_credentials.access_token_ciphertext repaired"]
  end

  test "zero rows: the task succeeds and reports zeros" do
    McpBrokeredToken.delete_all
    McpBrokerGrant.delete_all
    McpOauthCredential.delete_all

    stats, log = run_task

    assert_equal 0, stats.fetch("mcp_oauth_credentials.access_token_ciphertext checked", 0)
    assert_equal 0, stats["mcp_broker_grants.access_token checked"]
    assert_match(/\[#{TASK}\] mcp_oauth_credentials\.access_token_ciphertext checked=0 unreadable=0 missing=0 stale=0 repaired=0 unrepairable=0/, log)
    assert_match(/\[#{TASK}\] mcp_broker_grants\.refresh_token checked=0 unreadable=0 repaired=0 unrepairable=0/, log)
    assert EncryptedTwins.assert_ready_for_contract!
  end

  test "broker rows have no source of truth: counted unrepairable and left alone" do
    grant = McpBrokerGrant.create!(authorization_server: "https://strad.example.com", token_endpoint: "https://strad.example.com/t",
      resource: "https://strad.example.com/mcp", client_id: "c", access_token: "a", refresh_token: "r")
    before = raw_column(McpBrokerGrant, grant.id, :access_token)
    rotate_secret_key_base!

    stats, log = run_task

    assert_equal 1, stats["mcp_broker_grants.access_token unreadable"]
    assert_equal 1, stats["mcp_broker_grants.access_token unrepairable"]
    assert_equal 0, stats["mcp_broker_grants.access_token repaired"]
    assert_equal before, raw_column(McpBrokerGrant, grant.id, :access_token)
    assert_match(/mcp_broker_grants\.access_token checked=1 unreadable=1 repaired=0 unrepairable=1/, log)
  end
end
