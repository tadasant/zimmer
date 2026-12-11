# frozen_string_literal: true

# Builds the trigram indexes that db/migrate/20261211160000_add_metadata_search_indexes_to_sessions.rb
# declines to build on a large `sessions` table, because the build outlasts the deploy's health gate.
#
# Safe to repeat: an advisory lock keeps two builders apart, an index an interrupted
# `CREATE INDEX CONCURRENTLY` left invalid is dropped first (`IF NOT EXISTS` would skip it forever),
# and a valid one is left alone. One index per pass, so each build gets its own lease.
class BuildSessionMetadataSearchIndexes < PostDeployTask
  INDEXES = {
    "index_sessions_on_title_trgm" => "title gin_trgm_ops",
    "index_sessions_on_metadata_text_trgm" => "(metadata::text) gin_trgm_ops",
    "index_sessions_on_custom_metadata_text_trgm" => "(custom_metadata::text) gin_trgm_ops"
  }.freeze

  # Any stable 64-bit constant. Only this task takes it.
  ADVISORY_LOCK_KEY = 82_061_211_160_100

  def up
    # Postgres refuses CONCURRENTLY inside a transaction.
    return CONTINUE if connection.transaction_open?
    return CONTINUE unless connection.select_value("SELECT pg_try_advisory_lock(#{ADVISORY_LOCK_KEY})")

    begin
      connection.execute("CREATE EXTENSION IF NOT EXISTS pg_trgm")
      name, expression = INDEXES.find { |index, _| index_valid(index) != true }
      build(name, expression) if name
    ensure
      connection.select_value("SELECT pg_advisory_unlock(#{ADVISORY_LOCK_KEY})")
    end

    INDEXES.keys.all? { |index| index_valid(index) } ? nil : CONTINUE
  end

  private

  def connection = ActiveRecord::Base.connection

  def build(name, expression)
    connection.execute("DROP INDEX CONCURRENTLY IF EXISTS #{name}") if index_valid(name) == false

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    connection.execute("CREATE INDEX CONCURRENTLY IF NOT EXISTS #{name} ON sessions USING gin (#{expression})")
    size = connection.select_value("SELECT pg_size_pretty(pg_relation_size('#{name}'::regclass))")
    checkpoint!("#{name}": "#{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(1)}s, #{size}")
  end

  # true / false / nil for valid / invalid / absent.
  def index_valid(name)
    connection.select_value(<<~SQL.squish)
      SELECT i.indisvalid FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_index i ON i.indexrelid = c.oid
      WHERE c.relname = '#{name}' AND n.nspname = current_schema()
    SQL
  end
end
