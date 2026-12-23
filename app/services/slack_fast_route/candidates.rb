# frozen_string_literal: true

module SlackFastRoute
  # The sessions a thread reply may be delivered to, with what the fast model reads about each.
  #
  # A candidate is a live session (`accepts_follow_up?`), or a worker that finished in the last few days,
  # that names the thread in its metadata and has a Slack server attached. A finished worker is offered
  # because it is where most replies belong: workers archive when they are done, and the router reopens
  # the one a reply continues. Leaving it out would make the model choose between the wrong sessions.
  # The fast route never reopens it (SlackFastRoute), so choosing one leaves the message to the router. Routers record the thread on every child they start off Slack
  # (`slack_channel_id` and `slack_thread_ts` in custom_metadata, sometimes the thread's URL), and a
  # router a Slack fire started carries it in its system metadata — the same keys the router's own
  # "search 0" finds a thread's owner by. The Slack-server rule is what keeps delivery to sessions
  # that can answer in the thread themselves.
  #
  # Nothing here is gathered at message time beyond a few indexed reads. The context is what Zimmer
  # already keeps on every session as it works: the title, the status summary written when it came
  # to rest, the last prompt it was given, and the last human message recorded against it.
  class Candidates
    # More than this in one thread is rare, and the prompt stays short.
    LIMIT = 8

    LIVE_STATUSES = %i[running waiting needs_input].freeze

    # How far back a finished worker is still offered: a choice, not a limit on reopening one.
    FINISHED_WITHIN = 4.days
    FINISHED_LIMIT = 3
    # In SQL, because every reply leaves an archived router behind and enough of them would use up the
    # LIMIT. The same reading of a root's name as SlackFastRoute.router_root?.
    NOT_A_ROUTER = "regexp_replace(COALESCE(sessions.metadata ->> 'agent_root_key', ''), '^.*/', '') NOT IN (:routers)"

    SUMMARY_EXCERPT = 600
    PROMPT_EXCERPT = 600
    HUMAN_EXCERPT = 300

    Candidate = Data.define(:session, :role, :summary, :last_prompt, :last_human_message, :last_human_channel, :finished) do
      def id = session.id
      def finished? = finished

      # What may go to a provider approved for Slack text and session summaries only. A prompt can
      # carry a trigger's instructions, and a message typed elsewhere is not Slack text.
      def slack_text_only
        with(last_prompt: nil, last_human_message: (last_human_message if last_human_channel == HumanMessage::SLACK))
      end
    end

    # @param message [SlackFastRoute::Message]
    # @param exclude_ids [Array<Integer>] sessions not to offer (the router this fire started)
    # @param as_of [Time] when the message arrived. A shadow decision is made afterwards, when the router
    #   may already have reopened the session the reply continues, so finished means finished then.
    # @return [Array<Candidate>] live ones oldest first, then finished ones newest first
    def self.for(message, exclude_ids: [], as_of: Time.current)
      new(message, exclude_ids, as_of).candidates
    end

    def initialize(message, exclude_ids, as_of)
      @message = message
      @as_of = as_of
      @exclude_ids = Array(exclude_ids).compact
    end

    def candidates
      return [] unless @message.thread_reply?

      sessions = thread_sessions
      return [] if sessions.empty?

      humans = latest_human_messages(sessions.map(&:id))
      sessions.map do |session|
        Candidate.new(
          session: session,
          role: router?(session) ? "router" : "worker",
          summary: session.status_summary&.summary.to_s.squish.truncate(SUMMARY_EXCERPT),
          last_prompt: session.prompt.to_s.squish.truncate(PROMPT_EXCERPT),
          last_human_message: humans[session.id]&.content.to_s.squish.truncate(HUMAN_EXCERPT),
          last_human_channel: humans[session.id]&.channel,
          finished: finished_then?(session)
        )
      end
    end

    private

    # Sessions whose metadata names this thread, live ones first. The SQL narrows by the thread's seconds prefix
    # and the channel, which every recorded form of a thread contains (the dotted ts, the root URL,
    # a reply URL); the Ruby check then requires the thread itself, dotted or as it appears in a
    # permalink, so that a number that merely shares the prefix does not count.
    def thread_sessions
      prefix = @message.thread_ts.split(".").first
      return [] if prefix.blank?

      named = Session.where.not(id: @exclude_ids)
        .where(
          "(metadata::text ILIKE :prefix OR custom_metadata::text ILIKE :prefix) AND " \
          "(metadata::text ILIKE :channel OR custom_metadata::text ILIKE :channel)",
          prefix: "%#{Session.sanitize_sql_like(prefix)}%",
          channel: "%#{Session.sanitize_sql_like(@message.channel_id)}%"
        )
        .includes(:status_summary)
      live = named.where(status: LIVE_STATUSES).order(:id).limit(LIMIT * 3)
        .select { |session| names_thread?(session) && slack_capable?(session) }
      finished = named.where(status: :archived, archived_at: FINISHED_WITHIN.ago..).where(NOT_A_ROUTER, routers: SlackFastRoute.router_roots).order(archived_at: :desc).limit(LIMIT * 3)
        .select { |session| names_thread?(session) && slack_capable?(session) }

      without_passing_routers(live).first(LIMIT) + finished.first(FINISHED_LIMIT)
    end

    # Archived since the message arrived is a session that was live for it; reopened since is one that
    # had finished.
    def finished_then?(session)
      return session.archived_at.nil? || session.archived_at <= @as_of if session.archived?

      reopened = Time.zone.parse(session.metadata.to_h["unarchived_at"].to_s) rescue nil
      reopened.present? && reopened > @as_of
    end

    def router?(session)
      SlackFastRoute.router_root?(session.metadata.to_h["agent_root_key"])
    end

    # Every Slack fire starts a router stamped with the thread, so a busy thread has several live
    # routers: the one that owns it, and the ones later replies started, which hand their message on
    # (or check a fast-route choice) and archive. Only the owner is a place to send a message, even when
    # a passing router is the only one live. The owner is the router the thread's root message started,
    # or failing that the oldest one that started a session in the thread.
    def without_passing_routers(sessions)
      routers = sessions.select { |session| router?(session) }
      return sessions if routers.empty?

      owner = routers.find { |session| session.metadata.to_h[SlackOutageMarker::TS_KEY] == @message.thread_ts } ||
              routers.sort_by(&:id).find { |session| started_a_session_here?(session) }
      sessions - (routers - [ owner ])
    end

    def started_a_session_here?(router)
      Session.where(parent_session_id: router.id).order(id: :desc).limit(LIMIT * 3).any? { |child| names_thread?(child) }
    end

    def names_thread?(session)
      text = "#{session.metadata.to_json} #{session.custom_metadata.to_json}"
      text.include?(@message.channel_id) &&
        (text.include?(@message.thread_ts) || text.include?("p#{@message.thread_ts.delete('.')}"))
    end

    # A session that can post in Slack: one of its MCP servers is a Slack server.
    def slack_capable?(session)
      Array(session.mcp_servers).any? { |server| server.to_s.include?("slack") }
    end

    def latest_human_messages(session_ids)
      HumanMessage.where(session_id: session_ids)
        .order(:session_id, occurred_at: :desc, id: :desc)
        .select("DISTINCT ON (session_id) session_id, content, channel")
        .index_by(&:session_id)
    end
  end
end
