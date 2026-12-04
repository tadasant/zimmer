# frozen_string_literal: true

# A Live Mode conversation: one continuous thread with a fast OpenAI model whose
# system prompt is the `live-mode` agent root's AGENTS.md, which answers quick
# things itself and hands anything slow to Zimmer's own MCP surface. `mode` is
# how it runs right now, typed or spoken; it switches mid-thread (switch_mode!)
# and the thread carries both.
#
# Not a Session. A Session is an agent process — spawned, heartbeated, swept when
# its start stalls, reaped with its clone — and a live conversation has no
# process: the model runs at OpenAI, a text turn is one job, a voice call is the
# browser's or the phone's. What it shares with sessions is what it delegates to
# them. See docs/sessions/live.md.
#
# Lifecycle: preparing (AGENTS.md being fetched) → active → ended, or failed
# when it could not be prepared. At most one open conversation at a time. Beside
# them, at most one `standby`: kept ready for the next New, on no list and not
# open until it is taken (LiveConversations::Standby, #start_from_standby!). An
# ended conversation can come back (reopen!, through LiveConversations::Switch):
# the same row, so its id, its thread and the sessions it touched all survive.
class LiveConversation < ApplicationRecord
  include BroadcastsThroughService

  PREPARING = "preparing"
  ACTIVE = "active"
  ENDED = "ended"
  FAILED = "failed"
  STANDBY = "standby"
  STATUSES = [ STANDBY, PREPARING, ACTIVE, ENDED, FAILED ].freeze
  OPEN_STATUSES = [ PREPARING, ACTIVE ].freeze

  # A text turn whose job died mid-flight must not leave the thread locked
  # forever; after this long a new message may take over. A live reply renews
  # the claim before every request and tool call (TextReply#heartbeat!), each
  # bounded by a timeout of 90 seconds or less, so only a dead job goes stale.
  RESPONDING_STALE_AFTER = 5.minutes

  has_many :turns, -> { order(:id) }, class_name: "LiveConversationTurn", dependent: :delete_all, inverse_of: :live_conversation
  # The assistant's notes for this conversation (LiveConversations::Scratchpad).
  has_many :scratchpad_entries, -> { order(:id) }, class_name: "LiveScratchpadEntry", dependent: :delete_all, inverse_of: :live_conversation

  # What came back from work it started, and the sessions it hears from.
  has_many :background_results, class_name: "LiveBackgroundResult", dependent: :delete_all, inverse_of: :live_conversation
  has_many :event_subscriptions_held, as: :subscriber, class_name: "SessionEventSubscription", dependent: :delete_all

  validates :mode, inclusion: { in: ->(_) { LiveConversations.mode_keys } }
  validates :status, inclusion: { in: STATUSES }
  validates :agent_root, :model, presence: true
  validate :mcp_servers_is_a_list_of_names
  validate :mode_instructions_is_a_map_of_modes

  scope :unfinished, -> { where(status: OPEN_STATUSES) }
  # Every list of conversations. The one kept in standby is on none of them.
  scope :recent_first, -> { where.not(status: STANDBY).order(updated_at: :desc, id: :desc) }
  # What Switch can move to, the most recently left first. A conversation nobody
  # said anything in is not one to go back to, and one from a retired root has
  # no instructions Live Mode reads any more.
  scope :to_go_back_to, lambda {
    where(status: ENDED, agent_root: LiveConversations::AGENT_ROOT)
      .where(LiveConversationTurn.where("live_conversation_turns.live_conversation_id = live_conversations.id").arel.exists)
      .order(Arel.sql("ended_at DESC NULLS LAST"), id: :desc)
  }

  # A conversation that is over hears nothing more, and owes nothing it had not
  # said: a new conversation severs the ties (LiveConversations::BackgroundResults).
  after_update_commit :sever_background_results, if: -> { saved_change_to_status? && (ended? || failed?) }
  after_update_commit :broadcast_header, if: -> { saved_change_to_status? || saved_change_to_mode? || saved_change_to_responding_since? || saved_change_to_mcp_servers? || saved_change_to_title? }

  # The TurnSource surfaces a client driving a conversation can be.
  CLIENT_SURFACES = %w[web ios carplay mcp].freeze

  # @return [String, nil] the surface, or nil for anything not on the list
  def self.normalize_client_surface(value)
    CLIENT_SURFACES.include?(value.to_s) ? value.to_s : nil
  end

  def self.current
    unfinished.order(id: :desc).first
  end

  # The one kept ready for the next New, or nil.
  def self.standby = find_by(status: STANDBY)

  # The conversation "go back" means: the one left most recently.
  def self.previous = to_go_back_to.first

  def live_mode = LiveConversations.mode(mode)
  def voice? = live_mode.voice?
  def text? = live_mode.text?

  def preparing? = status == PREPARING
  def active? = status == ACTIVE
  def ended? = status == ENDED
  def failed? = status == FAILED
  def standby? = status == STANDBY
  def open? = OPEN_STATUSES.include?(status)

  def responding?
    responding_since.present? && responding_since > RESPONDING_STALE_AFTER.ago
  end

  def reopenable? = ended? && agent_root == LiveConversations::AGENT_ROOT

  def display_title
    title.presence || "#{LiveConversations::LABEL} · #{created_at&.strftime('%b %-d, %H:%M')}"
  end

  SPOKEN_TITLE_WORDS = 6
  SPOKEN_TITLE_MIN_WORDS = 3

  # A name to say aloud: nothing writes `title`, and "Live Mode, November 6" is
  # no help to a driver choosing between three of them. The thread's first line
  # with something in it, cut to a few words, is what the person will remember.
  def spoken_title
    return title if title.present?

    lines = turns.where(role: "user").limit(5).map { |turn| turn.content.to_s.squish }
    line = lines.find { |text| text.split.size >= SPOKEN_TITLE_MIN_WORDS } || lines.first
    return "the conversation from #{created_at&.strftime('%B %-d')}" if line.blank?

    words = line.split
    words.size > SPOKEN_TITLE_WORDS ? "#{words.first(SPOKEN_TITLE_WORDS).join(' ')}…" : line
  end

  # The style text the agent root ships for this mode, or nil when it ships none.
  def style_for(mode_key) = mode_instructions.is_a?(Hash) ? mode_instructions[mode_key.to_s].presence : nil

  # Typed ⇄ spoken. The model follows the mode, because each path has its own.
  def switch_mode!(mode_key)
    target = LiveConversations.mode(mode_key)
    return if mode == target.key

    update!(mode: target.key, model: target.model, last_activity_at: Time.current)
  end

  def enabled_mcp_servers = Array(mcp_servers)

  # When `user` turns started carrying an author: the merge of tadasant/zimmer#1483.
  # Taken at the merge, which is before the deploy, so a turn written in between is
  # judged by the stricter rule.
  AUTHORS_RECORDED_FROM = Time.utc(2026, 11, 12, 20, 23, 20)

  # Whether anything in this thread could have been written by an agent session:
  # a `user` turn no boundary established as a person. The model reads the
  # thread, so such a line can steer every later reply; HumanMessageCapture
  # records nothing for a conversation where this is true.
  #
  # That is every unauthored `user` turn except one kind: a `spoken` turn from
  # before AUTHORS_RECORDED_FROM. Before then no turn carried an author, so the
  # author is not the evidence for those. Where the line came in is. A `spoken`
  # turn is only ever written by Actions#record_turn, and since Live Mode shipped
  # (tadasant/zimmer#1331) that has been reachable only from the web UI behind its
  # sign-in, or from the iOS app on a grant that acts as its person
  # (`require_a_person_on_the_app` on `turns`). `action_live_conversation` writes
  # `typed` turns only. So an old spoken line was a person's, even though no row
  # says which person. It is not counted as anyone's words
  # (HumanMessageCapture needs an author for that), but it does not stop the
  # conversation from ever carrying a person's words again. An old `typed` line
  # could be either a person or the MCP tool, and nothing on the row tells them
  # apart, so it still taints the conversation.
  #
  # The scratchpad counts too, since every note is in every turn's instructions:
  # a conversation whose pad an MCP client ever wrote (agent_wrote_scratchpad_at,
  # kept after the note is removed, because what it said may still be in the
  # thread) or holds an MCP-written note now (one written before that column
  # existed) is agent-written. Notes the live model or the person wrote are not.
  def agent_written?
    agent_wrote_scratchpad? || unattributable_user_turns.exists?
  end

  def agent_wrote_scratchpad?
    agent_wrote_scratchpad_at.present? || scratchpad_entries.where(written_by: "mcp").exists?
  end

  # The `user` turns that make #agent_written? true, oldest first.
  def unattributable_user_turns
    unauthored = turns.where(role: "user", author: nil)
    unauthored.where.not(source: "spoken").or(unauthored.where(source: nil))
              .or(unauthored.where(created_at: AUTHORS_RECORDED_FROM..))
  end

  # The sessions this conversation has touched through its tool calls — started,
  # checked on, followed up, searched for — newest first. Read off the tool turns:
  # the session named in a call's arguments, and the ids its output writes the
  # way Zimmer's own tools write them (`**ID:** 1101`, a `/sessions/1101` URL,
  # "session #1101"). What a client shows beside the conversation, so the person
  # sees which sessions are being talked about: the car's call screen draws it.
  #
  # @param limit [Integer] at most this many, the most recently named first
  # @return [Array<Integer>]
  def referenced_session_ids(limit: REFERENCED_SESSIONS_LIMIT)
    ids = []
    # `reorder`: the association orders ascending, and a second `order` would only append.
    turns.where(role: "tool").reorder(id: :desc).each do |turn|
      self.class.session_ids_in_arguments(turn.tool_arguments).each { |id| ids << id unless ids.include?(id) }
      self.class.session_ids_in_text(turn.tool_output.to_s).each { |id| ids << id unless ids.include?(id) }
      break if ids.size >= limit
    end
    ids.first(limit)
  end

  REFERENCED_SESSIONS_LIMIT = 12
  # `session_id` names a session whatever the tool; a bare `id` does only on the
  # tools whose subject is a session — get_notifications, action_trigger and the
  # rest take an `id` of their own kind, and a trigger's id is some session's.
  REFERENCED_SESSION_KEYS = %w[session_id session_ids].freeze
  REFERENCED_ID_KEYS = %w[id ids].freeze
  SESSION_TOOLS = %w[get_session get_session_provenance quick_search_sessions action_session self_session_action_session
                     manage_enqueued_messages respond_to_elicitation wake_me_up_when_session_changes_state].freeze
  REFERENCED_TEXT_PATTERNS = [ /\*\*ID:\*\*\s*(\d+)/, %r{/sessions/(\d+)}, /[Ss]ession\s+#(\d+)/ ].freeze

  # @param arguments [Hash, nil] a tool turn's arguments; a Zimmer gateway call
  #   names its tool under `tool` and its session under `arguments`
  # @return [Array<Integer>]
  def self.session_ids_in_arguments(arguments)
    return [] unless arguments.is_a?(Hash)

    inner = arguments["arguments"].is_a?(Hash) ? arguments["arguments"] : arguments
    keys = SESSION_TOOLS.include?(arguments["tool"].to_s) ? REFERENCED_SESSION_KEYS + REFERENCED_ID_KEYS : REFERENCED_SESSION_KEYS
    keys.flat_map { |key| Array(inner[key]) }.filter_map { |value| value.to_s.match?(/\A\d+\z/) ? value.to_i : nil }.uniq
  end

  # @return [Array<Integer>] the ids `text` names, in the order it names them, each once
  def self.session_ids_in_text(text)
    REFERENCED_TEXT_PATTERNS.flat_map { |pattern| text.to_enum(:scan, pattern).map { Regexp.last_match.then { |m| [ m.begin(0), m[1].to_i ] } } }
      .sort_by(&:first).map(&:last).uniq
  end

  # `keeping_reply_claim`: Switch leaves a live reply's claim in place, so going
  # back while that job is still inside a request cannot start a second one
  # beside it. The job lets go by itself when it next looks.
  def end!(keeping_reply_claim: false)
    return if ended? || failed?

    update!(status: ENDED, ended_at: Time.current, responding_since: keeping_reply_claim ? responding_since : nil)
  end

  # Back to being the current conversation. Only Switch calls this, under the
  # locks that keep it the only open one.
  #
  # The servers that stay are the thread's own, less any the catalog has since
  # dropped. One that died while preparing never read its instructions, so it
  # reads them now; anything else is usable at once, and a voice call cannot wait
  # on a root being fetched (Switch refreshes both in the background).
  def reopen!(mode: self.mode, client_surface: nil)
    target = LiveConversations.mode(mode)
    servers = enabled_mcp_servers.select { |name| ServersConfig.find(name) }
    update!(
      status: instructions.present? ? ACTIVE : PREPARING,
      ended_at: nil,
      responding_since: responding? ? responding_since : nil,
      error_message: nil,
      mode: target.key,
      model: target.model,
      mcp_servers: servers,
      mcp_tool_cache: mcp_tool_cache.slice(*servers),
      client_surface: client_surface.presence || self.client_surface,
      car_call: false,
      last_activity_at: Time.current
    )
  end

  # From standby to the current conversation: the person chose New. Only Start
  # calls this, under the locks that keep it the only open one. It starts now,
  # whenever it was made ready, and on `attributes` (Start's seed) rather than
  # the ones it has been standing by on.
  def start_from_standby!(attributes)
    now = Time.current
    # Nobody's until now, so nothing anybody left on it comes with it.
    scratchpad_entries.delete_all
    update!(**attributes, agent_wrote_scratchpad_at: nil, created_at: now, last_activity_at: now, car_call: false, voice_engine: nil, voice_engine_fallback: nil, voice_mode: nil)
  end

  def fail!(message)
    update!(status: FAILED, error_message: message.to_s.truncate(2_000), ended_at: Time.current, responding_since: nil)
  end

  def touch_activity!
    update_column(:last_activity_at, Time.current)
  end

  def stream_name = "live_conversation_#{id}"
  def turns_dom_id = "live_conversation_#{id}_turns"
  def header_dom_id = "live_conversation_#{id}_header"
  def scratchpad_dom_id = "live_conversation_#{id}_scratchpad"

  def as_api_json(include_turns: false)
    json = {
      id: id,
      mode: mode,
      voice: voice?,
      label: LiveConversations::LABEL,
      mode_label: live_mode.label,
      status: status,
      title: display_title,
      agent_root: agent_root,
      model: model,
      instructions_source: instructions_source,
      mode_styles: LiveConversations.mode_keys.index_with { |key| style_for(key) ? "agent_root" : "zimmer_default" },
      mcp_servers: enabled_mcp_servers,
      responding: responding?,
      reopenable: reopenable?,
      error_message: error_message,
      created_at: created_at,
      updated_at: updated_at,
      last_activity_at: last_activity_at,
      ended_at: ended_at
    }
    json[:turns] = turns.map(&:as_api_json) if include_turns
    json
  end

  private

  def sever_background_results
    LiveConversations::BackgroundResults.sever(self)
  rescue StandardError => e
    ErrorReporter.report_exception(e, context: { source: "LiveConversation#sever_background_results", live_conversation_id: id })
  end

  def mcp_servers_is_a_list_of_names
    return if mcp_servers.is_a?(Array) && mcp_servers.all? { |name| name.is_a?(String) && name.present? }

    errors.add(:mcp_servers, "must be a list of catalog server names")
  end

  def mode_instructions_is_a_map_of_modes
    return if mode_instructions.is_a?(Hash) && mode_instructions.all? { |key, text| LiveConversations.mode_keys.include?(key) && text.is_a?(String) }

    errors.add(:mode_instructions, "must map text/voice to the agent root's style text")
  end

  def broadcast_header
    broadcaster.broadcast_partial(
      action: :replace,
      stream: stream_name,
      target: header_dom_id,
      partial: "live_conversations/header",
      locals: { conversation: self }
    )
  end
end
