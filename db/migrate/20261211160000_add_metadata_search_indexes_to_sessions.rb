# frozen_string_literal: true

# Trigram indexes behind SessionSearchable::METADATA_PREDICATE, the substring search over a
# session's title, metadata and custom_metadata.
#
# Built inline only on a small table. On a large one the build outlasts the 120-second
# `deploy_timeout` that health-gates `db:prepare`, so this declines and
# db/post_deploy/20261211160100_build_session_metadata_search_indexes.rb does it. The extension
# is left to that task too, so a large install whose database role may not create it still boots.
class AddMetadataSearchIndexesToSessions < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  MAX_INLINE_ROWS = 5_000
  MAX_INLINE_BYTES = 50.megabytes

  INDEXES = {
    "index_sessions_on_title_trgm" => "title gin_trgm_ops",
    "index_sessions_on_metadata_text_trgm" => "(metadata::text) gin_trgm_ops",
    "index_sessions_on_custom_metadata_text_trgm" => "(custom_metadata::text) gin_trgm_ops"
  }.freeze

  def up
    if large_table?
      say "sessions is too large to index during a deploy; the post-deploy task builds these"
      return
    end

    enable_extension "pg_trgm"
    INDEXES.each do |name, expression|
      execute "CREATE INDEX CONCURRENTLY IF NOT EXISTS #{name} ON sessions USING gin (#{expression})"
    end
  end

  def down
    INDEXES.each_key { |name| execute "DROP INDEX CONCURRENTLY IF EXISTS #{name}" }
  end

  private

  # Bytes as well as rows: a restored table has never been analyzed, and reports -1 rows.
  def large_table?
    select_value("SELECT pg_table_size('sessions'::regclass)").to_i > MAX_INLINE_BYTES ||
      select_value("SELECT reltuples FROM pg_class WHERE oid = 'sessions'::regclass").to_f > MAX_INLINE_ROWS
  end
end
