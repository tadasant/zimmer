# frozen_string_literal: true

# After SECRET_KEY_BASE changes, every Active Record–encrypted value written under
# the old key no longer decrypts (the encryption keys are derived from it, see
# config/initializers/active_record_encryption.rb). This repairs what has a source
# of truth to repair from, and counts what has not.
#
# - McpOauthCredential's twins: re-encrypted from the plaintext column beside them
#   (EncryptedTwins.repair!), together with any twin that is missing or stale. The
#   plaintext is not touched, so nothing that reads a credential sees a difference.
# - McpBrokerGrant#access_token / #refresh_token and McpBrokeredToken#token have no
#   plaintext copy. Counted only: a grant is recovered by Disconnect and Connect on
#   /token-broker, a child token expires on its own (docs: auth/token-broker.md).
#   Only tokens still in use (live, revoke_pending) are counted; expired, revoked and
#   already-unreadable rows need nothing.
#
# A post-deploy task rather than a migration: it needs the application's
# encryption keys and the model's write path.
#
# IDEMPOTENT, and a no-op on an empty table. A row whose twins all match is only
# read; a repaired row matches on the next run. Each row is re-read under a row lock.
#
# Its answer is in `post_deploy_task_runs` (on /health, `GET /api/v1/health`,
# `get_system_health`, /supervisor/post_deploy_task_runs) and in one log line per
# attribute, counts only, never a value:
#
#   [RepairEncryptedTwinsAfterKeyChange] mcp_oauth_credentials.access_token_ciphertext checked=… unreadable=… …
class RepairEncryptedTwinsAfterKeyChange < PostDeployTask
  TAG = "[RepairEncryptedTwinsAfterKeyChange]"
  COUNTERS = %w[checked unreadable missing stale repaired unrepairable].freeze

  def up
    outcome = sweep(McpOauthCredential.all, batch_size: 200) do |batch|
      counts = EncryptedTwins.empty_counts
      batch.each { |credential| EncryptedTwins.repair!(credential, counts) }
      # Counts and cursor in one write, so a slice that dies before it is swept
      # again rather than counted twice.
      checkpoint!(cursor: cursor.merge("sweep_last_id" => batch.last.id), **accumulate(counts))
    end
    return outcome if outcome == CONTINUE

    # Adding zeros names every attribute in the stats and the log, an empty table included.
    checkpoint!(**accumulate(EncryptedTwins.empty_counts), **broker_counts)
    report
    nil
  end

  private

  # The stats are flat ("<table>.<column> <counter>" => n), the shape the health
  # panel renders.
  def accumulate(counts)
    counts.each_with_object({}) do |(twin, c), out|
      COUNTERS.each do |counter|
        key = "mcp_oauth_credentials.#{twin} #{counter}"
        out[key] = stats.fetch(key, 0) + c[counter]
      end
    end
  end

  def broker_counts
    grants = McpBrokerGrant.find_each.map { |grant| [ grant, unreadable_attributes(grant, %i[access_token refresh_token]) ] }
    tokens = McpBrokeredToken.where(state: %w[live revoke_pending]).find_each.map { |token| [ token, unreadable_attributes(token, %i[token]) ] }

    out = {}
    { "mcp_broker_grants" => [ grants, %i[access_token refresh_token] ],
      "mcp_brokered_tokens" => [ tokens, %i[token] ] }.each do |table, (rows, attributes)|
      attributes.each do |attribute|
        unreadable = rows.count { |_row, bad| bad.include?(attribute) }
        out["#{table}.#{attribute} checked"] = rows.size
        out["#{table}.#{attribute} unreadable"] = unreadable
        out["#{table}.#{attribute} repaired"] = 0
        out["#{table}.#{attribute} unrepairable"] = unreadable
      end
    end
    out
  end

  def unreadable_attributes(record, attributes)
    attributes.reject do |attribute|
      record.public_send(attribute)
      true
    rescue ActiveRecord::Encryption::Errors::Decryption
      false
    end
  end

  def report
    attributes = stats.keys.filter_map { |key| key.split(" ", 2).first if key.include?(".") }.uniq
    attributes.each do |attribute|
      counters = COUNTERS.filter_map { |counter| "#{counter}=#{stats[[ attribute, counter ].join(' ')]}" if stats.key?("#{attribute} #{counter}") }
      logger.info("#{TAG} #{attribute} #{counters.join(' ')}")
    end
  end
end
