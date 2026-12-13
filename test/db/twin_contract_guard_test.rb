# frozen_string_literal: true

require "test_helper"

# The contract phase of McpOauthCredential's encryption must not NULL the plaintext
# secret columns while any encrypted twin is faulty: after a SECRET_KEY_BASE change
# that would destroy the only readable copy. EncryptedTwins.assert_ready_for_contract!
# fails closed with a count; this makes sure the step that NULLs them calls it.
#
# Scope: migrations and post-deploy tasks newer than the repair task. Dropping the
# columns afterwards is not checked here (the guard cannot pass once the plaintext is
# NULL, and TwoPhaseColumnDropGuard covers the drop), and neither is app code that
# switches reads to the twin: that step ships a post-deploy task calling the guard.
class TwinContractGuardTest < ActiveSupport::TestCase
  SINCE = 20261213220000 # RepairEncryptedTwinsAfterKeyChange
  GUARD = "EncryptedTwins.assert_ready_for_contract!"

  TABLE = /mcp_oauth_credentials|McpOauthCredential\b/
  SECRET = /\b(?:access_token|refresh_token|client_secret)\b/
  # A secret column NULLed in one statement: `update_all(access_token: nil)`,
  # `update_columns(refresh_token: nil, …)`, `SET client_secret = NULL`.
  NULLS_PLAINTEXT = /
    \bupdate_(?:all|columns?)\b[^\n]*#{SECRET}:\s*nil\b |
    \bSET\b[^\n]*#{SECRET}\s*=\s*NULL\b
  /xi

  def self.unguarded?(source)
    source.match?(TABLE) && source.match?(NULLS_PLAINTEXT) && !source.include?(GUARD)
  end

  def files
    Dir[Rails.root.join("db/{migrate,post_deploy}/*.rb")].select { |path| File.basename(path).to_i > SINCE }
  end

  test "every contract step on the plaintext secret columns calls the twin guard first" do
    offenders = files.select { |path| self.class.unguarded?(File.read(path)) }
    assert_empty offenders.map { |p| File.basename(p) },
      "these touch McpOauthCredential's plaintext secret columns without calling #{GUARD} first"
  end

  test "the detector flags a contract step without the guard and passes one with it" do
    null_out = "McpOauthCredential.update_all(access_token: nil, refresh_token: nil)"
    raw_sql = "execute \"UPDATE mcp_oauth_credentials SET client_secret = NULL\""
    assert self.class.unguarded?(null_out)
    assert self.class.unguarded?(raw_sql)
    assert_not self.class.unguarded?("#{GUARD}\n#{null_out}")
    assert_not self.class.unguarded?("add_index :mcp_oauth_credentials, :server_name")
    assert_not self.class.unguarded?("McpOauthCredential.where(access_token: nil).find_each { |c| EncryptedTwins.repair!(c) }")
    assert_not self.class.unguarded?(File.read(Dir[Rails.root.join("db/post_deploy/*_repair_encrypted_twins_after_key_change.rb")].first)),
      "a copy of the repair task for a later rotation must not trip it"
  end
end
