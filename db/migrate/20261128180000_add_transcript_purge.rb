# frozen_string_literal: true

# What TranscriptPurgeJob needs to take a stored transcript out of Postgres and put it
# back. See TranscriptPurger and TranscriptRestorer.
#
#   sessions.transcript_purged_at         set when the chunks were deleted; nil otherwise
#   sessions.transcript_purge_copy_id     the TranscriptCopy the purge verified, and
#                                         what a restore reads back
#   sessions.transcript_restored_at       when it was last put back; not purged again
#                                         for TranscriptPurgeJob::KEEP_RESTORED
#   session_conversation_texts            what was said in a purged session, kept so
#                                         search still finds it
#   transcript_restore_drills             each time the purge proved, on one session,
#                                         that it can put a transcript back
class AddTranscriptPurge < ActiveRecord::Migration[8.1]
  def change
    add_column :sessions, :transcript_purged_at, :datetime
    add_column :sessions, :transcript_purge_copy_id, :bigint
    add_column :sessions, :transcript_restored_at, :datetime
    # What /health counts on every refresh, without a scan of `sessions`.
    add_index :sessions, :id, name: "index_sessions_on_id_where_transcript_purged", where: "transcript_purged_at IS NOT NULL"

    create_table :session_conversation_texts do |t|
      t.references :session, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.text :content, null: false
      t.bigint :byte_size, null: false, default: 0
      t.timestamps
    end

    create_table :transcript_restore_drills do |t|
      t.bigint :session_id, null: false
      t.bigint :transcript_copy_id
      t.boolean :succeeded, null: false, default: false
      t.string :detail
      t.timestamps
    end
    add_index :transcript_restore_drills, [ :succeeded, :created_at ]
  end
end
