# frozen_string_literal: true

# The whole family of sessions a given session belongs to: the roots at the top,
# and every descendant beneath them — not just the chain of ancestors above the
# session you asked about.
#
# ## Two kinds of edge
#
# **Spawn.** "Session A spawned session B." One per session, immutable, so the
# spawn edges alone form a tree. This does NOT mean "A most recently talked to
# B": a session routinely gets followed up by a router other than the one that
# spawned it, and reading a spawn edge as "who talked to it last" would be wrong.
#
# **Uncle.** "Session A inspected session B and decided to queue or interrupt
# it." The premise is that A therefore holds information B does not, so A is
# senior — an additional parent, sibling to the spawn parent. A session can
# collect several of these over its life, and they can join two sessions with no
# spawn relationship at all, so the combined graph is a DAG rather than a tree.
# Written only by Sessions::RecordUncleEdge, which is where the rules live.
#
# Where each edge lives. Spawn is the first-class `parent_session_id` column,
# which `start_session` (MCP and REST) can set. Sessions spawned before that was
# wired recorded the same fact in `custom_metadata` as `router_session_id`, so
# the tree is DERIVED from both — the column first, that key as a fallback.
# Deriving rather than migrating is deliberate: it needs no backfill, it is
# reversible, and it never rewrites what a session recorded about itself. See
# Session#lineage_parent_id. Uncle edges live in `session_uncle_links`; they are
# new, so there is nothing to derive and no backfill to skip.
#
# ## What a DAG changes
#
# A session can now be reached by more than one path, so the walk is
# breadth-first with a `seen` set and each session is rendered once, at its
# SHALLOWEST depth. The upward walk can also arrive at more than one root — an
# uncle in a hierarchy the session was not spawned into brings that whole
# hierarchy along — so `roots` is plural. `origin` stays singular and stays the
# root of the SPAWN chain: spawning happened once and cannot change, whereas a
# root chosen from uncle edges would move whenever someone interrupted this
# session. A stable answer to "where did this come from" is worth more than a
# maximal one.
class SessionHierarchy
  # How far up from the requested session to look for its roots, and how deep
  # below them to render.
  #
  # Deep enough for the shapes that actually occur (router → worker → helper,
  # and a gate session spawned off a worker), shallow enough that a cycle or a
  # pathological chain cannot turn a page render into an unbounded walk.
  MAX_DEPTH = 8

  # Hard ceiling on nodes visited. A router that has spawned hundreds of
  # sessions would otherwise make its own detail page render the entire fleet.
  # Applies to the upward walk too: uncle edges mean "up" is no longer a single
  # chain and can fan out just as widely as "down".
  MAX_NODES = 150

  # The only columns this service reads off a session, and therefore the only
  # ones it may ask Postgres for.
  #
  # THE POINT IS WHAT IS NOT HERE. `prompt` runs to PROMPT_MAX_LENGTH, and until
  # #110 moved it out of the row `transcript` was a whole agent transcript beside
  # it — megabytes on a session that ran for hours. A bare `Session.where(…)`
  # selected both, TOAST-detoasted both, and shipped both over the wire, to read a
  # title and two integers off each row. That is not a rounding error at this
  # scale: the walk instantiates a level at a time, and repeated across the pages of
  # a 47-session lineage it once loaded 2,452 full rows and shipped 2.5 GB of
  # transcript nobody looked at — enough to starve every queue lane behind a saturated
  # database ([#1063](https://github.com/tadasant/zimmer/issues/1063)). The
  # transcript now lives in `session_transcript_chunks` and a loaded row no longer
  # drags it along, but every other reason to name the columns still holds — and a
  # legacy row the backfill has not reached still carries one.
  #
  # `parent_ids_of` plucks for the same reason, and names `prompt` as the thing
  # not to drag up. That is right and too narrow on its own: `transcript` is the
  # larger column, and pluck only covers the two loaders that want ids. The six
  # that want records go through this constant instead, so a loader added here
  # inherits the projection rather than having to remember it.
  #
  # Every name here is read somewhere below or in `node_for`:
  #   id, title, status         — the Node's own fields
  #   parent_session_id         — the spawn edge
  #   custom_metadata           — `router_session_id`, the derived spawn edge
  #   genesis, scheduling_class — `genesis_key` and `priority_class`
  #   metadata, git_root, subdirectory
  #                             — `agent_root_key`, via AgentRootsConfig.find_for_session
  #
  # ADDING A FIELD TO `Node` MEANS ADDING ITS COLUMN HERE, AND THE GUARD FOR THAT
  # IS IN CI RATHER THAN AT RUNTIME — deliberately, because at runtime there is
  # no guard at all. A missing column raises `ActiveModel::MissingAttributeError`
  # from the render, and the panel is a deferred frame: the page around it loads
  # fine and the panel alone never arrives.
  #
  # Hence `provenance_change_test.rb` renders the real partial from a projected
  # record. That is the assertion that a column left out of this list is caught by
  # the build instead of by a user noticing a panel went quiet.
  COLUMNS = %w[
    id title status parent_session_id custom_metadata
    genesis scheduling_class metadata git_root subdirectory
  ].freeze

  # Sessions as this service loads them: the projection above, never whole rows.
  #
  # Read-only by construction. Nothing in the graph writes — it renders — and a
  # projected record whose unselected attributes are simply absent has no business
  # being saved. `readonly` makes the attempt raise `ActiveRecord::ReadOnlyRecord`
  # at the save, rather than letting a partial row quietly become a partial write.
  #
  # Note the return of `origin` and `roots` is therefore MIXED: the caller's own
  # session comes back as they passed it, and everything the walk loaded comes
  # back projected and frozen against writes. Every consumer reads `id`.
  def self.graph_scope
    Session.select(*COLUMNS).readonly
  end

  # One session in the tree, with everything a renderer needs and nothing more.
  #
  # `parent_id` is the spawn parent and stays exactly what it was.
  # `uncle_ids` is the additional seniors, which a renderer must show separately
  # — indentation can only express one parent, so an uncle edge is invisible in
  # the outline unless it is named.
  #
  # `render_parent_id` is the node this one is drawn UNDER, which is the whole of
  # what indentation asserts. Normally that is the spawn parent. Two things else
  # it can be, and a renderer has to be able to tell: `via_uncle`, when the walk
  # reached this session through an uncle and its spawn parent was not in the
  # level above; and `ceiling_placed`, for the requested session when the node
  # ceiling cut the branch it lives on and it was appended to stay visible. In
  # neither case did a spawn edge put the node where it is drawn.
  Node = Struct.new(:id, :title, :agent_root, :status, :depth, :parent_id, :uncle_ids, :current,
                    :genesis, :priority_class, :render_parent_id, :via_uncle, :ceiling_placed,
                    keyword_init: true) do
    def current? = current

    # True when the indentation under this node's rendered parent really is a
    # spawn edge — which is what every surface documents indentation to mean.
    def spawn_edge? = !via_uncle && !ceiling_placed

    def label = title.presence || "Session ##{id}"

    # The agent root a reader identifies a session by, or an honest blank.
    def agent_root_label = agent_root.presence || "—"

    def uncles = Array(uncle_ids)

    def uncles? = uncles.any?

    # "also senior: #4, #9" — the phrasing the UI, the outline, and the MCP
    # markdown all use, so the three surfaces cannot describe the same edge
    # differently.
    def uncle_summary = "also senior: #{uncles.map { |uid| "##{uid}" }.join(', ')}"

    # Where this session's line of work came from, and what that buys it in the
    # scheduler. Shown on every node because genesis is inherited down a lineage:
    # seeing it beside each session is what makes "this whole branch is spot"
    # legible, and what makes an outlier — a web_ui session hanging off a
    # github_issue root — visible at a glance rather than a surprise later.
    def genesis_label = SessionGenesis.label(genesis)

    def spot? = priority_class == SessionGenesis::SPOT

    # "web_ui · priority" — the phrasing shared by the UI panel and the MCP
    # outline, so both surfaces describe a node identically.
    def genesis_summary = "#{genesis.presence || SessionGenesis::DEFAULT_KEY} · #{priority_class}"
  end

  attr_reader :session

  def initialize(session)
    @session = session
  end

  # The origin session: the highest SPAWN ancestor reachable within MAX_DEPTH.
  # Returns the session itself when it has no recorded spawn parent.
  #
  # Deliberately blind to uncle edges. Spawning happened once and is a fact about
  # the past; an origin computed over uncle edges too would change every time
  # some other session interrupted this one, and "where did this session come
  # from" would stop having a stable answer. Uncle edges still widen the rendered
  # tree — see #roots — they just do not get to relocate its origin.
  #
  # Sets @origin_truncated when the walk stopped on the bound rather than on a
  # session with no parent — i.e. this is NOT really the origin. Without that,
  # a chain deeper than MAX_DEPTH would render as a complete tree rooted at a
  # session that has a parent, which is a lie the reader has no way to catch.
  def origin
    return @origin if defined?(@origin)

    current = session
    seen = Set.new([ session.id ])
    @origin_truncated = false

    MAX_DEPTH.times do
      parent_id = current.lineage_parent_id
      break if parent_id.blank? || seen.include?(parent_id)

      parent = graph_scope.find_by(id: parent_id)
      break if parent.nil?

      seen << parent.id
      current = parent
    end

    # One more look: if the session we stopped on still has a reachable parent,
    # we ran out of budget rather than reaching the top.
    if current.lineage_parent_id.present? && !seen.include?(current.lineage_parent_id)
      @origin_truncated = Session.exists?(id: current.lineage_parent_id)
    end

    @origin = current
  end

  # Every session the tree should be rendered from: the spawn origin, plus any
  # other root reached by walking up BOTH edge kinds.
  #
  # An uncle in a hierarchy this session was never spawned into is exactly the
  # case that motivates the whole feature — the senior that interrupted us holds
  # the human context we need — and seeding the downward walk only from the spawn
  # origin would leave that senior, and everything above it, out of the tree
  # entirely.
  #
  # The spawn origin is always first, so the ordinary single-parent case renders
  # exactly as it did before. Sets @upward_truncated when the walk hit a bound
  # with seniors still unvisited.
  def roots
    @roots ||= build_roots
  end

  def root_ids = roots.map(&:id)

  # The whole graph from `roots` down, each node carrying its depth relative to
  # the roots. Always includes the requested session.
  #
  # Breadth-first DISCOVERY is load-bearing now that this is a DAG: a session
  # reachable by two paths is rendered once, at the shallower of the two depths.
  # The ORDER is depth-first over that same set, so each node immediately
  # follows the one it hangs from — see #order_depth_first for why the two
  # cannot be the same thing.
  def nodes
    @nodes ||= build_nodes
  end

  # True when the walk stopped early — the reader is seeing part of a tree.
  # Forces the walk, since that is what decides the answer.
  def truncated?
    nodes
    @truncated
  end

  def truncation_reason
    return nil unless truncated?

    "Showing at most #{MAX_NODES} sessions, #{MAX_DEPTH} levels from the highest ancestor reached. This tree is larger."
  end

  # True when any session in the graph carries an uncle edge — what a renderer
  # asks before spending a legend on explaining them.
  def uncle_edges? = nodes.any?(&:uncles?)

  # Every session id in the tree. This is the scope the human-message record is
  # gathered over.
  def session_ids = nodes.map(&:id)

  # Every session whose edges or human messages could change what this hierarchy
  # renders: the rendered tree, plus the ancestors the upward walk went through.
  # The two differ when the ceiling cut the branch an ancestor sits on. That
  # ancestor is not drawn, but a new senior of it still adds a root here.
  #
  # An open page checks an announced change against this set, so an id missing from
  # it is a panel that quietly goes stale. See BroadcastService#provenance_changed.
  def dependency_ids
    (session_ids + @ancestor_ids).uniq
  end

  def size = nodes.size

  # A single session tree is the common case; say so rather than drawing a
  # one-node diagram.
  def solitary? = nodes.size <= 1

  # Compact indented rendering, for the MCP tools that serve this graph.
  #
  # Titles are neutralized, not trusted. A session's title is writable by the
  # session itself (`action_session` → `update_title`), so an agent could
  # otherwise name itself something that opens a forged row here or a forged
  # human-message entry below it in what `get_session_provenance` returns —
  # manufacturing exactly the human authorization this whole feature exists to
  # make unforgeable.
  # An uncle edge is named rather than drawn: indentation can express one parent
  # and this graph has more than one, so a session's extra seniors are spelled
  # out on its line. Without that they would be silently invisible here while
  # visibly widening which human messages the record carries.
  #
  # A node whose indentation is NOT a spawn edge says so on its own line — see
  # #drawn_under. Indentation alone would otherwise assert a spawn edge that
  # does not exist, which is the exact failure this outline was fixed for.
  def to_outline
    nodes.map do |node|
      marker = node.current? ? " ← this session" : ""
      root = SessionHumanMessages.sanitize_for_markdown_line(node.agent_root_label)
      label = SessionHumanMessages.sanitize_for_markdown_line(node.label)
      uncles = node.uncles? ? " (#{node.uncle_summary})" : ""
      "#{'  ' * node.depth}- ##{node.id} [#{root}] {#{node.genesis_summary}} #{label}#{uncles}#{drawn_under(node)}#{marker}"
    end.join("\n")
  end

  # True when any node in the graph is drawn under something other than its
  # spawn parent — what a renderer asks before spending prose on explaining the
  # marker. The mirror of #uncle_edges?.
  def redrawn_edges? = nodes.any? { |node| !node.spawn_edge? }

  # Juniors of a set of sessions: spawn children plus uncle-edge juniors,
  # resolving all three representations in a fixed number of queries rather than
  # one per parent.
  #
  # Each junior comes back as `[record, reached_through, by_uncle]` — WHICH of
  # the sessions above reached it, and whether that edge was an uncle edge —
  # because the render has to hang it from that exact session rather than from
  # whichever sibling sorted last (#571). Deriving the edge a second time in a
  # second method is how the two silently drift, and a junior the second
  # derivation failed to attach would be drawn with no parent and a broken
  # indent rather than raising. So there is one derivation and it is this one.
  #
  # Spawn beats uncle when both reach into the same level, because indentation
  # is documented as the spawn edge on all three surfaces.
  def self.juniors_of(parent_ids)
    return [] if parent_ids.empty?

    above = parent_ids.to_set
    reached = {}

    graph_scope.where(parent_session_id: parent_ids).each do |child|
      reached[child.id] ||= [ child, child.parent_session_id, false ]
    end

    graph_scope.where("custom_metadata->>'router_session_id' IN (?)", parent_ids.map(&:to_s)).each do |child|
      via = child.lineage_parent_candidate_ids.find { |id| above.include?(id) }
      reached[child.id] ||= [ child, via, false ] if via
    end

    # Lowest uncle id wins, so a junior with two seniors in this level hangs
    # from a stable one rather than from whichever row came back first.
    uncle_of = {}
    SessionUncleLink.where(uncle_session_id: parent_ids)
                    .order(:uncle_session_id)
                    .pluck(:session_id, :uncle_session_id)
                    .each { |child_id, uncle_id| uncle_of[child_id] ||= uncle_id }

    graph_scope.where(id: uncle_of.keys - reached.keys).each do |child|
      reached[child.id] = [ child, uncle_of[child.id], true ]
    end

    reached.values.sort_by { |child, _, _| child.id }
  end

  # The id-only form, for callers asking a reachability question rather than
  # rendering anything (Sessions::RecordUncleEdge's acyclicity check). Same three
  # edge representations, no Session instantiation.
  def self.child_ids_of(parent_ids)
    return [] if parent_ids.empty?

    ids = Session.where(parent_session_id: parent_ids).pluck(:id)
    ids += Session.where("custom_metadata->>'router_session_id' IN (?)", parent_ids.map(&:to_s)).pluck(:id)
    ids += SessionUncleLink.where(uncle_session_id: parent_ids).pluck(:session_id)
    ids.uniq
  end

  # Seniors of a set of sessions: spawn parents plus uncles. The upward mirror of
  # children_of, and the reason `roots` can return more than one session.
  def self.parent_ids_of(child_ids)
    return [] if child_ids.empty?

    # Plucked rather than instantiated: this runs once per upward level on every
    # detail-page render, and building whole Session objects would drag up to
    # PROMPT_MAX_LENGTH of prompt text per row to read one integer off each.
    # Mirrors Session#lineage_parent_id — the column wins, the metadata key is
    # the fallback.
    spawn = Session.where(id: child_ids)
                   .pluck(:parent_session_id, Arel.sql("custom_metadata->>'router_session_id'"))
                   .filter_map { |column, derived| column || (derived.presence && Integer(derived, exception: false)) }
    uncles = SessionUncleLink.where(session_id: child_ids).pluck(:uncle_session_id)

    (spawn + uncles).uniq
  end

  private

  # The class-level projection, reachable from the instance walk. Named rather
  # than spelled `self.class.graph_scope` at each call site so that every loader
  # in this file reads the same way whether it sits on the class or the instance.
  def graph_scope = self.class.graph_scope

  # Walk up over BOTH edge kinds, breadth-first, collecting every session that
  # has no seniors of its own. The spawn origin is computed separately (and
  # first) so it can lead the list and so its own truncation flag is preserved.
  #
  # Bounded the same two ways the downward walk is: MAX_DEPTH levels and
  # MAX_NODES sessions visited. Uncle edges mean "up" fans out rather than
  # forming a chain, so an unbounded upward walk is now as expensive as an
  # unbounded downward one.
  def build_roots
    spawn_origin = origin
    @upward_truncated = @origin_truncated

    seen = Set.new([ session.id ])
    ancestors = []
    frontier = [ session.id ]
    stalled = []
    depth = 0

    while frontier.any?
      senior_ids = self.class.parent_ids_of(frontier) - seen.to_a
      break if senior_ids.empty?

      depth += 1
      if depth > MAX_DEPTH || seen.size + senior_ids.size > MAX_NODES
        # Out of budget with seniors still above. Those sessions anchor the
        # render — dropping the branch would silently lose a whole hierarchy —
        # and the flag says the reader is seeing a subgraph.
        stalled = frontier
        @upward_truncated = true
        break
      end

      seen.merge(senior_ids)
      level = graph_scope.where(id: senior_ids).to_a
      # A senior id that does not resolve is a DEAD POINTER, not a walk that ran
      # out of budget — `custom_metadata["router_session_id"]` is never cleaned
      # up when the router is deleted, unlike the column, which is nullified.
      # `topmost` and `origin` both treat a dangling id as "nothing above here",
      # so flagging truncation on it would make the same fact read as a complete
      # tree in two places and a partial one here.
      ancestors.concat(level)
      frontier = level.map(&:id)
    end

    @ancestor_ids = ancestors.map(&:id)
    anchors = topmost(ancestors + [ session ]) + graph_scope.where(id: stalled).to_a

    # The spawn origin leads, so the ordinary single-parent case renders exactly
    # as it did before uncle edges existed. A session with no seniors at all is
    # its own origin and its own root.
    ([ spawn_origin ] + anchors.sort_by(&:id)).uniq(&:id)
  end

  # Of these sessions, the ones with no senior that still exists — a spawn
  # parent pointing at a deleted session is not a parent, it is a dead pointer,
  # and the session below it is the top of what remains.
  def topmost(records)
    ids = records.map(&:id)
    with_uncles = SessionUncleLink.where(session_id: ids).distinct.pluck(:session_id).to_set
    parent_ids = records.filter_map(&:lineage_parent_id).uniq
    live_parents = parent_ids.any? ? Session.where(id: parent_ids).pluck(:id).to_set : Set.new

    records.reject do |record|
      with_uncles.include?(record.id) || live_parents.include?(record.lineage_parent_id)
    end
  end

  def build_nodes
    seeds = roots
    # roots sets @upward_truncated; an incomplete upward walk means the graph we
    # are about to render is a subgraph, whatever the downward walk finds.
    @truncated = @upward_truncated

    # (record, depth) pairs rather than Nodes, so the uncle edges for the whole
    # graph can be fetched in one query at the end instead of one per node.
    collected = seeds.map { |root| [ root, 0 ] }
    seen = Set.new(seeds.map(&:id))
    # child id => the id of the session in the level above it was reached
    # through. Without this the walk knows a level's juniors only as a flat set
    # and the render has nothing to hang them from — see #order_depth_first.
    attached_to = {}
    via_uncle.clear
    ceiling_placed.clear
    frontier = seeds
    depth = 0

    while frontier.any?
      # The depth check comes AFTER discovering the next level, so a tree that
      # happens to be exactly MAX_DEPTH deep is reported complete rather than
      # truncated — we only claim truncation when there is something we did not
      # show.
      next_frontier = self.class.juniors_of(frontier.map(&:id)).reject { |child, _, _| seen.include?(child.id) }
      break if next_frontier.empty?

      depth += 1
      if depth > MAX_DEPTH
        @truncated = true
        break
      end

      # Marked seen as the level is discovered, not as it is appended: in a DAG
      # a session can be a junior of two sessions in the same frontier, and
      # without this it would be collected twice at the same depth.
      #
      # `ceiling_hit` is local rather than the @truncated flag: @truncated may
      # already be true because the UPWARD walk was cut, and reusing it as the
      # loop's exit signal would end the downward walk after a single level —
      # silently shrinking the graph, and with it the scope human messages are
      # gathered over.
      admitted = []
      ceiling_hit = false
      next_frontier.each do |child, reached_through, by_uncle|
        if collected.size >= MAX_NODES
          ceiling_hit = true
          @truncated = true
          break
        end

        seen << child.id
        collected << [ child, depth ]
        # Recorded as the node is admitted, from the one derivation that found
        # it, so every collected node has an attachment BY CONSTRUCTION rather
        # than by an invariant nothing asserts.
        attached_to[child.id] = reached_through
        via_uncle << child.id if by_uncle
        admitted << child
      end

      break if ceiling_hit

      frontier = admitted
    end

    ordered = order_depth_first(collected, seeds, attached_to)

    # The requested session must always be visible, even if the ceiling cut the
    # branch it lives on — a detail page that omits the session you are looking
    # at is worse than one that admits it is truncated.
    unless seen.include?(session.id)
      # Rendered one level below the last node we did collect rather than at the
      # root: claiming depth 0 would draw it as a sibling of the origin, which
      # is a worse lie than an approximate depth. It names the node it ends up
      # under and records that the CEILING put it there — no edge did, and
      # leaving `spawn_edge?` true would make this the one line in the outline
      # asserting a spawn edge that does not exist.
      anchor, anchor_depth = ordered.last
      attached_to[session.id] = anchor&.id
      ceiling_placed << session.id
      ordered << [ session, (anchor_depth || 0) + 1 ]
      @truncated = true
    end

    uncles = uncle_ids_for(ordered.map { |record, _| record.id })
    ordered.map do |record, node_depth|
      node_for(record, depth: node_depth, uncle_ids: uncles[record.id] || [], render_parent_id: attached_to[record.id])
    end
  end

  # The collected graph reordered so that every session immediately follows the
  # one it hangs from, with its whole subtree ahead of the next sibling.
  #
  # Discovery has to stay breadth-first — that is what renders a session
  # reachable by two paths once, at its shallowest depth — but the OUTPUT of a
  # breadth-first walk is grouped by level, and a renderer that indents by depth
  # reads a level as belonging to the last node of the level above it. So the
  # set and every depth come from the breadth-first walk and only the order
  # changes here.
  #
  # Anything collected but unattached — the roots, and the requested session
  # when the ceiling cut its branch — is emitted after the tree rather than
  # dropped. This reorders the node set; it must never change it, since that set
  # is the scope the human-message record is gathered over.
  def order_depth_first(collected, seeds, attached_to)
    by_parent = Hash.new { |hash, key| hash[key] = [] }
    collected.each do |pair|
      parent_id = attached_to[pair.first.id]
      by_parent[parent_id] << pair if parent_id
    end

    seed_ids = seeds.map(&:id).to_set
    stack = collected.select { |record, _| seed_ids.include?(record.id) }.reverse
    ordered = []
    emitted = Set.new

    until stack.empty?
      pair = stack.pop
      record = pair.first
      next unless emitted.add?(record.id)

      ordered << pair
      stack.concat(by_parent[record.id].reverse)
    end

    ordered.concat(collected.reject { |record, _| emitted.include?(record.id) })
  end

  # Uncle edges for every session in the graph, in one query. Only edges whose
  # senior is itself in the graph are kept: naming a session the reader cannot
  # see, and whose messages are not in scope, would be a dangling reference.
  def uncle_ids_for(ids)
    return {} if ids.empty?

    SessionUncleLink.where(session_id: ids, uncle_session_id: ids)
                    .order(:uncle_session_id)
                    .pluck(:session_id, :uncle_session_id)
                    .group_by(&:first)
                    .transform_values { |pairs| pairs.map(&:last) }
  end

  def node_for(record, depth:, uncle_ids: [], render_parent_id: nil)
    Node.new(
      id: record.id,
      title: record.title,
      agent_root: record.agent_root_key(roots: agent_roots),
      status: record.status,
      depth: depth,
      parent_id: record.lineage_parent_id,
      uncle_ids: uncle_ids,
      current: record.id == session.id,
      genesis: record.genesis_key,
      priority_class: record.priority_class(genesis_overrides),
      render_parent_id: render_parent_id,
      via_uncle: via_uncle.include?(record.id),
      ceiling_placed: ceiling_placed.include?(record.id)
    )
  end

  # The nodes drawn under something a spawn edge did not put them under. Lazily
  # initialized rather than assigned only in #build_nodes, so #node_for is not
  # silently coupled to having been called from there.
  def via_uncle = @via_uncle ||= Set.new

  def ceiling_placed = @ceiling_placed ||= Set.new

  # What indentation is asserting on this line, when what it asserts is not a
  # spawn edge. Silent on the ordinary case: naming the parent that every line
  # already visibly hangs from would be noise on every row of every outline.
  def drawn_under(node)
    return "" if node.spawn_edge?

    if node.ceiling_placed
      anchor = node.render_parent_id ? "under ##{node.render_parent_id}" : "at the end"
      " (shown #{anchor} because the node ceiling cut its branch — no edge put it there)"
    elsif node.parent_id.present?
      " (shown under uncle ##{node.render_parent_id}, not its spawn parent)"
    else
      " (shown under uncle ##{node.render_parent_id}; it has no spawn parent)"
    end
  end

  # Built once per hierarchy for the same reason as the overrides below: every
  # `AgentRootsConfig.all` rebuilds the whole catalog, and doing that per node was
  # most of the CPU a 150-node panel cost.
  def agent_roots = @agent_roots ||= AgentRootsConfig.all

  # Read the per-genesis overrides once per hierarchy rather than once per node —
  # a 150-node tree would otherwise hit AppSetting 150 times to answer the same
  # question.
  def genesis_overrides
    @genesis_overrides ||= AppSetting.current.genesis_class_overrides || {}
  end
end
