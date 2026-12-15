# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# What a change to a session's lineage or human messages costs, and who hears about it.
#
# Open session pages keep their provenance panel current by refetching it when a change
# they depend on is announced. The announcement is one small message. Rendering the panel
# of every session in the lineage for every change instead is quadratic, and at 150
# sessions that holds the whole `default` lane (#329). These tests hold the two properties that make the cheap version correct: announcing stays constant-cost
# however wide the lineage, and every panel that a change alters is told about it.
class ProvenanceChangeTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  def create_session(**overrides)
    Session.create!({ git_root: "https://github.com/test/repo.git", prompt: "work", title: "Session" }.merge(overrides))
  end

  def add_message(session, content: "ship it")
    session.human_messages.create!(
      author: "tadasant", channel: HumanMessage::WEB_UI, content: content, occurred_at: Time.current
    )
  end

  test "a spawn announces the parent, which is the session open panels already list" do
    parent = create_session(title: "Parent")

    assert_equal [ [ parent.id ] ], announced_by { create_session(parent_session_id: parent.id) }
  end

  test "a spawn recorded only as router_session_id announces that router" do
    router = create_session(title: "Router")

    assert_equal [ [ router.id ] ],
                 announced_by { create_session(custom_metadata: { "router_session_id" => router.id.to_s }) }
  end

  test "a parentless session announces nothing" do
    assert_empty(announced_by { create_session })
  end

  test "a human message announces the session it was said to" do
    session = create_session

    assert_equal [ [ session.id ] ], announced_by { add_message(session) }
  end

  test "an uncle edge announces both ends, when it is written and when it is removed" do
    junior = create_session
    senior = create_session
    link = nil

    assert_equal [ [ junior.id, senior.id ] ],
                 announced_by { link = SessionUncleLink.create!(session: junior, uncle_session: senior) }
    assert_equal [ [ junior.id, senior.id ] ], announced_by { link.destroy! }
  end

  # The change that matters is the one that reaches a panel, so this compares panels
  # rather than messages: every session whose rendered graph differs after the change
  # must have listed one of the announced ids before it.
  test "every panel a change alters depended on an announced session beforehand" do
    root = create_session(title: "Root")
    left = create_session(title: "Left", parent_session_id: root.id)
    right = create_session(title: "Right", parent_session_id: root.id)
    leaf = create_session(title: "Leaf", parent_session_id: left.id)
    other_root = create_session(title: "Other root")
    other_leaf = create_session(title: "Other leaf", parent_session_id: other_root.id)
    everyone = [ root, left, right, leaf, other_root, other_leaf ]

    {
      "spawn" => -> { create_session(title: "New", parent_session_id: leaf.id) },
      "message" => -> { add_message(right, content: "look here") },
      "uncle edge" => -> { SessionUncleLink.create!(session: leaf, uncle_session: other_leaf) },
      "uncle removal" => -> { SessionUncleLink.find_by!(session: leaf, uncle_session: other_leaf).destroy! }
    }.each do |name, change|
      before = everyone.to_h { |s| [ s.id, [ panel_facts(s), dependency_ids(s) ] ] }
      announced = announced_by(&change).flatten
      altered = everyone.reject { |s| panel_facts(s) == before[s.id].first }

      assert altered.any?, "#{name} altered no panel, so this proved nothing"
      altered.each do |s|
        assert (before[s.id].last & announced).any?,
               "#{name} changed #{s.title}'s panel, which listed none of the announced sessions"
      end
    end
  end

  # The ceiling can cut the branch an ancestor sits on, so it is not among the rendered
  # nodes. A new senior of that ancestor still adds a root to this panel.
  test "a panel depends on an ancestor the node ceiling left undrawn" do
    root = create_session(title: "Root")
    bulk_children(root, SessionHierarchy::MAX_NODES + 5)
    ancestor = create_session(title: "Cut ancestor", parent_session_id: root.id)
    leaf = create_session(title: "Leaf", parent_session_id: ancestor.id)

    hierarchy = SessionHierarchy.new(leaf)

    assert_not_includes hierarchy.session_ids, ancestor.id
    assert_includes hierarchy.dependency_ids, ancestor.id
  end

  # The regression test for the lane wedge (#329), at the node ceiling.
  test "a change in a 150-session lineage costs one small message, not a walk or a render" do
    leaf = wide_lineage.last

    SessionsController.expects(:render).never
    SessionHierarchy.expects(:new).never
    captured = nil
    statements = statements_during { captured = capture_turbo_broadcasts { add_message(leaf) } }

    assert_equal 1, captured.count { |b| b.action == :provenance_changed }
    assert_operator statements.size, :<=, 10, statements.join("\n")
  end

  test "a burst across a 150-session lineage queues no work" do
    sessions = wide_lineage

    # The message's own follow-up is the one job a human message is allowed to queue.
    assert_no_enqueued_jobs(except: HumanInterventionPromotionJob) do
      captured = capture_turbo_broadcasts { sessions.last(33).each { |s| add_message(s) } }
      assert_equal 33, captured.count { |b| b.action == :provenance_changed }
    end
  end

  # The refetch runs on a web thread, so what one panel costs at the ceiling is the other
  # half of the bound. The walk is a few queries per level and none per node.
  test "rendering one panel at the node ceiling stays a fixed number of queries" do
    leaf = wide_lineage.last
    add_message(leaf)

    roots = AgentRootsConfig.all
    AgentRootsConfig.expects(:all).once.returns(roots)
    html = nil
    statements = statements_during { html = render_panel(leaf) }

    assert_includes html, "150 sessions"
    assert_operator statements.size, :<=, 40, "#{statements.size} queries for one panel"
  end

  test "a dead cable does not fail the create that announced" do
    parent = create_session(title: "Parent")
    BroadcastService.any_instance.stubs(:sleep)

    child = nil
    assert_nothing_raised do
      capture_turbo_broadcasts(raises: StandardError.new("cable down")) do
        child = create_session(title: "Child", parent_session_id: parent.id)
      end
    end
    assert child.persisted?
  ensure
    BroadcastService.new.reset_circuit_breaker
  end

  # `sessions.transcript` is megabytes on a session that ran for hours, and since #110 it
  # is assembled from `session_transcript_chunks`. Reading it per node to show a title is
  # what wedged this path in #1063.
  test "a panel never asks Postgres for a session's transcript" do
    router = create_session(title: "Router")
    child = create_session(title: "Child", parent_session_id: router.id)
    projected = SessionHierarchy.graph_scope.find(child.id)

    statements = statements_during { render_panel(projected) }
    offenders = statements.select do |sql|
      sql.match?(/SELECT\s+"sessions"\.\*/) || sql.include?('"sessions"."transcript"') || sql.include?("session_transcript_chunks")
    end

    assert statements.any? { |sql| sql.include?('"sessions"."title"') }, "no session was loaded, so this proved nothing"
    assert_empty offenders, "load through SessionHierarchy.graph_scope instead"
  end

  # A column missing from SessionHierarchy::COLUMNS raises MissingAttributeError from the
  # panel's render, and the panel is a deferred frame: the page loads and the panel alone
  # never arrives. So the real partial is rendered here from a projected record.
  test "the projection carries every attribute the rendered panel reads" do
    # A git_root the catalog carries: find_for_session compares `url && subdirectory`,
    # and against an unknown url `subdirectory` would never be read.
    in_catalog = { git_root: AgentRootsConfig.all.first.url }
    router = create_session(title: "Router", genesis: "web_ui", scheduling_class: "priority", **in_catalog)
    child = create_session(title: "Child", parent_session_id: router.id, **in_catalog)
    SessionUncleLink.create!(session: child, uncle_session: create_session(title: "Senior", **in_catalog))
    add_message(child)

    # From the child, so the walk goes up to the router and the uncle and back down.
    html = render_panel(SessionHierarchy.graph_scope.find(child.id))

    assert_includes html, "Session hierarchy"
    assert_includes html, "Router"
    assert_includes html, "also senior"
    assert_includes html, "ship it"
    # Resolved to a real root, not the em dash fallback, which proves `metadata`,
    # `git_root` and `subdirectory` were all readable.
    pills = html.scan(%r{title="Agent root">\s*(.*?)\s*</span>}m).flatten
    assert_equal [ AgentRootsConfig.all.first.name ], pills.uniq
  end

  private

  def announced_by(&block)
    capture_turbo_broadcasts { block.call }
      .select { |b| b.action == :provenance_changed }
      .map { |b| b.attributes[:"session-ids"].split(" ").map(&:to_i) }
  end

  def dependency_ids(session) = SessionHierarchy.new(Session.find(session.id)).dependency_ids

  def panel_facts(session)
    record = SessionHumanMessages.new(Session.find(session.id))
    [ record.hierarchy.nodes.map { |n| [ n.id, n.depth, n.uncles ] }, record.entries.map { |e| e.message.id } ]
  end

  # A root, ten workers, and their 139 children: 150 in all.
  def wide_lineage
    root = create_session(title: "Root")
    workers = bulk_children(root, 10)
    leaves = workers.each_with_index.flat_map { |w, i| bulk_children(w, i.zero? ? 13 : 14) }
    [ root, *workers, *leaves ].tap do |all|
      assert_equal SessionHierarchy::MAX_NODES, SessionHierarchy.new(all.last).size
    end
  end

  # Inserted rather than created, because 150 creates would spend the test on callbacks.
  def bulk_children(parent, count)
    attributes = {
      git_root: parent.git_root, prompt: "work", status: "waiting", title: "Child of #{parent.id}",
      agent_runtime: parent.agent_runtime, parent_session_id: parent.id
    }
    ids = Session.insert_all!(Array.new(count) { attributes }, returning: :id).rows.flatten
    Session.where(id: ids).order(:id).to_a
  end

  def render_panel(session)
    SessionsController.render(partial: "sessions/session_hierarchy", locals: { agent_session: session })
  end

  # Statements that reached Postgres: query-cache hits are not load on it.
  def statements_during
    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      next if payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name])

      statements << payload[:sql]
    end
    yield
    statements
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end
end
