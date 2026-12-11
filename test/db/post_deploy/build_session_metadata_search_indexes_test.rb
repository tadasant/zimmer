# frozen_string_literal: true

require "test_helper"

class BuildSessionMetadataSearchIndexesTest < ActiveSupport::TestCase
  # CREATE INDEX CONCURRENTLY cannot run inside a transaction.
  self.use_transactional_tests = false

  setup do
    @entry = PostDeployTask::Registry.find("20261211160100")
    assert @entry, "the task file must ship in db/post_deploy"
    @indexes = @entry.task_class::INDEXES.keys
    drop_indexes
  end

  teardown do
    finish_building
    PostDeployTaskRun.where(name: @entry.task_name).delete_all
  end

  test "builds one index a pass until all three are valid, then does nothing" do
    assert_equal [ PostDeployTask::CONTINUE, PostDeployTask::CONTINUE, nil ], Array.new(3) { task.up }
    assert_equal @indexes.sort, valid_indexes

    before = filenodes
    assert_nil task.up
    assert_equal before, filenodes, "a repeat run must not rebuild"
  end

  test "rebuilds an index an interrupted build left invalid" do
    finish_building
    index = "index_sessions_on_title_trgm"
    connection.execute("UPDATE pg_index SET indisvalid = false WHERE indexrelid = '#{index}'::regclass")
    broken = filenodes.to_h[index]

    finish_building

    assert_includes valid_indexes, index
    assert_not_equal broken, filenodes.to_h[index]
  end

  test "defines the indexes the schema declares, so a fresh install and production agree" do
    finish_building
    built = definitions
    drop_indexes
    migration = Rails.root.glob("db/migrate/*_add_metadata_search_indexes_to_sessions.rb").first
    require migration
    ActiveRecord::Migration.suppress_messages { AddMetadataSearchIndexesToSessions.new.up }

    assert_equal built, definitions
  end

  test "asks to be resumed when a transaction is open or another builder holds the lock" do
    ActiveRecord::Base.transaction { assert_equal PostDeployTask::CONTINUE, task.up }

    other = ActiveRecord::Base.connection_pool.checkout
    other.select_value("SELECT pg_advisory_lock(#{@entry.task_class::ADVISORY_LOCK_KEY})")
    assert_equal PostDeployTask::CONTINUE, task.up
    assert_empty valid_indexes
  ensure
    if other
      other.select_value("SELECT pg_advisory_unlock(#{@entry.task_class::ADVISORY_LOCK_KEY})")
      ActiveRecord::Base.connection_pool.checkin(other)
    end
  end

  test "the search predicate can use the indexes" do
    finish_building
    sql = Session.where(SessionSearchable::METADATA_PREDICATE, SessionSearchable.search_binds("1796995823")).to_sql
    plan = ActiveRecord::Base.transaction do
      connection.execute("SET LOCAL enable_seqscan = off")
      connection.select_values("EXPLAIN #{sql}").join("\n")
    end

    @indexes.each { |index| assert_includes plan, index }
  end

  private

  def connection = ActiveRecord::Base.connection

  def task
    run = PostDeployTaskRun.find_or_create_by!(version: @entry.version) { |row| row.name = @entry.task_name }
    @entry.task_class.new(run: run, deadline: 1.minute.from_now)
  end

  def finish_building = 4.times { break if task.up.nil? }

  def drop_indexes = @indexes.each { |index| connection.execute("DROP INDEX IF EXISTS #{index}") }

  def quoted = @indexes.map { |index| connection.quote(index) }.join(", ")

  def valid_indexes
    connection.select_values("SELECT c.relname FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid WHERE i.indisvalid AND c.relname IN (#{quoted})").sort
  end

  def filenodes = connection.select_rows("SELECT relname, relfilenode FROM pg_class WHERE relname IN (#{quoted}) ORDER BY 1")

  def definitions = connection.select_rows("SELECT indexname, indexdef FROM pg_indexes WHERE indexname IN (#{quoted}) ORDER BY 1")
end
