# frozen_string_literal: true

module Sessions
  # The single writer of uncle edges, and the place the rules live.
  #
  # Called when one session queues or interrupts another. The premise (from the
  # request this implements): a session that inspected another session and
  # decided to redirect it has meaningful additional information, and is
  # therefore senior — an additional parent, sibling to the spawn parent, hence
  # "uncle".
  #
  # ## Who is the actor
  #
  # There is no ambient caller identity to read. Zimmer's API key is shared by
  # the whole fleet — it establishes a caller, not a session — and the MCP
  # endpoint's scoping (`tool_groups`, `allowed_agent_roots`) is per-connection,
  # not per-session; the self-session server injected into every session is
  # byte-identical across all of them. So the acting session is SELF-DECLARED, by
  # an explicit `acting_session_id` on the request. That is a real limitation,
  # not a detail: see `docs/src/content/docs/limitations.md`. No declaration
  # means no edge, and a declaration that does not resolve to a session is
  # ignored rather than raised on — recording lineage must never be the reason a
  # follow-up fails to deliver.
  #
  # ## The rules
  #
  # Writing `uncle → junior` when session A acts on session B:
  #
  #   1. **Self** — A == B records nothing. A session messaging itself says
  #      nothing about lineage.
  #   2. **Already senior** — if A can already reach B going down (A is B's spawn
  #      ancestor, or an A → B uncle edge exists), record nothing. The graph
  #      already asserts what the edge would assert.
  #   3. **Inversion** — if A is currently B's junior, the seniority claim has
  #      reversed. What happens depends on which kind of edge made A the junior:
  #      * a direct **uncle edge B → A** is REPLACED by A → B. An uncle edge is a
  #        claim about who currently holds the better information, and the newer
  #        act of inspection supersedes the older one. Replacement, not addition:
  #        keeping both would assert a two-cycle, in which each session is senior
  #        to the other, which is not a fact about anything.
  #      * the **spawn edge** (B spawned A, directly or transitively) records
  #        nothing, and `parent_session_id` is never touched. B did spawn A; that
  #        is history, and a graph that rewrites it lies about something that
  #        actually happened. Nothing is lost by declining: A and B are already in
  #        one hierarchy, so the rendered tree and the human-message scope — the
  #        only two consumers of this graph — already show everything the inverted
  #        edge could add.
  #      * any other shape that would close a cycle (B is senior to A two or more
  #        hops away) is refused. Only the direct uncle edge inverts; unwinding a
  #        longer chain would mean deleting an edge neither session is party to.
  #   4. **Otherwise** — insert A → B.
  #
  # Rules 2 and 3 together are the acyclicity invariant: an edge A → B is written
  # only when B cannot already reach A, so no sequence of calls can construct a
  # cycle.
  #
  # Two things are load-bearing for that, and both are easy to get subtly wrong.
  # Inversion re-checks reachability AFTER deleting the direct edge and rolls
  # back if the target is still senior by a longer path — without that,
  # A → B → X → A is constructible from four individually-legal calls. And
  # reachability is bounded by a node budget rather than by depth: a check that
  # stopped at SessionHierarchy::MAX_DEPTH would answer "no cycle" for any path
  # longer than eight hops and let one be created.
  #
  # Past the node budget the guarantee lapses, which is why `SessionHierarchy`
  # still carries its own `seen` guards — a bound that depends on every writer
  # having been correct is not a bound.
  class RecordUncleEdge
    # How many sessions the reachability search may visit before giving up.
    #
    # Deliberately a NODE budget and not a depth one. The renderer stops at
    # SessionHierarchy::MAX_DEPTH because a reader does not need level nine; a
    # cycle check that stopped there would answer "no cycle" for any path longer
    # than eight hops and let one be created — and uncle edges accumulate over a
    # session's life and join unrelated hierarchies, so long paths are ordinary.
    # This bound exists only so a pathological graph cannot make one follow-up
    # walk the whole fleet; see the acyclicity note in the class comment for what
    # is and is not guaranteed once it is hit.
    MAX_SEARCH_NODES = 5_000

    Outcome = Struct.new(:action, :link, keyword_init: true) do
      # An edge was created — either fresh, or replacing an inverted one.
      def recorded? = %i[created inverted].include?(action)
      def inverted? = action == :inverted
    end

    # @param junior [Session] the session being queued or interrupted
    # @param acting_session_id [Integer, String, nil] the self-declared caller
    # @param source [String] the entry point, recorded on the edge for reading
    def self.call(junior:, acting_session_id:, source:)
      new(junior: junior, acting_session_id: acting_session_id, source: source).call
    end

    def initialize(junior:, acting_session_id:, source:)
      @junior = junior
      @acting_session_id = acting_session_id
      @source = source
    end

    def call
      record_handoff
      # A savepoint, because the follow-up doors call this inside the delivery's
      # own transaction (Sessions::DeliverFollowUp). Without it a failed INSERT
      # aborts that outer transaction, and the rescue below would swallow the
      # error only for the delivery's next statement to fail instead.
      ActiveRecord::Base.transaction(requires_new: true) do
        next skip(:no_actor_declared) if uncle.nil?
        next skip(:self) if uncle.id == junior.id
        next skip(:already_senior) if senior_already?

        inverted = SessionUncleLink.find_by(session_id: uncle.id, uncle_session_id: junior.id)
        next invert(inverted) if inverted
        next skip(:would_create_cycle) if junior_of_actor?

        create_edge
      end
    rescue StandardError => e
      # Lineage is a record ABOUT the delivery, never a precondition of it. A
      # failure here — a racing duplicate, a session destroyed mid-call — must not
      # turn a successful interrupt into an error the caller sees.
      Rails.logger.warn "[Sessions::RecordUncleEdge] Could not record #{@acting_session_id.inspect} → #{junior.id}: #{e.class}: #{e.message}"
      skip(:error)
    end

    private

    attr_reader :junior, :source

    # Every message, where the edge below is written once per pair at most (SessionHandoff). In its own
    # savepoint, for the reason the edge has one.
    def record_handoff
      return if uncle.nil? || uncle.id == junior.id

      ActiveRecord::Base.transaction(requires_new: true) { SessionHandoff.create!(session_id: junior.id, from_session_id: uncle.id) }
    rescue StandardError => e
      Rails.logger.warn "[Sessions::RecordUncleEdge] Could not record the handoff ##{@acting_session_id} → ##{junior.id}: #{e.class}: #{e.message}"
    end

    # The declared actor, or nil. A blank, unparseable, or unknown id is "no
    # actor" rather than an error — see the class comment.
    def uncle
      return @uncle if defined?(@uncle)

      # `Session.locate` carries the digits-only guard this rule depends on — a
      # malformed declaration must record nothing rather than attribute the edge
      # to an arbitrary other session — and accepts a slug too, so
      # `acting_session_id` reads the same identifiers as every other session
      # parameter.
      @uncle = Session.locate(@acting_session_id)
    end

    # Can the actor already reach the junior going down? True when the actor is
    # the junior's spawn ancestor or already carries an uncle edge to it.
    def senior_already?
      reachable_downward?(from: uncle.id, target: junior.id)
    end

    # The mirror question: is the actor currently BELOW the junior? Answering it
    # after the direct-uncle-edge check means this only catches the spawn-edge and
    # multi-hop cases, both of which decline rather than invert.
    def junior_of_actor?
      reachable_downward?(from: junior.id, target: uncle.id)
    end

    # Breadth-first over BOTH edge kinds, from `from` toward `target`, to
    # exhaustion or MAX_SEARCH_NODES, whichever comes first. Cycle-safe via
    # `seen` even though the invariant says there are none — the guard is what
    # makes that safe to assume.
    def reachable_downward?(from:, target:)
      seen = Set.new([ from ])
      frontier = [ from ]

      while frontier.any? && seen.size < MAX_SEARCH_NODES
        next_ids = SessionHierarchy.child_ids_of(frontier) - seen.to_a
        return false if next_ids.empty?
        return true if next_ids.include?(target)

        seen.merge(next_ids)
        frontier = next_ids
      end

      false
    end

    # Removing the direct edge is not by itself enough to make the reverse safe:
    # the actor may ALSO be reachable from the junior by a longer uncle path
    # (junior → X → actor), in which case writing actor → junior closes a cycle
    # through X. So the seniority is re-checked after the delete, inside the
    # transaction, and the whole inversion is rolled back if it survives.
    # Cheaper than proving the general case and exact for the graph as it stands.
    def invert(existing)
      link = nil
      # Its own savepoint: `ActiveRecord::Rollback` in a nested transaction
      # without one is swallowed and rolls back nothing, which would leave the
      # destroyed edge gone when this runs inside a caller's transaction.
      inverted = ActiveRecord::Base.transaction(requires_new: true) do
        existing.destroy!

        if junior_of_actor?
          raise ActiveRecord::Rollback
        end

        link = SessionUncleLink.create!(session_id: junior.id, uncle_session_id: uncle.id, source: source)
        true
      end

      unless inverted
        Rails.logger.info "[Sessions::RecordUncleEdge] Refused to invert ##{junior.id} → ##{uncle.id}: " \
                          "##{uncle.id} stays senior to ##{junior.id} by another path, so the reverse would close a cycle"
        return skip(:would_create_cycle)
      end

      # Phrased with both ids and no "this session": the same line is written to
      # both logs, so a reader must be able to tell which end they are looking at.
      log("Seniority inverted: ##{junior.id} was senior to ##{uncle.id}, which has now queued or interrupted it, " \
          "so the uncle edge ##{junior.id} → ##{uncle.id} was replaced by ##{uncle.id} → ##{junior.id} (#{source})")
      Outcome.new(action: :inverted, link: link)
    end

    def create_edge
      link = SessionUncleLink.create!(session_id: junior.id, uncle_session_id: uncle.id, source: source)
      log("Uncle edge recorded: session ##{uncle.id} queued or interrupted session ##{junior.id}, " \
          "so ##{uncle.id} is now linked as an additional senior of ##{junior.id} (#{source})")
      Outcome.new(action: :created, link: link)
    end

    # A lineage edge changes whose human messages BOTH sessions' prompts carry,
    # so it is written into both logs rather than inferred from the graph.
    #
    # Both ends, not just the junior, because the interesting abuse is a session
    # calling follow_up on ITSELF while naming some unrelated session as the
    # actor: that grafts the unrelated hierarchy into its own scope without ever
    # touching it. Logging only the junior would put the sole record of that in
    # the grafting session's own log, leaving the hierarchy it reached into with
    # no trace at all.
    def log(content)
      [ junior, uncle ].each do |session|
        session.logs.create!(content: content, level: "info")
      rescue StandardError => e
        Rails.logger.warn "[Sessions::RecordUncleEdge] Could not log edge for session #{session.id}: #{e.message}"
      end
    end

    def skip(reason)
      Outcome.new(action: reason, link: nil)
    end
  end
end
