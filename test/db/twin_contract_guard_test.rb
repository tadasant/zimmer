# frozen_string_literal: true

require "test_helper"

# The contract phase of McpOauthCredential's encryption (stop reading, writing and
# keeping the plaintext secret columns) must not run while any encrypted twin is
# faulty: after a SECRET_KEY_BASE change that would destroy the only readable copy.
# EncryptedTwins.assert_ready_for_contract! fails closed with a count; this makes
# sure every contract step actually calls it.
#
# Any migration or post-deploy task newer than the repair task that touches those
# plaintext columns destructively must name the guard.
class TwinContractGuardTest < ActiveSupport::TestCase
  SINCE = 20261213220000 # RepairEncryptedTwinsAfterKeyChange
  GUARD = "EncryptedTwins.assert_ready_for_contract!"

  TABLE = /mcp_oauth_credentials|McpOauthCredential\b/
  SECRET = /\b(access_token|refresh_token|client_secret)\b(?!_ciphertext)/
  DESTRUCTIVE = /remove_columns?\b|\bt\.remove\b|DROP\s+COLUMN|update_all|update_columns?\b|=\s*NULL\b|\bnil\b/i

  def self.unguarded?(source)
    source.match?(TABLE) && source.match?(SECRET) && source.match?(DESTRUCTIVE) && !source.include?(GUARD)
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
    drop = "remove_column :mcp_oauth_credentials, :refresh_token, :text"
    null_out = "McpOauthCredential.update_all(access_token: nil)"
    assert self.class.unguarded?(drop)
    assert self.class.unguarded?(null_out)
    assert_not self.class.unguarded?("#{GUARD}\n#{null_out}")
    assert_not self.class.unguarded?("add_index :mcp_oauth_credentials, :server_name")
  end
end
