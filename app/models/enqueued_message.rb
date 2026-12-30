class EnqueuedMessage < ApplicationRecord
  # The statuses a queued message can hold.
  #
  # `pending` -> `processing` is the delivery path, and the processor destroys
  # the row in the same transaction that claims it, so a delivered message
  # leaves no row behind. Nothing writes `sent`; it stays a valid value so a
  # row that holds it still loads and saves. `undelivered` is the one terminal
  # resting state, and two things put a row there: the session was archived
  # while this message was still queued, which ends every path by which it could
  # have been delivered; or #stale? found the state the message reports had
  # moved on before anybody read it, which leaves nothing worth delivering.
  STATUSES = %w[pending processing sent undelivered].freeze

  # Who wrote the message.
  #
  # `caller` is everything queued on someone's behalf, and that is most of the
  # queue: the web form, the two REST endpoints, MCP `manage_enqueued_messages`
  # and `action_session`, a trigger's follow-up, the GitHub comment poller. All
  # of them relay something somebody else said. The `automated_*` origins are
  # the notices Zimmer addresses to a session on its own behalf: the two
  # AutomatedSessionMessage writes when a poller sees GitHub move, and the
  # recovery nudge SpotSessionHold parks in the queue when the gate refuses the
  # turn that was carrying it.
  #
  # The distinction is not bookkeeping. It is what lets a reader of a retired
  # queue — on the session page, the REST index, the MCP list — tell a message
  # somebody is waiting on from one Zimmer wrote to itself.
  ORIGINS = %w[caller automated_pr_merged automated_merge_conflict automated_recovery_nudge].freeze

  # The origins whose message Zimmer addressed to the session itself, and which
  # an archive therefore answers rather than discards.
  #
  # There is exactly one, and the bar for a second is high: the message has to
  # carry nothing that is still true once the session is archived. The recovery
  # nudge qualifies because its entire content is "you may have been interrupted
  # — continue if you were mid-task, otherwise keep waiting". Delivered to an
  # archived session, which is neither, it is a question with no answer. Nobody
  # wrote it, nobody is waiting on a reply, and no reader is left to discover the
  # loss from.
  #
  # `automated_pr_merged` deliberately does NOT qualify, and that contrast is the
  # design rather than an omission. A merge is a fact about the world that
  # outlives the archive, and an UNFORCED strand of that notice is how the
  # mis-credited-PR bug behind #555 was found — a status-summary fork that
  # inherited its source's PR, had the merge notice queued onto it, and was
  # archived by the harvest job. Exempting it would silence the alert's own smoke
  # detector. Same for `automated_merge_conflict`: an unresolved conflict is
  # still unresolved afterwards and nothing else reports it.
  #
  # `AutomatedPrompts::HEARTBEAT` is the honest near-miss, and it is left OUT
  # deliberately rather than by oversight. It reaches the same queue by the same
  # route — HeartbeatSweepJob -> deliver_follow_up! -> a refused spot turn -> the
  # durable queue — and on the criterion above it would qualify: Zimmer writes it,
  # and "keep working toward the goal, or turn the heartbeat off" is not still
  # true once the session is archived. What it does not have is an observed page.
  # Every origin added here is a permanent narrowing of the one alert that reports
  # a message being thrown away, so the bar for widening it is a firing this
  # exemption would have prevented, not an argument that it would fit. Add the
  # heartbeat when it pages, and not before.
  SELF_ADDRESSED_ORIGINS = %w[automated_recovery_nudge].freeze

  # The origins whose message names a GitHub state that can un-happen between
  # the poll that noticed it and the session's next turn boundary, and which is
  # therefore re-read before delivery. See #stale?.
  #
  # `automated_merge_conflict` is the whole list, and `automated_pr_merged` is
  # deliberately not on it: a merge is a fact that outlives the poll, so there
  # is nothing to re-check. Only conflicts un-resolve — a session that rebases,
  # resolves and force-pushes in the minutes after the poll makes the notice
  # false before anybody reads it (tadasant/zimmer#835).
  STALENESS_CHECKED_ORIGINS = %w[automated_merge_conflict].freeze

  belongs_to :session

  # Validations
  validates :content, presence: true, length: { maximum: Session::PROMPT_MAX_LENGTH, message: "is too long (maximum #{Session::PROMPT_MAX_LENGTH.to_fs(:delimited)} characters)" }
  validates :goal, length: { maximum: Session::GOAL_MAX_LENGTH, message: "is too long (maximum #{Session::GOAL_MAX_LENGTH.to_fs(:delimited)} characters)" }, allow_nil: true
  # A message that repeats its session's goal changes nothing, so it is not judged —
  # a session already carrying a retired id keeps taking queued messages.
  validates :goal, goal_reference: true, if: -> { will_save_change_to_goal? && goal != session&.goal }
  validates :position, presence: true, numericality: { only_integer: true, greater_than: 0 }
  validates :status, inclusion: { in: STATUSES, message: "%{value} is not a valid status" }
  validates :origin, inclusion: { in: ORIGINS, message: "%{value} is not a valid origin" }

  # The other end of the invariant EnqueuedMessageDrainJob enforces on `pause`.
  #
  # That callback catches a message that arrives before the session comes to
  # rest. This one catches a message that arrives after it already has. None of
  # the three `create` surfaces — the web queue form, `POST
  # /api/v1/sessions/:id/enqueued_messages`, MCP `manage_enqueued_messages` —
  # checks the session's state, and all three tell the caller the message will
  # be delivered "when the session becomes idle". A session at rest already is,
  # and nothing was going to come back for the row: the only sweep that wakes an
  # idle session, HeartbeatSweepJob, skips one that has a pending message.
  #
  # "At rest" is Session#idle?, which is BOTH resting states.
  # It used to be `needs_input?` alone, and `waiting` — the state an `open-pr`
  # self-wake, an `action_session sleep` and every park leave behind — had no
  # drain trigger whatsoever. That is the gap in #566: a PR-merged notice was
  # queued onto a session resting in `waiting`, nothing was scheduled to deliver
  # it, and it was still `pending` when the archive guard named it five hours
  # later.
  #
  # after_create_commit, not after_create: the job must not run against a row
  # its own transaction has not committed yet.
  after_create_commit :deliver_if_session_already_idle

  # A message queued from CarPlay is the driver engaging the session now, not
  # when the queue drains — keep it in their view from this moment
  # (Sessions::RecordCarplayEngagement). The drain does not record it again. A
  # row Zimmer puts BACK in the queue (.attributes_for_prompt, `requeued`)
  # carries the original CarPlay source, but nobody engaged the session when it
  # was put back, so it records nothing.
  attr_accessor :requeued
  after_create_commit :record_carplay_engagement, if: -> { !requeued && Sessions::RecordCarplayEngagement.carplay?(turn_source) }

  # Scopes
  scope :pending, -> { where(status: "pending") }
  scope :undelivered, -> { where(status: "undelivered") }
  scope :ordered, -> { order(position: :asc) }
  # Messages to deliver before the turn that is about to start acts on its own
  # prompt. Sessions::InterruptService marks them; AgentSessionJob takes them
  # just before it spawns.
  scope :interrupting, -> { pending.where.not(interrupt_requested_at: nil) }
  scope :staleness_checked, -> { where(origin: STALENESS_CHECKED_ORIGINS) }

  # Who wrote a prompt that is being put BACK into the durable queue after a
  # delivery attempt refused to run it.
  #
  # Two callers reach here, and both share the same predicament: a trigger fire, a
  # human follow-up and Zimmer's own recovery nudge all arrive at them as the same
  # opaque string, long after whoever wrote it is gone. `SpotSessionHold` is the
  # gate refusing the turn; `Sessions::RequeueSkippedPrompt` is the concurrency
  # guard skipping the job. Every other create site knows its own origin and names
  # it literally.
  #
  # Most of what this sees is somebody else's message and is `caller`, which is the
  # default and the wider bucket for exactly that reason. The two it can name are
  # the recovery nudge and the merge-conflict notice — the first because
  # `AutomatedPrompts.system_recovery?` is the same predicate `AgentSessionJob`
  # already keys `resume_for_system_recovery!` off, the second because the notice
  # has to be stamped for the delivery-time staleness re-read to find it
  # (EnqueuedMessage#stale?), and a re-queued notice takes the longest gap of all
  # before anybody reads it.
  #
  # Only `SpotSessionHold` can actually produce `automated_recovery_nudge` here.
  # `Sessions::RequeueSkippedPrompt` refuses a nudge outright before it ever asks
  # this question — a live turn is the answer the nudge was after — so that branch
  # is unreachable from its side. The classifier still owns both cases rather than
  # being split per caller, because which origins a caller can reach is a fact about
  # that caller, not about what the column means.
  #
  # `automated_pr_merged` is deliberately absent and stays absent: no caller of this
  # method can distinguish a merge notice from an ordinary follow-up by body alone,
  # and `caller` is the conservative miss — a stranded `caller` row still pages,
  # where a self-addressed one would not.
  #
  # Getting this wrong in either direction is bounded and neither is silent: a
  # nudge mis-stamped `caller` pages the way it did before, and a caller's message
  # could only be mis-stamped by opening with the nudge template verbatim. That
  # second direction is REACHABLE rather than impossible — a follow-up sent to a
  # spot-class session travels deliver_follow_up! -> AgentSessionJob ->
  # hold_if_needed -> here — and three things bound it: the column is settable by
  # no request (every create site names its attributes literally, and no permit
  # list mentions `origin`), so this is a content collision rather than field
  # injection; the only thing the collision buys is silence about the collider's
  # OWN discarded message; and AgentSessionJob already keys
  # `resume_for_system_recovery!` off this same predicate, so recognising the nudge
  # by its body is a mechanism this codebase already relies on rather than one
  # introduced here. Threading an explicit origin down from each of the dozen
  # senders would close it properly and is the right shape if this ever needs to be
  # airtight.
  #
  # @param prompt [Object]
  # @return [String] one of ORIGINS
  def self.origin_for_prompt(prompt)
    if AutomatedPrompts.system_recovery?(prompt)
      "automated_recovery_nudge"
    elsif AutomatedPrompts.merge_conflict_pr_url(prompt).present?
      "automated_merge_conflict"
    else
      "caller"
    end
  end

  # What stands between two messages held in one row, in `content` and in the turn
  # they are delivered as.
  PART_SEPARATOR = "\n\n---\n\n"

  # The part id of the message a row was created with. A caller that loaded the row
  # before anything joined it can still name the part it saw.
  FIRST_PART_ID = "first"

  # A message Claude Code reads as a slash command, which it is only when it is the
  # whole turn. Nothing joins one and it joins nothing.
  SLASH_COMMAND = %r{\A\s*/[a-zA-Z][\w:-]*(?:\s|\z)}

  # Pending rows that already hold `prompt`, alone or among others.
  scope :holding, ->(prompt) {
    texts = contents_matching(prompt)
    texts.inject(where(content: texts)) do |found, text|
      found.or(where("enqueued_messages.parts @> ?::jsonb", [ { content: text } ].to_json))
    end
  }

  # The part Sessions::AddToQueue just wrote: its id, on the message it returns.
  attr_accessor :added_part_id
  # True on a message returned by Sessions::AddToQueue when it joined a row that was
  # already queued.
  attr_accessor :appended
  def appended? = appended == true

  after_update_commit :follow_up_on_append, if: :appended

  # Text written straight to `content` (the supervisor form) replaces every message the
  # row held, so the parts it replaced must not be what is delivered.
  # A browser sends a form's text back with CRLF line endings; that alone is no change.
  before_save :keep_parts_and_content_together, if: -> { content_changed? && !parts_changed? && parts.any? }

  # A prompt put back in the queue brings its attachments beside the parts, not in them.
  before_create :give_attachments_to_parts, if: -> { parts.any? && (images.any? || files.any?) }

  # The messages in this row, oldest first. A row that has only ever held one has an
  # empty `parts` column and is its own single part.
  #
  # @return [Array<Hash>] "id", "content", "source_context", "images", "files", "queued_at"
  def message_parts
    parts.presence || [ {
      "id" => FIRST_PART_ID, "content" => content, "source_context" => source_context,
      "images" => images, "files" => files, "queued_at" => created_at&.iso8601
    } ]
  end

  def combined? = message_parts.size > 1

  # Make `list` the messages this row holds. The row's own columns are what every
  # reader of the queue shows, so they describe all of it: the texts joined, every
  # attachment, and a source only when every message shares it.
  def message_parts=(list)
    sources = list.map { |part| part["source_context"] }.uniq
    self.parts = list
    self.content = list.map { |part| part["content"] }.join(PART_SEPARATOR)
    self.images = list.flat_map { |part| Array(part["images"]) }
    self.files = list.flat_map { |part| Array(part["files"]) }
    self.source_context = sources.one? ? sources.first : nil
  end

  # Whether the row, holding `list`, still fits in one prompt with a note on each message.
  def self.parts_fit?(list)
    size = list.sum { |part| part["content"].to_s.length + PART_SEPARATOR.length }
    size + (list.size * Session::TURN_SOURCE_NOTE_ALLOWANCE) <= Session::PROMPT_MAX_LENGTH
  end

  # The turn a row holding several messages is delivered as: each message, what was
  # attached to it, and its own turn-source note.
  def combined_prompt
    TurnSource.compose(
      message_parts.map { |part| [ part_text(part), TurnSource.from_h(part["source_context"]) ] },
      separator: PART_SEPARATOR
    )
  end

  # The words to put inside another prompt, where a signed note cannot go: with
  # several messages, a plain line after each says where it came from.
  def words_for_joining
    return content unless combined?

    TurnSource.extract_for_joining(combined_prompt).first
  end

  # The source that stands for the whole row when only one can be recorded.
  def primary_source
    TurnSource.primary(message_parts.map { |part| TurnSource.from_h(part["source_context"]) })
  end

  # Whether a person wrote this part's words themselves. An edit is recorded as theirs
  # only then: Slack notes and Live Mode relays carry other text around a person's.
  # This can only withhold a record. The editor is still whoever the boundary
  # authenticated (HumanMessageCapture), never whoever the source names.
  def self.typed_by_person?(part)
    source = TurnSource.from_h(part["source_context"])
    source.present? && %w[web ios carplay browser_extension].include?(source.surface) && !source.modality.start_with?("live_")
  end

  # Where the message came from, as the boundary that queued it recorded it.
  # Rendered into the turn when the queue drains (EnqueuedMessageProcessorService);
  # nil for a row queued before sources were recorded, or by Zimmer itself.
  #
  # @return [TurnSource, nil]
  def turn_source
    TurnSource.from_h(source_context)
  end

  # A delivered prompt as the queue stores it, for the paths that put a prompt
  # BACK into the queue (a spot-gate refusal, a skipped job, a displaced stamp):
  # the caller's words as `content`, and the trailing turn-source note, if the
  # prompt carries a genuine one, moved to `source_context` — the same shape
  # every boundary writes, so the panel shows words and the drain re-renders the
  # note.
  #
  # @return [Hash] `content:` and `source_context:`
  def self.attributes_for_prompt(prompt)
    messages = combined_messages_in(prompt)
    if messages
      list = messages.map.with_index do |(text, source), index|
        { "id" => index.zero? ? FIRST_PART_ID : new_part_id, "content" => text, "source_context" => source.to_h,
          "images" => [], "files" => [], "queued_at" => Time.current.iso8601 }
      end
      sources = list.map { |part| part["source_context"] }.uniq
      return { content: messages.map(&:first).join(PART_SEPARATOR), parts: list,
               source_context: (sources.first if sources.one?), requeued: true }
    end

    body, source = TurnSource.extract(prompt)
    { content: body, source_context: source&.to_h, requeued: true }
  end

  # The `content` values a pending row holding `prompt` could carry: the prompt
  # as given, and its words without a trailing note. A delivered prompt is tagged
  # and a queued row is not, so a duplicate check comparing only one form would
  # never match.
  #
  # @return [Array<String>]
  def self.contents_matching(prompt)
    [ prompt, TurnSource.extract(prompt).first, combined_messages_in(prompt)&.map(&:first)&.join(PART_SEPARATOR) ].compact.uniq
  end

  # The messages in a prompt #combined_prompt rendered, or nil for any other prompt.
  def self.combined_messages_in(prompt)
    found, rest = TurnSource.segments(prompt)
    return nil unless found.size > 1 && rest.empty?
    return nil unless found.drop(1).all? { |text, _| text.start_with?(PART_SEPARATOR) }

    found.map { |text, source| [ text.delete_prefix(PART_SEPARATOR), source ] }
  end
  private_class_method :combined_messages_in

  def self.new_part_id = SecureRandom.hex(4)

  # Retire a message that will never be delivered.
  #
  # Called from the `archive` transition, which is the point at which delivery
  # becomes impossible. (The other producer of `undelivered`, #retire_as_stale!,
  # writes the status conditionally rather than through here — see there.)
  # Session#process_next_enqueued_message! only claims
  # `pending` rows, and the only caller that claims them for a live session is
  # AgentSessionJob's end-of-turn drain, which an archived session never
  # reaches. Leaving the row `pending` after that is what made the loss silent —
  # every reader of the queue (the panel, the REST index, the MCP list) treats
  # `pending` as "still going to be sent".
  #
  # The row is kept rather than destroyed. Its content is the thing the sender
  # was promised delivery of, so it stays readable through the same surfaces
  # that reported it queued.
  def mark_undelivered!
    update!(status: "undelivered")
  end

  # Whether this is a message Zimmer wrote to the session rather than one it
  # accepted on somebody's behalf, and so whether an archive that discards it
  # has lost anything. See SELF_ADDRESSED_ORIGINS for why the list is one entry
  # long and why `automated_pr_merged` is not on it.
  #
  # Read by the strand alert only. Every other reader of a retired queue shows
  # the row whatever its origin, because "what was in the queue" is a different
  # question from "was anything lost".
  def self_addressed?
    SELF_ADDRESSED_ORIGINS.include?(origin)
  end

  # Whether the thing this message is about has stopped being true, so that
  # delivering it would cost the session a turn to tell it nothing.
  #
  # The same question AoEventSubject asks of an event's subject before firing a
  # condition, asked at the other end of the same kind of gap. A poller reads
  # GitHub, finds a conflict, and — because the session is mid-turn or asleep
  # rather than parked in `needs_input` — queues the notice instead of sending
  # it. The row then sits until the session's next turn boundary, which is
  # minutes away, and in those minutes the session may well have rebased,
  # resolved and force-pushed. That is exactly what happened in
  # tadasant/zimmer#835: the notice arrived roughly six minutes after the poll
  # that wrote it and five after the conflicts were gone.
  #
  # Why it matters more than the wasted turn: the `open-pr` skill's terminal step
  # has a session schedule a bounded self-wake and end its turn in `waiting` so it
  # sleeps on its PR rather than sitting in the human's action queue. A stale
  # notice spends one of the three wakes that bound is made of, on nothing — the
  # session finds nothing to resolve, ends its turn, and reaches the end of its
  # budget that much sooner. The delivery no longer *destroys* the wake, which it
  # used to: a queued message draining is a follow-up resume and takes the
  # preserving branch (SessionStateMachine#follow_up_resume). Dropping what is
  # positively moot is still the point.
  #
  # Fails OPEN, on every path. An unreadable, timed-out or still-computing
  # mergeability read answers `false`, so the message is delivered. Suppressing
  # a genuine conflict notice is the strictly worse failure — the session sleeps
  # on a PR that will never merge and nothing says why — and this method's job
  # is to drop only what it can positively show is moot.
  #
  # The readings that make a queued conflict notice moot. `:mergeable` is the
  # case the guard exists for; `:not_open` is the PR having merged or closed
  # while the notice sat in the queue, which is just as positively known and
  # just as pointless to wake a session about. Every other reading — including
  # `:unknown` — delivers.
  DELIVERY_SUPPRESSING_READINGS = %i[mergeable not_open].freeze

  # @return [Boolean]
  def stale?
    return false unless STALENESS_CHECKED_ORIGINS.include?(origin)

    pr_url = AutomatedPrompts.merge_conflict_pr_url(content)
    if pr_url.blank?
      Rails.logger.warn(
        "[EnqueuedMessage] Message #{id} (session ##{session_id}) has origin #{origin} but names no PR — delivering"
      )
      return false
    end

    reading = GithubPullRequestMergeability.read(pr_url)
    suppress = DELIVERY_SUPPRESSING_READINGS.include?(reading)

    # Logged at info on every branch, not just the suppression: the point of
    # this line is that a human reading a session that never got a conflict
    # notice can tell "suppressed because the PR was clean" from "the notice was
    # never sent at all".
    Rails.logger.info(
      "[EnqueuedMessage] Re-read #{pr_url} before delivering message #{id} to session ##{session_id}: " \
      "read #{reading} — #{suppress ? 'suppressing the conflict notice' : 'delivering'}"
    )

    suppress
  end

  # Retire this message because #stale? found the state it reports has moved on.
  #
  # `undelivered` rather than a destroy, for the reason the archive path keeps
  # its rows: the content stays readable through every surface that reported the
  # message queued — the session panel, the REST index, MCP
  # `manage_enqueued_messages` — so "suppressed because the PR was clean" is a
  # thing a human can see rather than infer from an absence. Position is left
  # alone for the same reason it is on the archive path: a retired row holds its
  # position, and only a delivery renumbers the queue behind it.
  #
  # Conditional on the row still being `pending`, and a bulk `update_all` for
  # that reason rather than `mark_undelivered!`: a peer that claimed it first
  # (FOR UPDATE SKIP LOCKED, in Session#process_next_enqueued_message!) owns it,
  # and taking it out from under that peer would strand a message already being
  # delivered.
  #
  # @return [Boolean] true if this call is the one that retired the row
  def retire_as_stale!
    retired = self.class.where(id: id, status: "pending")
                  .update_all(status: "undelivered", updated_at: Time.current) == 1
    return false unless retired

    forget_poller_conflict_markers
    true
  end

  # Move this message to `new_position`, shifting the rows between its old and
  # new positions by one so the queue stays sequential.
  #
  # Runs under the session's queue lock (Sessions::QueueTail.lock!), the one
  # every append takes. Without it two reorders on the same queue each read
  # their neighbours' positions before the other committed, wrote positions
  # computed from those stale reads, and one of them died on the deferred
  # `(session_id, position)` unique constraint at COMMIT — or, interleaved
  # differently, both committed a reshuffle neither caller asked for.
  #
  # The starting position is re-read under the lock rather than taken from this
  # instance, which may have been loaded before another reorder moved the row.
  # A row deleted or delivered out from under the caller is left alone: there is
  # nothing to move, and shifting its old neighbours would open a gap. The
  # return value tells the caller which happened, so it logs the position the
  # row really moved from, and no move at all for a row that is gone.
  #
  # The writes themselves do not rely on the query planner or on the deferred
  # constraint: the moving row parks at 0, then its neighbours shift one row per
  # statement in an order Ruby pins (ascending when moving down, descending when
  # moving up), so every write lands on a position no row still holds.
  #
  # @param new_position [Integer]
  # @return [Integer, nil] the position the row moved from, read under the lock,
  #   or nil when the row no longer exists
  def reorder_to(new_position)
    transaction do
      Sessions::QueueTail.lock!(session_id)
      current = self.class.where(id: id).pick(:position)
      next nil if current.nil?

      if new_position == current
        self.position = current
        clear_attribute_change(:position)
      else
        shift_neighbours_for_move(current, new_position)
      end
      current
    end
  end

  private

  ATTACHED_NOTE = /\n\n\[Attached to this message: (.*)\]\z/

  def keep_parts_and_content_together
    if content.to_s.gsub("\r\n", "\n") == content_was
      self.content = content_was
    else
      self.parts = []
    end
  end

  # Each part takes the attachments its own "[Attached to this message: …]" line names,
  # in the order the turn carried them. Whatever no line accounts for goes to the last
  # part, so none is lost when the row is next rewritten from its parts.
  def give_attachments_to_parts
    return if parts.any? { |part| Array(part["images"]).any? || Array(part["files"]).any? }

    left_images = images.dup
    left_files = files.dup
    self.parts = parts.map do |part|
      named = part["content"].to_s[ATTACHED_NOTE, 1].to_s
      took_files = left_files.take_while { |file| named.include?(attachment_name(file)) }
      left_files = left_files.drop(took_files.size)
      part.merge("images" => left_images.shift(named[/\A(\d+) images?\b/, 1].to_i), "files" => took_files)
    end
    last = parts.last
    self.parts = parts[0...-1] + [ last.merge("images" => last["images"] + left_images, "files" => last["files"] + left_files) ]
  end

  def attachment_name(file) = file["original_filename"].to_s.gsub(/[<>\r\n]/, " ")

  # One message's text for a turn it shares, naming its attachments: the turn carries
  # every message's together.
  def part_text(part)
    images = Array(part["images"]).size
    names = Array(part["files"]).map { |file| attachment_name(file) }.compact_blank
    attached = [ ("#{images} #{"image".pluralize(images)}" if images.positive?), *names ].compact
    return part["content"] if attached.empty?

    # Text that came back from a delivery already carries its line.
    note = "\n\n[Attached to this message: #{attached.join(", ")}]"
    part["content"].end_with?(note) ? part["content"] : "#{part["content"]}#{note}"
  end

  # What a create does for a row (see the create callbacks above), for a message that
  # joined one: a drain if the session is at rest, and the CarPlay engagement of the
  # message that joined.
  def follow_up_on_append
    deliver_if_session_already_idle
    part = message_parts.find { |candidate| candidate["id"] == added_part_id }
    record_carplay_engagement if Sessions::RecordCarplayEngagement.carplay?(TurnSource.from_h(part&.dig("source_context")))
  end

  # The writes behind #reorder_to. Caller holds the queue lock.
  def shift_neighbours_for_move(old_position, new_position)
    update_column(:position, 0)

    if new_position > old_position
      session.enqueued_messages
             .where("position > ? AND position <= ?", old_position, new_position)
             .order(position: :asc)
             .each { |msg| msg.update_column(:position, msg.position - 1) }
    else
      session.enqueued_messages
             .where("position >= ? AND position < ?", new_position, old_position)
             .order(position: :desc)
             .each { |msg| msg.update_column(:position, msg.position + 1) }
    end

    update_column(:position, new_position)
  end

  def record_carplay_engagement
    Sessions::RecordCarplayEngagement.call(session)
  end

  # Hand the PR this notice named back to the poller's debounce, so a conflict
  # that turns out to have been real is re-confirmed rather than silently
  # swallowed. Github::MergeConflictEvaluator.forget_conflict! carries the full
  # reasoning; the short version is that the poller has already marked this PR
  # "confirmed + notified", and that marker is cleared only by a clean reading.
  #
  # Best-effort on purpose. The retirement has already committed and is the
  # thing that had to happen; failing to reset the debounce is a missed
  # re-notification, not a lost message, and raising here would turn it into
  # one. It is logged loudly instead.
  def forget_poller_conflict_markers
    pr_url = AutomatedPrompts.merge_conflict_pr_url(content)
    return if pr_url.blank? || session.nil?

    Github::MergeConflictEvaluator.forget_conflict!(session, pr_url)
  rescue => e
    Rails.logger.error(
      "[EnqueuedMessage] Retired message #{id} as stale but could not reset the conflict debounce for " \
      "session ##{session_id}: #{e.class}: #{e.message} — a genuine conflict on this PR may not be re-reported"
    )
  end

  # See the callback declaration for why this exists. The job re-reads
  # everything itself, so this only has to be cheap and roughly right — and it
  # deliberately does not fire for a `running` session, where the ordinary
  # end-of-turn drain is already the answer. A `waiting` session the job then
  # declines (spot-held, auth-parked, never started) costs one delayed job that
  # logs why and returns; that is the right side to be wrong on, because the
  # other side is a message nobody ever comes back for.
  def deliver_if_session_already_idle
    return unless status == "pending"
    return unless session&.idle?

    EnqueuedMessageDrainJob.set(wait: EnqueuedMessageDrainJob::DELAY).perform_later(session_id)
  rescue => e
    # Log-only, and deliberately not fatal to the create: the caller queued a
    # message and that succeeded. The `pause` callback picks the queue up at the
    # session's next turn boundary either way — this only makes it sooner.
    Rails.logger.error(
      "[EnqueuedMessage] Failed to schedule a drain for idle session #{session_id}: #{e.class}: #{e.message}"
    )
  end
end
