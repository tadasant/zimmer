# frozen_string_literal: true

module Mcp
  module Tools
    # The dashboard's Your board, as an agent reads it.
    #
    # Mirrors SessionsController#index on Your board (`view=board_v2`): the same
    # filters, the same grouping and order (Sessions::BoardV2 — Uncategorized,
    # then each category on the board, most recently changed first in each), and
    # the per-row facts a decision turns on — title, status, category, agent
    # root, the generated status blurb, and the PR with its lifecycle state and
    # CI colour. Live Mode reads it to tell the person what needs them.
    #
    # `quick_search_sessions` is NOT this tool. It answers "which sessions exist
    # and how are they scheduled"; three of the four facts a decision on this board
    # turns on — the root, the blurb and the PR — are not on its rows at all, and
    # getting them meant a `get_session` per row.
    class GetUserView < Tool
      # Enough of the blurb to tell what a session is waiting on, short enough
      # that a full page of rows fits in one tool result. Overridable per call.
      DEFAULT_SUMMARY_CHARS = 280
      MAX_SUMMARY_CHARS = 1000

      # Titles are free text and occasionally enormous.
      MAX_TITLE_CHARS = 140

      DEFAULT_PER_PAGE = 50
      MAX_PER_PAGE = 200

      # The same cap the view renders under, so a caller that pages to the end has
      # seen exactly the board.
      MAX_ROWS = SessionsController::BOARD_LIMIT

      # How many dropped rows the carplay_fit line reads to say what kind they were.
      DROPPED_KINDS_SAMPLE = 500

      # `board` is the order Your board is drawn in (Sessions::BoardV2).
      # `last_changed` and `last_touched` are the dashboard's Last Changed and
      # Last Touched flat views — Session::LAST_CHANGED_ORDER and
      # Session::LAST_TOUCHED_ORDER, the same SQL the web and
      # `GET /api/v1/sessions?view=…` use, with the API's `id desc` tie-break.
      ORDER_BOARD = "board"
      ORDER_LAST_CHANGED = SessionsController::VIEW_MODE_LAST_CHANGED
      ORDER_LAST_TOUCHED = SessionsController::VIEW_MODE_LAST_TOUCHED
      FLAT_ORDERS = {
        ORDER_LAST_CHANGED => Session::LAST_CHANGED_ORDER,
        ORDER_LAST_TOUCHED => Session::LAST_TOUCHED_ORDER
      }.freeze
      ORDERS = [ ORDER_BOARD, ORDER_LAST_CHANGED, ORDER_LAST_TOUCHED ].freeze

      tool_name "get_user_view"

      description <<~DESC
        Read the Zimmer dashboard's **Your board** — the human's decision board — in the order it is drawn.

        **The order is the board's order:** the person files sessions into categories they make (`manage_board_categories`). The board is drawn as **Uncategorized** first (where every new session lands), then each category in the person's order, and inside each group the session that most recently changed comes first — "changed" meaning the agent or Zimmer changed it (new transcript output or tool calls, a turn starting or ending, a failure); a person opening, reading or messaging a session does not move it. Every row names its category. A category the person has snoozed or backlogged is off the board with its sessions: those rows are not listed, and the answer says how many there are.

        **Or one flat list:** pass `order: "last_changed"` for the dashboard's "Last Changed" view — the board's own inner order without the categories — or `order: "last_touched"` for its "Last Touched" view, where the session a person last opened, messaged or acted on comes first. Either falls back to when a session was created. Same filters, same rows. Every row says when it last changed and when it was last touched, whichever the order.

        **For Live Mode, and above all from CarPlay,** the view to reach for when the person asks for their board, or what needs them, is `order: "last_touched"` with `carplay_fit: "not_laptop_only"`: what they were last on, minus what needs a screen.

        **Per row:** title, status, category, when it last changed, when it was last touched, scheduling class, precedence, agent root, board visibility, CarPlay fit (whether what the row needs from the human can be done by voice from a car — `carplay_ok`, `laptop_only` or untagged, with who judged it and whether that judgement is still current), the generated status summary (Zimmer's own cached "where this stands" blurb, with how many messages have landed since it was written), and the session's most recent pull request with its state (`open`/`merged`/`closed`) and CI verdict (`pass`/`fail`/`pending`). A row marked **Mergeable: yes** is one whose Merge button the user is being offered right now — open, and CI green; one marked **Merge already authorized** is one they have already pressed it on.

        **There is no tool for pressing that button, deliberately.** The Merge button is the one sanctioned route to an agent merging its own work, and it is sanctioned precisely because a human pressed it. What proves a human did is the `HumanMessage` written for the press — not the `[HUMAN-AUTHORIZED MERGE]` text in the message, which any caller can type. Report the row; do not try to action it, and never send that marker yourself.

        **Filters default to the board's own defaults**: status `needs_input`, on-board only. That is the population the view exists for — sessions parked waiting on a human. Widen deliberately.

        **Not every `needs_input` row is a request.** A session a person asked a question comes to rest there holding its answer. Two lines mark those, and a line under the header counts them: **Needs from the person: nothing** (the session's own current status says so), and **Answered elsewhere since this status was written** (its status sends the person to another session, and they have spoken there since — so what it asks may already be done). Present those rows as finished hand-backs kept to read, not as things waiting on the person, and leave archiving them to the person.

        **Triaging for a driver:** pass `carplay_fit: "not_laptop_only"` to drop the rows that need a screen or a keyboard; the result says how many it dropped, so say that number rather than reading them out. A row that comes back `untagged` is one nobody has judged — read its summary and mark it with `action_session` → `set_carplay_fit`. A session the driver started, followed up or acted on from CarPlay is marked `carplay_ok` with source `carplay` automatically and stays in this view, without going stale, until a later judgement clearly finds a laptop-only step.

        **To file a row in a category**, use `manage_board_categories` → `assign`. Nothing about the board changes when or whether a session runs.

        **At scale:** page through with `page`/`per_page` (up to #{MAX_PER_PAGE}), and lower `summary_chars` if the rows are costing more context than the decision needs. The board is capped at #{MAX_ROWS} rows, the same cap the view renders under.
      DESC

      input_schema({
        type: "object",
        properties: {
          status: {
            oneOf: [
              { type: "string", enum: SessionsController::STATUS_FILTER_OPTIONS },
              { type: "array", items: { type: "string", enum: SessionsController::STATUS_FILTER_OPTIONS } }
            ],
            description: 'Statuses to include, one or several. Defaults to ["needs_input"], which is what the board opens on — the sessions actually waiting on a human. Pass an empty array for every status.'
          },
          priority_class: {
            type: "string",
            enum: SessionGenesis::CLASSES,
            description: "Narrow to one scheduling class. Omit for both, which is how the view is drawn."
          },
          agent_root: {
            type: "string",
            description: "Narrow to one agent root, by its catalog name."
          },
          visibility: {
            type: "string",
            enum: SessionVisibility::FILTER_OPTIONS,
            description: '"on_board" (default) hides the rows the user has snoozed, hidden or backlogged — that is the board as drawn. "off_board" is only the snoozed and hidden ones; "backlogged" is only the backlog (sessions parked as low priority, with no end time); "all" is every row. Presentation only: a snoozed or backlogged session runs exactly when it otherwise would.'
          },
          order: {
            type: "string",
            enum: ORDERS,
            description: '"board" (default) is Your board as drawn: Uncategorized, then each category on the board, most recently changed first inside each; rows in a snoozed or backlogged category are counted, not listed. "last_changed" is the dashboard\'s Last Changed view: the session the agent or Zimmer most recently changed first, one flat list. "last_touched" is the dashboard\'s Sort By Last Touched view: the session a person last opened, messaged or acted on first, falling back to when it was created. With carplay_fit "not_laptop_only" it is the Live Mode default.'
          },
          carplay_fit: {
            type: "string",
            enum: SessionCarplayFit::FILTER_OPTIONS,
            description: 'Narrow by CARPLAY FIT — whether what a row needs from the human can be done by voice from a car. Omit for the board as drawn. "not_laptop_only" is the driving default: rows marked carplay_ok plus rows nobody has judged yet. "carplay_ok", "laptop_only" and "untagged" are the single buckets; a mark gone stale because the session moved counts as untagged, except a `carplay` mark (the session was engaged from CarPlay), which holds until demoted. The order is unchanged — this only decides which rows are listed.'
          },
          summary_chars: {
            type: "number",
            minimum: 0,
            maximum: MAX_SUMMARY_CHARS,
            description: "How much of each generated status summary to include. Default #{DEFAULT_SUMMARY_CHARS}; 0 omits the blurb entirely, which roughly halves a row when you are ranking a large board."
          },
          page: { type: "number", minimum: 1, description: "Page number. Default: 1" },
          per_page: {
            type: "number",
            minimum: 1,
            maximum: MAX_PER_PAGE,
            description: "Rows per page (1-#{MAX_PER_PAGE}). Default: #{DEFAULT_PER_PAGE}."
          }
        },
        required: []
      })

      def call(args)
        order = requested_order(args)
        rows, capped, tucked = ordered_rows(filtered_scope(args), order)

        page, per_page = pagination(args)
        total_pages = [ (rows.size.to_f / per_page).ceil, 1 ].max
        window = rows[(page - 1) * per_page, per_page] || []

        if rows.empty?
          # A filter that hid every row has not found an empty board, and must not
          # say it has: the rows it dropped are the whole answer. A filter that
          # dropped nothing has, and says so plainly.
          dropped = carplay_dropped(args)
          if dropped.nil? || dropped.count(:all).zero?
            # Rows filed in a snoozed or backlogged category are off the board,
            # not absent; an empty board that holds them says where they are.
            return [ "Nothing is on the board.", tucked_line(tucked) ].join("\n\n") if tucked.any?

            return "No sessions match these filters — the board is empty."
          end

          return "No row passes the carplay_fit filter, but the board is NOT empty.\n\n#{carplay_hidden_line(args, dropped)}"
        end

        summary_chars = summary_chars(args)
        overrides = AppSetting.current.genesis_class_overrides || {}
        categories = BoardCategory.where(id: window.filter_map(&:board_category_id).uniq).index_by(&:id)
        archived_mentions = summary_chars.positive? ? SessionStatusSummary.archived_mentions(window.map(&:status_summary)) : {}
        answered_since = summary_chars.positive? ? Sessions::SummaryPointers.for(window) : {}

        lines = [
          "## Your board (the dashboard's decision board)",
          "",
          "#{rows.size} row(s)#{capped ? " — capped at #{MAX_ROWS}, narrow the filters to see the rest" : ''}, page #{page} of #{total_pages}.",
          order_line(order),
          tucked_line(tucked),
          carplay_hidden_line(args),
          hand_back_line(window, answered_since),
          ""
        ].compact

        window.each_with_index do |session, index|
          lines << format_row(session, position: (page - 1) * per_page + index + 1,
                                       summary_chars: summary_chars, overrides: overrides, categories: categories,
                                       archived_mentions: archived_mentions, answered_since: answered_since[session.id])
          lines << ""
        end

        if page < total_pages
          lines << "---"
          lines << "*More rows. Use page=#{page + 1}.*"
        else
          lines << "---"
          lines << footer(order)
        end

        lines.join("\n")
      end

      private

      def requested_order(args)
        ORDERS.include?(args["order"].to_s) ? args["order"].to_s : ORDER_BOARD
      end

      # @return [Array(Array<Session>, Boolean, Array<Sessions::BoardV2::TuckedSection>)]
      #   the rows in order, whether the cap cut any off, and — for the board
      #   order — the snoozed and backlogged categories whose rows are not listed
      def ordered_rows(scope, order)
        if (flat_order = FLAT_ORDERS[order])
          # One more than the cap, so "capped" is only claimed when a row was
          # actually cut off. id desc breaks ties the way
          # GET /api/v1/sessions?view=last_changed / last_touched does.
          fetched = scope.reorder(flat_order).order(id: :desc).limit(MAX_ROWS + 1).to_a
          return [ fetched.first(MAX_ROWS), fetched.size > MAX_ROWS, [] ]
        end

        # Sessions::BoardV2 applies its own select and caps itself; the status
        # summaries are loaded for the rows it returns.
        board = Sessions::BoardV2.build(scope: scope.unscope(:select, :includes), limit: MAX_ROWS)
        rows = board.uncategorized + board.sections.flat_map(&:sessions)
        ActiveRecord::Associations::Preloader.new(records: rows, associations: :status_summary).call
        [ rows, board.truncated, board.tucked.select { |tucked| tucked.count.positive? } ]
      end

      # The last line of a read that reached the end of its rows.
      def footer(order)
        if FLAT_ORDERS.key?(order)
          "*That is every matching row. This is not the board's order, which groups the rows by category.*"
        else
          "*That is the whole board.*"
        end
      end

      # So a read of the board cannot pass for every session the filters match:
      # the rows filed in a snoozed or backlogged category are off the board, and
      # this says where they are. Nil when there are none.
      def tucked_line(tucked)
        return nil if tucked.empty?

        parts = tucked.map do |section|
          category = section.category
          # A snooze with no end time (a row written before it was required) is
          # off the board too, and must not take the whole read down.
          state =
            if category.backlogged? then "backlogged"
            elsif category.snoozed_until then "snoozed until #{category.snoozed_until.utc.iso8601}"
            else "snoozed with no end time"
            end
          "#{category.name} (#{state}): #{section.count}"
        end
        "Not listed — in categories the person has taken off the board: #{parts.join('; ')}."
      end

      # So a filtered read cannot pass for the whole board: how many rows the
      # carplay_fit filter dropped, and what kind they were, in one line. A driver
      # can be told what was left for the laptop without the rows being read out.
      # Counted against every other filter, uncapped. Nil when no carplay_fit
      # filter was asked for.
      #
      # The count alone was not enough. In one Live Mode conversation
      # `not_laptop_only` hid 9 of the 12 waiting rows and the assistant reported
      # the 3 it had as the board; "9 laptop-only (4 a credential, …)" says what
      # kind of thing is waiting, which is what the person decides on.
      def carplay_hidden_line(args, dropped = carplay_dropped(args))
        return nil if dropped.nil?

        filter = args["carplay_fit"]
        total = dropped.count(:all)
        return "The carplay_fit filter (#{filter}) left out no rows: this is every row that matches the other filters." if total.zero?

        # The kinds are read off at most DROPPED_KINDS_SAMPLE rows, so a filter
        # over every status cannot load the whole table; the count is exact.
        sample = dropped
          .reselect(:id, :carplay_fit, :carplay_fit_reason, :carplay_fit_source, :carplay_fit_line_count, :transcript_line_count)
          .limit(DROPPED_KINDS_SAMPLE).to_a
        of = sample.size < total ? " (kinds from #{sample.size} of them)" : ""
        "The carplay_fit filter (#{filter}) left out #{total} row(s) that match the other filters#{of}: " \
          "#{dropped_kinds(sample)}. This is not the whole board; say how many were left out and what kind."
      end

      # The rows the carplay_fit filter dropped, as a relation, or nil when no
      # carplay_fit filter was asked for.
      def carplay_dropped(args)
        return nil if args["carplay_fit"].blank?

        kept = filtered_scope(args).unscope(:includes).reselect(:id)
        filtered_scope(args.except("carplay_fit")).unscope(:includes).where.not(id: kept).reorder(nil)
      end

      # "7 laptop-only (4 a credential, 2 manual steps, 1 no reason given), 2 untagged"
      def dropped_kinds(sessions)
        sessions.group_by(&:effective_carplay_fit).sort_by { |fit, group| [ -group.size, fit.to_s ] }.map do |fit, group|
          label = fit.nil? ? "untagged" : SessionCarplayFit::LABELS.fetch(fit, fit).downcase.tr(" ", "-")
          next "#{group.size} #{label}" if fit.nil?

          # Most common first; a mark with no reason after the named ones.
          reasons = group.group_by(&:carplay_fit_reason).sort_by { |reason, members| [ -members.size, reason.nil? ? 1 : 0, reason.to_s ] }
            .map { |reason, members| "#{members.size} #{reason ? SessionCarplayFit::REASON_LABELS.fetch(reason, reason) : 'no reason given'}" }
          "#{group.size} #{label} (#{reasons.join(', ')})"
        end.join(", ")
      end

      def order_line(order)
        case order
        when ORDER_LAST_TOUCHED
          "Ordered by last touched, most recent first — the dashboard's Sort By Last Touched view, not the board's order."
        when ORDER_LAST_CHANGED
          "Ordered by last changed, most recent first — the dashboard's Last Changed view, not the board's order."
        else
          "Ordered top to bottom exactly as the human sees it: Uncategorized, then each category in the person's order, most recently changed first inside each."
        end
      end

      def filtered_scope(args)
        # `transcript` is a legacy JSON column still on `sessions`, and this reads up
        # to MAX_ROWS rows before it pages — the same reason the web view drops it.
        scope = Session.excluding_status_summary_forks
          .select(Session.column_names - [ "transcript" ])
          .includes(:status_summary)

        statuses = requested_statuses(args)
        scope = scope.where(status: statuses) if statuses.any?

        scope = scope.priority_classified(args["priority_class"]) if args["priority_class"].present?

        if args["agent_root"].present?
          scope = scope.where("sessions.metadata->>'agent_root_key' = ?", args["agent_root"].to_s)
        end

        scope = scope.board_visibility_filter(args["visibility"])

        # The driver's axis. Only narrows when asked, and never reorders: a
        # laptop-only row keeps its place for the laptop.
        scope = scope.carplay_fit_filter(args["carplay_fit"]) if args["carplay_fit"].present?
        scope
      end

      # An ABSENT status filter defaults to the board's own default; an explicitly
      # empty array means "every status". Those are different requests and the
      # difference is `key?`, exactly as the dashboard's own Filters form treats it.
      def requested_statuses(args)
        return SessionsController::DEFAULT_STATUS_FILTER unless args.key?("status")

        Array(args["status"]).map(&:to_s) & SessionsController::STATUS_FILTER_OPTIONS
      end

      def pagination(args)
        page = [ args["page"].to_i, 1 ].max
        per_page = args["per_page"].to_i
        per_page = DEFAULT_PER_PAGE if per_page <= 0
        [ page, per_page.clamp(1, MAX_PER_PAGE) ]
      end

      def summary_chars(args)
        return DEFAULT_SUMMARY_CHARS unless args.key?("summary_chars")

        args["summary_chars"].to_i.clamp(0, MAX_SUMMARY_CHARS)
      end

      # So a row that is a finished hand-back cannot pass for a request. A router
      # a person asked a question comes to rest in `needs_input` holding its
      # answer, and the board's default (`needs_input`) is described as "waiting
      # on a human"; without this line a reader presents every such row as
      # something the person has to do. Counts distinct rows on this page, then
      # what marked them. Nil when none.
      def hand_back_line(window, answered_since)
        nothing = window.select { |session| nothing_needed?(session) }.map(&:id)
        answered = answered_since.keys
        total = (nothing | answered).size
        return nil if total.zero?

        why = []
        why << "#{nothing.size} #{nothing.size == 1 ? 'says' : 'say'} nothing is needed from the person" if nothing.any?
        why << "#{answered.size} #{answered.size == 1 ? 'sends' : 'send'} the person to a session they have spoken in since the status was written" if answered.any?
        "Not every row here is a request: #{total} of the rows on this page #{total == 1 ? 'is a finished hand-back' : 'are finished hand-backs'} " \
          "(#{why.join('; ')}; each is marked on its row). Present those as finished and kept for the person to read, " \
          "not as waiting on them; whether to archive one is the person's call."
      end

      # The session's own judgement that nothing is needed from a human, written
      # against its latest transcript line. Counted by line even for a CarPlay
      # mark, which otherwise never goes stale and copies the reason it replaced:
      # a finished router followed up from the car is working on a new ask.
      def nothing_needed?(session)
        session.carplay_fit_reason == SessionCarplayFit::REASON_NOTHING_NEEDED &&
          !session.carplay_fit_line_count.nil? &&
          session.carplay_fit_line_count >= session.transcript_line_count.to_i
      end

      # "#31506 (at 2026-12-04T01:48:01Z)"
      def answered_since_line(targets)
        facts = targets.map { |target| "##{target.session_id} (at #{target.replied_at.utc.iso8601})" }
        "- **Answered elsewhere since this status was written:** it sends the person to #{facts.join(', ')}, " \
          "and they have spoken there since. What it asks of them may already be done: read that session " \
          "before presenting this row as waiting on them."
      end

      def format_row(session, position:, summary_chars:, overrides:, categories:, archived_mentions: {}, answered_since: nil)
        pr = Sessions::PrSummary.for(session)

        lines = [
          "### #{position}. #{truncate(session.title.presence || 'Untitled session', MAX_TITLE_CHARS)} (ID: #{session.id})",
          "",
          "- **Status:** #{session.status}",
          "- **Category:** #{categories[session.board_category_id]&.name || 'Uncategorized'}",
          "- **Last changed:** #{last_changed(session)}",
          "- **Last touched:** #{last_touched(session)}",
          "- **Class:** #{session.priority_class(overrides)} (genesis: #{session.genesis_key}), precedence #{session.precedence}",
          "- **Agent root:** #{session.agent_root_key.presence || '(none)'}"
        ]

        if (tucked = session.visibility_summary)
          lines << "- **Visibility:** #{tucked} — presentation only; it does not affect scheduling."
        end

        if session.needs_input?
          session.elicitations.awaiting_answer.order(:created_at).each do |elicitation|
            lines << "- **Waiting on an answer:** #{elicitation.asking_line}"
          end
        end

        lines << "- **CarPlay fit:** #{session.carplay_fit_summary || 'untagged'}"
        if nothing_needed?(session)
          lines << "- **Needs from the person:** nothing — Zimmer's own current read of this session. " \
                   "It is a finished hand-back kept for them to read, not a request."
        end

        if pr.any?
          detail = [ "state #{pr.status || 'unknown'}" ]
          detail << "CI #{pr.ci_status}" if pr.ci_status.present?
          detail << "#{pr.count} PRs on this session, newest shown" if pr.count > 1
          lines << "- **PR:** #{pr.url} (#{detail.join(', ')})"
          lines << "- **Mergeable:** #{pr.mergeable? ? 'yes — the user is being offered a Merge button for this row' : "no — #{pr.merge_blocked_reason}"}"

          # Reported because a row the human has ALREADY actioned is not a
          # decision still waiting on them; without it, a reader would keep
          # presenting an authorized merge as outstanding.
          if (authorized = Sessions::AuthorizeMerge.authorized_at(session, pr.url))
            lines << "- **Merge already authorized** at #{authorized} — the human has pressed Merge on this " \
                     "row and the session has been told to merge. Nothing is waiting on them here."
          end
        else
          lines << "- **PR:** none recorded"
        end

        if summary_chars.positive?
          summary = session.status_summary
          if summary&.summary.present?
            behind = summary.messages_since(session.transcript_line_count)
            freshness = behind.zero? ? "current" : "#{behind} message(s) since it was written"
            lines << "- **Generated status** (#{freshness}): #{truncate(summary.summary, summary_chars)}"
            # Freshness counts only this session's own transcript; a session the
            # blurb asks about can end without this one moving at all.
            if (ended = SessionStatusSummary.archived_mentions_line(archived_mentions[summary.id]))
              lines << "- **Named sessions archived:** #{ended}"
            end
          else
            lines << "- **Generated status:** none yet"
          end
        end
        lines << answered_since_line(answered_since) if answered_since.present?

        lines.join("\n")
      end

      # The ISO time keeps the order checkable; the relative part is what a voice
      # reply says out loud.
      def last_touched(session)
        at = session.last_user_activity_at

        # The accessor falls back to created_at when nothing usable was recorded.
        touched = at == session.created_at ? " (never touched — this is when it was created)" : ""
        "#{at.utc.iso8601} (#{ActionController::Base.helpers.time_ago_in_words(at)} ago)#{touched}"
      end

      # When the agent or Zimmer last changed the session (Session#last_changed_at).
      def last_changed(session)
        at = session.last_changed_at
        "#{at.utc.iso8601} (#{ActionController::Base.helpers.time_ago_in_words(at)} ago)"
      end

      def truncate(text, limit)
        # Newlines would break the one-line-per-fact shape of the row.
        flat = text.to_s.gsub(/\s+/, " ").strip
        flat.length <= limit ? flat : "#{flat[0, limit]}…"
      end
    end
  end
end
