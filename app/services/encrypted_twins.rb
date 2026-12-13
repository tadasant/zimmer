# frozen_string_literal: true

# Audits, repairs and guards McpOauthCredential's encrypted twins against their
# plaintext columns.
#
# The plaintext column is the source of truth (McpOauthCredential::SECRET_COLUMNS),
# so a twin is correct exactly when it decrypts, under the current key, to the
# plaintext beside it, and is NULL when the plaintext is NULL. Anything else is one
# of three faults:
#
#   unreadable  the twin holds a ciphertext the current key cannot decrypt (written
#               before SECRET_KEY_BASE changed: the Active Record encryption keys are
#               derived from it, see config/initializers/active_record_encryption.rb)
#   missing     the plaintext is set and the twin is NULL
#   stale       the twin decrypts, to something other than the plaintext (an old
#               container or a reverted deploy wrote plaintext only)
#
# While every read takes the plaintext none of these costs anything. The CONTRACT
# phase is where they would: reading from the twin serves a stale or empty secret,
# and NULLing the plaintext destroys the only readable copy. So:
#
# - .repair! (run by the RepairEncryptedTwinsAfterKeyChange post-deploy task) brings
#   every row into line from its plaintext;
# - .assert_ready_for_contract! fails closed, with counts, while any twin is faulty.
#   Both contract steps call it first: the read switch (from a post-deploy task it
#   ships with) and the step that NULLs the plaintext (TwinContractGuardTest fails
#   CI on a migration or post-deploy task that NULLs it without the guard). It cannot
#   pass once the plaintext is NULL, which is the point: it gates that step, not the
#   later column drop.
#
# .repair! uses McpOauthCredential#mirror_plaintext_secrets!, which the first
# contract step removes; after that the plaintext is no longer a source of truth and
# there is nothing to repair from.
#
# Neither ever logs or returns a secret: only counts.
module EncryptedTwins
  FAULTS = %w[unreadable missing stale].freeze

  # Raised by .assert_ready_for_contract!. The message carries counts only.
  class NotReadyForContract < StandardError
    attr_reader :counts

    def initialize(counts)
      @counts = counts
      faulty = counts.sum { |_column, c| FAULTS.sum { |f| c[f] } }
      detail = counts.map { |column, c| "#{column}: #{FAULTS.map { |f| "#{f}=#{c[f]}" }.join(' ')}" }.join("; ")
      super("refusing to contract McpOauthCredential's plaintext secret columns: #{faulty} twin(s) " \
        "do not match their plaintext (#{detail}). Run EncryptedTwins.repair! (the " \
        "RepairEncryptedTwinsAfterKeyChange post-deploy task) and try again.")
    end
  end

  module_function

  # The state of one twin: "ok", or one of FAULTS.
  def state(credential, column)
    plaintext = credential.read_attribute(column)
    twin = "#{column}_ciphertext"
    raw = credential.read_attribute_before_type_cast(twin)
    return plaintext.nil? ? "ok" : "missing" if raw.nil?

    decrypted = credential.read_attribute(twin) # nil when unreadable (UnreadableTwinAsNil)
    return "unreadable" if decrypted.nil?

    decrypted == plaintext ? "ok" : "stale"
  end

  # Counts per twin column over every row: checked (rows with a plaintext or a
  # twin), plus one count per fault.
  #
  # @return [Hash{String => Hash{String => Integer}}] keyed by "<column>_ciphertext"
  def audit(relation = McpOauthCredential.all)
    counts = empty_counts
    relation.select(:id, *columns).find_each do |credential|
      McpOauthCredential::SECRET_COLUMNS.each { |column| tally(counts, credential, column) }
    end
    counts
  end

  # Fails closed while any twin is unreadable, missing or stale.
  #
  # @raise [NotReadyForContract] with the counts
  # @return [Hash] the audit, all faults zero
  def assert_ready_for_contract!(relation = McpOauthCredential.all)
    counts = audit(relation)
    raise NotReadyForContract, counts if counts.values.any? { |c| FAULTS.any? { |f| c[f].positive? } }

    counts
  end

  # Re-mirrors one row from its plaintext if any twin is faulty, under a row lock
  # (a token refreshed meanwhile is mirrored as refreshed), then reads it back.
  #
  # Adds to +counts+, per twin: checked, each fault found, `repaired` (a fault the
  # mirror fixed: re-encrypted from the plaintext, or cleared because the plaintext
  # is NULL) and `unrepairable` (still faulty afterwards).
  #
  # @return [Hash] +counts+
  def repair!(credential, counts = empty_counts)
    credential.with_lock do
      found = McpOauthCredential::SECRET_COLUMNS.to_h { |column| [ column, tally(counts, credential, column) ] }
      next if found.values.all?("ok")

      credential.mirror_plaintext_secrets!
      fresh = McpOauthCredential.find(credential.id)
      found.each do |column, before|
        next if before == "ok"

        outcome = state(fresh, column) == "ok" ? "repaired" : "unrepairable"
        counts["#{column}_ciphertext"][outcome] += 1
      end
    end
    counts
  end

  def empty_counts
    columns.to_h { |twin| [ twin, Hash.new(0).merge("checked" => 0) ] }
  end

  def columns
    McpOauthCredential::SECRET_COLUMNS.flat_map { |column| [ column, "#{column}_ciphertext" ] }
  end

  def tally(counts, credential, column)
    twin = "#{column}_ciphertext"
    found = state(credential, column)
    if !credential.read_attribute(column).nil? || !credential.read_attribute_before_type_cast(twin).nil?
      counts[twin]["checked"] += 1
    end
    counts[twin][found] += 1 unless found == "ok"
    found
  end
end
