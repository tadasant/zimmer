# frozen_string_literal: true

# One rehearsal by TranscriptPurgeJob: purge a session, restore it from object storage,
# and check the restored chunks hash to the row's digest. The purge runs only while a
# drill has succeeded within TranscriptPurgeJob::DRILL_EVERY.
class TranscriptRestoreDrill < ApplicationRecord
  scope :succeeded, -> { where(succeeded: true) }
end
