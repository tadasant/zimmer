# frozen_string_literal: true

# How a Slack message becomes a session, shared by the two paths that can find one:
# SlackTriggerPollerJob, which polls for it, and SlackEventJob, which runs when Slack's Events API
# delivers it (see Webhooks::SlackController).
#
# Detection differs between them. Firing must not. Both use one notion of "this message
# @mentions Zimmer", one coalescing rule, one prompt and one call into Trigger#create_session!,
# so a session a webhook fired is indistinguishable from one the poller fired — including
# whatever Trigger#interpolate_prompt and #create_session! do to the untrusted text on the way.
#
# Log lines are tagged with the including class's name.
module SlackTriggerFiring
  # How much of a folded message's text to quote in the surviving session's
  # prompt. Enough to tell one alert from another; the link beside it is what a
  # session follows to read the whole thing.
  FOLDED_MESSAGE_EXCERPT = 200

  # How many folded messages the note lists individually. Past this it gives a
  # count: a burst of more than 25 messages inside one window is a story about the
  # burst, not about any one message in it, and 25 links is already more than
  # anyone reads. (Trigger::MAX_BURST_NOTICE_LINKS caps the burst notice for the
  # same reason.)
  MAX_FOLDED_MESSAGES_LISTED = 25

  # One fire, rendered: the prompt, and the permalinks the human-message records reuse.
  RenderedFire = Struct.new(:prompt, :head, :folded, :head_permalink, :folded_permalinks, :channel_name, keyword_init: true) do
    def messages
      [ head ] + folded
    end

    def permalink_for(message)
      message.equal?(head) ? head_permalink : folded_permalinks[message]
    end
  end

  private

  def slack_log_tag
    "[#{self.class.name}]"
  end

  # Whether a message is an @mention of the bot that this condition may fire on.
  #
  # The bot's OWN messages never qualify, whatever the allow-list says. Zimmer posts
  # to Slack with this same token, and a bot_mention condition with no
  # channel configured polls EVERY channel the bot is in -- so without this, an alert
  # quoting "<@bot>" would trigger a session, which would alert, which would trigger.
  #
  # Messages from OTHER apps still qualify, as long as Slack attributes them to a user
  # (apps posting with a bot token carry the bot's user ID). The poller already treats
  # bots as valid trigger sources for new_message conditions, and "an alerting app
  # @mentions Zimmer to open a session" is a use case, not an accident -- only the
  # self-loop is closed. Messages with no `user` at all (legacy webhooks) never fire
  # anything: there is no identity to check an allow-list against.
  def mention_for?(condition, message, bot_id)
    return false unless mentions_bot?(message, bot_id)
    return false if message.user == bot_id

    condition.user_allowed?(message.user)
  end

  # The single notion of "this message @mentions Zimmer", shared by the bot_mention
  # filter and the passive-listening exclusion. They MUST agree: two different
  # notions would double-fire whatever fell between them, which is the exact bug the
  # exclusion exists to close.
  def mentions_bot?(message, bot_id)
    return false if bot_id.blank?

    message.text.to_s.include?("<@#{bot_id}>")
  end

  # Whether a message is a reply inside a thread rather than a top-level message. A reply
  # broadcast back to the channel is still a reply: its thread_ts names the parent.
  def slack_reply?(message)
    message.thread_ts.present? && message.thread_ts != message.ts
  end

  # Partition messages into groups that each count as ONE event.
  #
  # Two messages are the same event when they share a conversation (the caller's
  # doing), an AUTHOR, and a window. All three narrow the key deliberately, since
  # the failure that does not announce itself is a genuinely distinct alert
  # swallowed by a group.
  #
  # Author, because a burst is one producer repeating itself. Seven alerts from
  # one app are one event; two people @mentioning Zimmer twenty seconds apart are
  # two requests, and folding the second into the first would render the prompt
  # from the first person's words and leave the second as a quoted excerpt in a
  # note their trigger's template never anticipated.
  #
  # A group is anchored on its first message and spans at most the window: each
  # message joins its author's open group when it landed within `window` seconds
  # of the message that OPENED that group, and opens a new one otherwise.
  # Anchoring rather than chaining off the previous message is what bounds a
  # group — a channel posting steadily just inside the window would otherwise
  # chain into one unbounded group that swallows an hour of unrelated alerts.
  #
  # With a window of 0 (Trigger#coalesce_window_seconds set to 0) every message
  # is its own group, which is the behaviour before coalescing existed.
  #
  # Ordered oldest-first, so the message that opens a group is the FIRST of the
  # burst — the one the router should treat as the head of the thread, and the
  # one whose author and link the prompt is built from.
  def coalesced_groups(trigger, messages)
    ordered = messages.sort_by { |message| message.ts.to_s.to_f }
    window = trigger.effective_coalesce_window_seconds
    return ordered.map { |message| [ message ] } unless window.positive?

    open_groups = {}

    ordered.each_with_object([]) do |message, groups|
      author = coalescing_author_key(message)
      open_group = open_groups[author] if author.present?

      if open_group && (message.ts.to_s.to_f - open_group.first.ts.to_s.to_f) <= window
        open_group << message
      else
        group = [ message ]
        open_groups[author] = group if author.present?
        groups << group
      end
    end
  end

  # Who Slack says posted a message, for the purpose of deciding whether two
  # messages are the same producer repeating itself.
  #
  # `user` for a human and for an app posting with a bot token; `bot_id` for an
  # app that posts without one (a webhook integration), which is what makes an
  # alerting app's own burst coalesce; `username` last, for a message carrying
  # nothing else.
  #
  # A message with none of the three is never coalesced — it opens a group and
  # nothing joins it. No identity is no evidence that two messages share a
  # producer, and the safe direction is a session too many rather than an alert
  # nothing answers.
  def coalescing_author_key(message)
    message.user.presence || message.bot_id.presence || message.username.presence
  end

  # The key a coalescing group is filed under in TriggerEventClaim: conversation plus author,
  # the same two things #coalesced_groups groups by (the window is the third, and it is
  # measured from the stored anchor). A conversation is the channel for a top-level message and
  # the thread for a reply, because the poller hands those to the grouper separately. nil for a
  # message with no author, which is never coalesced.
  def coalescing_group_key(message, channel_id)
    author = coalescing_author_key(message)
    return nil if author.blank?

    conversation = slack_reply?(message) ? "#{channel_id}:#{message.thread_ts}" : channel_id
    "slack:#{conversation}:#{author}"
  end

  # The block naming the messages folded into a coalesced session.
  #
  # Folding is not dropping, and this is the whole difference. The session that
  # survives a burst is told about the messages it stands in for, with their
  # links, so an operator reading it sees the same set of events N sessions would
  # have seen between them — no message is silently swallowed by the window.
  #
  # Appended to the first prompt when the poller finds a burst in one pass. With
  # `follow_up: true` it is instead a message of its own, queued into a session the
  # burst already started — how the webhook folds a burst that arrives one message
  # per delivery (see #fold_slack_message_into_session).
  #
  # `permalinks` is passed in rather than resolved here: the caller needs the same
  # links for the human-message records, and each one costs a Slack API call.
  #
  # Two fields here are what people typed or chose, and each follows ITS OWN
  # placeholder (Trigger#render_appended_untrusted), the way the GitHub context block
  # follows {{title}}, {{labels}} and {{text}} separately (#50):
  #
  # - the message excerpts follow {{text}}, in one `messages` fence;
  # - the name Slack shows for whoever wrote them follows {{author}}, in one `author` fence.
  #
  # Keyed on {{text}} alone, as it was, a template writing {{text}} bare and
  # {{author|untrusted}} got the display names raw. One fence per field rather than
  # one per message, because a 25-message burst must not repeat the provenance note
  # 25 times.
  #
  # The name is written once for the whole note, not once per line: coalescing groups by
  # producer (#coalescing_author_key), so every message in a note comes from the same one.
  # `uniq` covers the case that survives that — a bot whose `username` varies from message to
  # message, which Slack allows both for a webhook integration (grouped on `bot_id`) and for an
  # app posting with a token (grouped on `user`, named from `username`). It reads every folded
  # message, not just the ones the list names: #get_author_name is memoized and a bot's name is a
  # field of the message, so the listing cap — which is there to bound permalink calls — must not
  # silently drop the name of whoever wrote message 26.
  #
  # Zimmer's own words stay outside both fences: the times, the permalinks, the
  # count of unlisted messages, and the channel name in the first sentence.
  def folded_messages_note(folded, trigger:, permalinks:, channel_name:, window:, follow_up: false)
    listed = folded.first(MAX_FOLDED_MESSAGES_LISTED)

    lines = listed.map do |message|
      link = permalinks[message]
      excerpt = message.text.to_s.gsub(/\s+/, " ").strip.truncate(FOLDED_MESSAGE_EXCERPT)
      at = slack_ts_to_time(message.ts).utc.strftime("%H:%M:%S UTC")

      "- #{at}: #{excerpt.presence || '(no text)'}#{link.present? ? " — #{link}" : ''}"
    end

    lines = [ trigger.render_appended_untrusted(lines.join("\n"), variable: "text", name: "messages") ]

    # A burst bigger than the cap is itself the news, so say the number rather
    # than quietly listing the first few. The unlisted ones are still recorded
    # against this session as human messages.
    if folded.length > listed.length
      lines << "- ...and #{folded.length - listed.length} more, not listed individually — read the channel."
    end

    names = folded.filter_map { |message| get_author_name(message).presence }.uniq
    authors = if names.any?
      trigger.render_appended_untrusted(names.join(", "), variable: "author")
    else
      # Slack named nobody, so there is nothing anyone chose to fence. Zimmer's own word.
      "(unknown)"
    end

    body = <<~BODY.strip
      Written by:
      #{authors}

      What they wrote:
      #{lines.join("\n")}
    BODY

    if follow_up
      return <<~NOTE.strip
        Another message landed in #{channel_name} within #{window}s of the one this session was started for, from the
        same author, so Zimmer folded it into this session rather than starting another. Treat it as part of the same
        event — the first message is not necessarily the whole story.

        #{body}
      NOTE
    end

    <<~NOTE.strip
      ---

      #{folded.length} more message#{'s' if folded.length != 1} landed in #{channel_name} within #{window}s of the one above, so
      Zimmer folded them into this session rather than starting one session each. Treat them as part
      of the same event and read all of them before deciding what to do — the first message is not
      necessarily the whole story.

      #{body}
    NOTE
  end

  # Fire +condition+'s trigger for +message+ and the messages folded into it, and return the
  # session, or nil when nothing was spawned.
  #
  # +via+ is "poll", "webhook" or "mcp_event_passive". A webhook or MCP-event fire always claims its
  # messages in TriggerEventClaim before it spawns; a poll fire does so while the webhook path is
  # switched on, and always for a passive-listening condition, which McpEvents::SlackPassive can
  # race whatever Slack's ingest mode is. Otherwise, with Slack on `poll`, the poller takes no lock
  # and lets no claim decide anything. The claim happens in the same transaction as the spawn, so a
  # message the other path already fired is not fired again, and a fire that raises releases its
  # claim with its rollback.
  #
  # A poll fire on `poll` claims as `poll_record`, never `poll`: Webhooks::IngestSummary reads a
  # `poll` claim as a message the Slack webhook missed. Where it takes no claim up front, it still
  # RECORDS one (`poll_record`) for every message a session was spawned for, after the spawn and in
  # the same transaction, with the session on it. Nothing reads that to decide anything; it is the
  # record of which messages this condition fired on, which is what compare_trigger_fires lines up
  # against another path's fires — an `mcp_event` trigger shadowing this one, say.
  #
  # +extra_metadata+ is merged into the spawned session's metadata: how a path that is not the
  # poller says so on the session (`slack_fire_path`).
  #
  # +rendered+ is a fire the caller already rendered (SlackEventJob does, before opening its own
  # transaction). Without one it is rendered here, still before the transaction.
  #
  # Raises whatever the spawn raises; the caller decides what a failure costs.
  def fire_slack_event(condition, message, channel_id:, dm:, via:, folded: [], rendered: nil, extra_metadata: {})
    trigger = condition.trigger
    candidates = [ message ] + folded
    return fire_slack_script(condition, candidates, channel_id: channel_id, dm: dm, via: via) if trigger.script_backed?

    webhook_on = Webhooks::Source.slack.webhook_enabled?
    claiming = via != "poll" || webhook_on || condition.passive_listen?
    # A trigger that has dropped something since this message was posted may have dropped this very one
    # off the webhook, so this claim is no evidence that the webhook missed it.
    dropped_since = trigger.last_dropped_at.present? && trigger.last_dropped_at >= slack_ts_to_time(message.ts)
    claim_via = via == "poll" && (!webhook_on || dropped_since) ? "poll_record" : via

    # Rendered before the transaction: it makes Slack API calls (permalinks, author names), and
    # those should not hold a transaction open.
    rendered ||= render_slack_fire(condition, candidates, channel_id: channel_id, dm: dm)
    # The Slack fast route (SlackFastRoute) decides here, outside the transaction, because it may ask
    # a model. A burst is left to the router: the fast route routes one message at a time.
    fast_route = prepare_fast_route(condition, message, channel_id, rendered, dm) if folded.empty?
    session = nil
    held = false
    turned_away = false
    fired = candidates

    # The spawn and the record commit together.
    #
    # Trigger#create_session! enqueues the agent job itself, and GoodJob's queue
    # is this same database — so without the transaction a worker could claim
    # the job and build the session's first prompt before the human's message
    # existed to be injected into it. That would drop the human's own words from
    # the one channel where a genuinely named human is the author. Every web-UI
    # path already records before it enqueues; this makes Slack agree.
    #
    # HumanMessageCapture takes its own savepoint and swallows its own errors,
    # so a capture failure still cannot take the spawn down with it.
    ActiveRecord::Base.transaction do
      if claiming
        # With both paths live, fires of one trigger can run at once: SlackEventJob runs several,
        # and the poller runs beside them. A fire inside a transaction gets no lock from
        # Trigger.with_spawn_lock, so it takes the transaction-scoped one — see
        # Trigger.lock_spawn_for_transaction!. Re-taking it inside a caller that already holds it
        # is a no-op.
        Trigger.lock_spawn_for_transaction!(trigger.id)

        keys = candidates.index_with { |candidate| TriggerEventClaim.slack_event_key(channel_id, candidate.ts) }
        won = TriggerEventClaim.claim!(
          condition, keys.values,
          via: claim_via, group_key: coalescing_group_key(message, channel_id), anchor_ts: message.ts
        )
        fired = candidates.select { |candidate| won.include?(keys[candidate]) }

        # Lost part of the group to the other path mid-flight: fire for what this path owns, so
        # nothing the other path already answered is announced twice. Every link and name it
        # needs was resolved by the first render and is memoized, so this makes no Slack call.
        if fired.any? && fired.size != candidates.size
          rendered = render_slack_fire(condition, fired, channel_id: channel_id, dm: dm)
        end
      end

      # Delivered by another trigger since this one looked (#answers_operator_dm?).
      answered = fired.sort_by { |candidate| candidate.ts.to_s }.select { |candidate| delivered_as_answer?(candidate, channel_id, dm) }
      if answered.any?
        fired -= answered
        rendered = render_slack_fire(condition, fired, channel_id: channel_id, dm: dm) if fired.any?
      end

      if fired.any?
        # With the fast route on, a thread reply may also be queued into the session it is for, and
        # the router this starts is told so (the note) and checks it.
        session = SlackFastRoute.fire(fast_route, trigger: trigger) do |fast_route_note|
          trigger.create_session!(
            prompt: [ rendered.prompt, fast_route_note ].compact.join("\n\n"),
            session_metadata: SlackOutageMarker.source_metadata(
              channel_id: channel_id, message_ts: rendered.head.ts,
              event_type: condition.event_type, thread_ts: rendered.head.try(:thread_ts)
            ).merge(extra_metadata.to_h.stringify_keys)
          )
        end

        # The fire that opens a burst gets the notice about it, not a session for its messages, so
        # those are held like the ones after it. The digest records the human's words and the claims
        # against itself. Pointing the claims at the notice would make it the open group a later
        # message is folded into (TriggerEventClaim.open_group), and the notice answers no messages.
        burst_notice = session&.metadata.to_h["burst_notice"].present?
        # A re-used session is returned even when it did not take the message. It is not this
        # message's session, so nothing is claimed for it or recorded on it.
        turned_away = session.present? && trigger.last_follow_up_turned_away?
        session = nil if turned_away
        held = burst_notice || (session.nil? && held_by_burst?(trigger) && !releases_unspawned_claims?(via))
        hold_for_burst_digest!(condition, rendered, channel_id: channel_id, dm: dm) if held

        if session && !burst_notice
          # We record the human's OWN words, never the rendered prompt: `prompt`
          # is the trigger's prompt_template with the message interpolated into
          # it, and the template is written by whoever configured the trigger,
          # not by the person who just spoke. Recording the rendered text would
          # attribute machine-written instructions to a human.
          #
          # Resolution goes through the Slack user ID map, so a message from an
          # allow-listed account that maps to no configured human records nothing
          # — `user_allowed?` says "may fire this trigger", which is not the same
          # claim as "is one of the named humans".
          #
          # A folded message gets its own record against the same session, for the
          # same reason its link is in the prompt: coalescing decides how many
          # SESSIONS a burst produces, and it must not decide whose words are on
          # the record. Without this, the second and later messages of a burst
          # would lose their human author entirely.
          rendered.messages.each do |captured|
            record_slack_words(session, captured, channel_id: channel_id, dm: dm,
              channel_name: rendered.channel_name, permalink: rendered.permalink_for(captured))
          end

          fired_keys = fired.map { |fired_message| TriggerEventClaim.slack_event_key(channel_id, fired_message.ts) }
          if claiming
            TriggerEventClaim.attach_session!(condition, fired_keys, session)
          else
            TriggerEventClaim.claim!(
              condition, fired_keys,
              via: "poll_record", group_key: coalescing_group_key(message, channel_id), anchor_ts: message.ts, session_id: session.id
            )
          end
        elsif session.nil? && (releases_unspawned_claims?(via) || (turned_away && !held))
          # A message a re-used session did not take has not been handled, and one the passive push
          # spawned nothing for is the poller's to decide. Either way the claims go back, and the
          # poller, which owns the cursors, takes the messages it has not passed yet at its next pass.
          TriggerEventClaim.where(
            trigger_condition_id: condition.id,
            event_key: fired.map { |fired_message| TriggerEventClaim.slack_event_key(channel_id, fired_message.ts) }
          ).delete_all
        end
      end
    end

    if fired.empty?
      Rails.logger.info "#{slack_log_tag} Condition #{condition.id} already settled message #{message.ts}" \
                        "#{" (+#{folded.length} coalesced)" if folded.any?} — the other delivery path claimed it first; skipping"
      return nil
    end

    head = rendered.head
    folded_count = rendered.folded.length

    # Burst control can suppress the spawn (see Trigger::BURST_WINDOW). The message is not retried:
    # the poller advances the condition's cursor to the newest message it fetched whatever each
    # message produced, and replaying a burst message by message would spawn the very sessions the
    # cap exists to prevent. It was held above instead, and Triggers::BurstDigest starts one session
    # for everything held once the burst ends.
    #
    # `skip_if_pending_session` DROPS the message outside a burst: a session this trigger already
    # spawned is still queued, so the message it would have spawned a second session for is covered
    # by that one.
    #
    # The MCP-event push for passive listening is the exception (#releases_unspawned_claims?): it
    # runs ahead of the poller, so it gives the message back rather than settling it, and the
    # poller's own fire, which asks burst control and the pending session again, decides.
    if session.nil?
      reason = if turned_away then trigger.last_fire_drop_explanation
      elsif trigger.last_fire_skipped_for_pending_session? then "session #{trigger.last_fire_pending_session.id} is still pending"
      else "burst-suppressed"
      end
      outcome = if releases_unspawned_claims?(via) then "leaving it to the poller"
      elsif held then "holding it for the session that starts when the burst ends"
      else "dropping it"
      end
      # A held message has a session coming. A dropped one does not, and one left to the poller is
      # acknowledged by the poller's own fire, so neither is acknowledged here.
      acknowledge_slack_messages(condition, rendered.messages, channel_id: channel_id) if held
      Rails.logger.info "#{slack_log_tag} Trigger #{trigger.id} spawned nothing for message #{head.ts}#{" (+#{folded_count} coalesced)" if folded_count.positive?} (#{reason}) — #{outcome}"
      return nil
    end

    condition.update!(last_triggered_at: Time.current)
    acknowledge_slack_messages(condition, rendered.messages, channel_id: channel_id)

    coalesced = folded_count.positive? ? " (coalescing #{folded_count} further message(s) that landed within #{trigger.effective_coalesce_window_seconds}s)" : ""
    Rails.logger.info "#{slack_log_tag} Created session #{session.id} for trigger #{trigger.id} from #{dm ? 'DM' : 'channel'} message #{head.ts}#{coalesced}"
    session
  end

  # A script trigger's fire: one run per message. A burst is not folded into one, because
  # what folding saves is sessions. Each message is claimed whichever path found it, in the
  # transaction that queues its run, so it runs the script once.
  #
  # The poller's cursor moves past a message whatever came of it, so one over the trigger's
  # cap is lost, and written down as that. Returns nil: there is no session.
  def fire_slack_script(condition, messages, channel_id:, dm:, via:)
    trigger = condition.trigger
    # See TriggerEventClaim::VIA: with no webhook running, a `poll` claim would read as one it missed.
    claim_via = via == "poll" && !Webhooks::Source.slack.webhook_enabled? ? "poll_record" : via
    messages.sort_by { |message| message.ts.to_s }.each do |message|
      # Before the transaction: it makes Slack API calls.
      event = slack_script_event(condition, message, channel_id: channel_id, dm: dm)
      outcome = ActiveRecord::Base.transaction do
        Trigger.lock_spawn_for_transaction!(trigger.id)
        key = TriggerEventClaim.slack_event_key(channel_id, message.ts)
        next :claimed_elsewhere if TriggerEventClaim.claim!(condition, [ key ], via: claim_via).empty?

        fired = ScriptRuns::Fire.call(condition: condition, event: event)
        fired.settled? ? condition.update!(last_triggered_at: Time.current) : trigger.record_script_drop!
        fired.outcome
      end
      acknowledge_slack_messages(condition, [ message ], channel_id: channel_id) if outcome == :queued
      Rails.logger.info "#{slack_log_tag} Script trigger #{trigger.id} for message #{message.ts} via #{via}: #{outcome}"
    end
    nil
  end

  def slack_script_event(condition, message, channel_id:, dm:)
    {
      "type" => "slack", "event_type" => condition.event_type, "channel_id" => channel_id,
      "channel" => dm ? "DM" : (condition.channel_name.presence || resolve_channel_name(channel_id)),
      "message_ts" => message.ts, "thread_ts" => message.thread_ts.presence || message.ts,
      "author_id" => message.user, "author" => get_author_name(message),
      "text" => message.text.to_s, "link" => get_message_permalink(channel_id, message.ts)
    }
  end

  # The condition's opt-in reaction on messages a session has, or will have
  # (SlackAcknowledgementJob). Makes no Slack call here.
  def acknowledge_slack_messages(condition, messages, channel_id:)
    SlackAcknowledgementJob.acknowledge(condition, channel_id: channel_id, timestamps: messages.map(&:ts))
  end

  # Whether a fire through +via+ that spawned nothing gives its claims back. Only the passive push
  # (McpEvents::SlackPassive) does: the poller has not reached its messages yet, so keeping the claim
  # would lose a message the poller would have fired. The Slack webhook keeps its claim: it is built
  # to replace the poller (webhook_with_poll_fallback is the step before `webhook`, where no poller
  # runs), so its decision is final: a message it held for the burst's digest is not also replayed
  # one pass later.
  def releases_unspawned_claims?(via)
    via == McpEvents::SlackPassive::CLAIM_VIA
  end

  # Whether a fire that delivered nothing did so during a burst, so its message is held. The cap is
  # not always the reason given: `skip_if_pending_session` and a busy re-used session are both met
  # before it. The message is held all the same, because the burst notice has promised that every
  # message in the burst that got no session is.
  def held_by_burst?(trigger)
    trigger.last_fire_burst_suppressed? || turned_away_during_burst?(trigger) ||
      (trigger.last_fire_skipped_for_pending_session? && burst_open?(trigger))
  end

  def turned_away_during_burst?(trigger)
    trigger.last_follow_up_turned_away? && burst_open?(trigger)
  end

  # Read fresh: another process may have opened the burst since this trigger was loaded.
  def burst_open?(trigger) = Trigger.find(trigger.id).bursting?

  # Hold every message of a fire that burst control started no session for. In the fire's own
  # transaction, so the decision and the record of it commit together.
  def hold_for_burst_digest!(condition, rendered, channel_id:, dm:)
    now = Time.current
    HeldSlackMessage.hold!(rendered.messages.map do |message|
      {
        trigger_id: condition.trigger_id,
        trigger_condition_id: condition.id,
        channel_id: channel_id,
        channel_name: (rendered.channel_name unless dm),
        message_ts: message.ts.to_s,
        thread_ts: message.try(:thread_ts).presence&.to_s,
        event_type: condition.event_type,
        dm: dm,
        author_id: message.user.presence,
        attributable: attributable_slack_author(message, channel_id, dm).present?,
        author_name: get_author_name(message),
        permalink: rendered.permalink_for(message),
        text: message.text.to_s,
        posted_at: slack_ts_to_time(message.ts),
        created_at: now,
        updated_at: now
      }
    end)
  end

  # What the Slack fast route needs of +message+, read off the render that already resolved its link
  # and its author's name.
  def prepare_fast_route(condition, message, channel_id, rendered, dm)
    # A delivery records its author (SlackFastRoute::Delivery.enqueue!).
    return nil if misattributable?(message, channel_id, dm)

    SlackFastRoute.prepare(
      trigger: condition.trigger,
      message: SlackFastRoute::Message.new(
        channel_id: channel_id,
        ts: message.ts.to_s,
        thread_ts: message.try(:thread_ts).presence&.to_s,
        text: message.text.to_s,
        author_id: message.try(:user).presence,
        author_name: get_author_name(message),
        permalink: rendered.head_permalink,
        channel_name: rendered.channel_name,
        event_type: condition.event_type
      )
    )
  end

  # The prompt for one fire: the trigger's template rendered from the first message, plus — for
  # a coalesced group — the note naming every message folded into it.
  def render_slack_fire(condition, messages, channel_id:, dm:)
    trigger = condition.trigger
    head, *folded = messages

    permalink = get_message_permalink(channel_id, head.ts)
    channel_name = dm ? "DM" : (condition.channel_name.presence || resolve_channel_name(channel_id))

    # {{text}}, {{author}} and {{channel}} are what a person typed or named. The
    # identifiers after them are what this pass read off Slack's own fields — the
    # conversation it asked for, and the message's ts, thread and user — so a
    # template can give the agent the place to act without it trusting the text
    # (Trigger::TRUSTED_IDENTIFIER_FORMATS). {{thread_ts}} is the thread to reply
    # into: the parent's ts for a reply, the message's own ts for a top-level one.
    prompt = trigger.interpolate_prompt(
      link: permalink,
      text: head.text || "",
      author: get_author_name(head),
      channel: channel_name,
      channel_id: channel_id,
      message_ts: head.ts,
      thread_ts: head.thread_ts.presence || head.ts,
      author_id: head.user
    )

    # The messages this one is standing in for. Appended AFTER interpolation, not
    # through a template variable: a trigger's template is written by whoever
    # configured it and cannot be expected to mention a burst, and the one thing
    # that must never happen is a folded message going unmentioned.
    # Resolved once, here, because the same links are wanted twice: in the note
    # below and on the human-message records. Only the ones the note will list
    # are resolved — past that cap the note gives a count instead, and a link per
    # message would be a Slack API call per message for text nobody reads.
    folded_permalinks = folded.first(MAX_FOLDED_MESSAGES_LISTED).index_with do |folded_message|
      get_message_permalink(channel_id, folded_message.ts)
    end

    if folded.any?
      prompt = [
        prompt,
        folded_messages_note(
          folded,
          trigger: trigger,
          permalinks: folded_permalinks,
          channel_name: dm ? "this DM" : "##{channel_name}",
          window: trigger.effective_coalesce_window_seconds
        )
      ].join("\n\n")
    end

    RenderedFire.new(
      prompt: prompt, head: head, folded: folded,
      head_permalink: permalink, folded_permalinks: folded_permalinks, channel_name: channel_name
    )
  end

  # A Slack `ts` is an epoch-seconds string with a microsecond suffix
  # ("1717171717.123456"). Falls back to now when it is missing or unparseable —
  # a slightly-off timestamp on a real human message beats dropping the event.
  def slack_ts_to_time(ts)
    seconds = ts.to_s.to_f
    return Time.current if seconds <= 0

    Time.zone.at(seconds)
  end

  # The message's Slack link, or nil when Slack won't give us one.
  #
  # Degrading rather than raising, for the same reason #get_author_name and
  # #resolve_channel_name do: every caller of #process_message advances its cursor
  # past this message whether or not a session came out of it, so an exception
  # escaping here does not defer the message — it deletes it. A prompt missing its
  # link is a worse prompt; a trigger that silently never fires is a lost message.
  #
  # Memoized per message for the life of the job, so a fire re-rendered after losing part of
  # its group to the other path asks Slack for nothing it already asked for.
  def get_message_permalink(channel_id, message_ts)
    @permalink_cache ||= {}
    key = [ channel_id, message_ts ]
    return @permalink_cache[key] if @permalink_cache.key?(key)

    @permalink_cache[key] = begin
      SlackService.get_message_permalink(channel_id, message_ts)
    rescue SlackService::SlackError => e
      Rails.logger.warn "#{slack_log_tag} No permalink for #{message_ts} in #{channel_id}: #{e.message}"
      nil
    end
  end

  def resolve_channel_name(channel_id)
    @channel_name_cache ||= {}
    @channel_name_cache[channel_id] ||= begin
      SlackService.get_channel(channel_id)&.name || channel_id
    rescue SlackService::SlackError
      channel_id
    end
  end

  def get_author_name(message)
    # For bot messages, use the bot's username or name
    if message.bot_id.present?
      return message.username || message.bot_profile&.name || "Bot"
    end

    return "Unknown" if message.user.blank?

    # Memoized per user for the life of the job, for the same reason as #get_message_permalink.
    @author_name_cache ||= {}
    @author_name_cache[message.user] ||= SlackService.get_user_name(message.user)
  rescue SlackService::SlackError
    message.user
  end

  # ── Passive listening ───────────────────────────────────────────────────────
  #
  # What decides that a message continues a conversation Zimmer is in. SlackTriggerPollerJob applies
  # these to what it reads, and McpEvents::SlackPassive to what an MCP server pushes, so the two
  # paths cannot disagree about which messages a passive condition fires on.

  # Whether Zimmer has posted in a channel recently enough for that channel's
  # top-level messages to count as continuing a conversation it is part of.
  def channel_engaged?(bot_activity_ts)
    return false if bot_activity_ts.blank?

    bot_activity_ts.to_f >= SlackTriggerPollerJob::CHANNEL_ENGAGEMENT_WINDOW.ago.to_f
  end

  # Whether Zimmer's own posts in this channel count as being in a conversation.
  #
  # They don't in the alert channel. Zimmer does not post there itself — the obs
  # pipeline's incoming webhook does — and a machine-posted page would otherwise
  # mark the channel engaged and turn the whole engagement window of it into a
  # session per message, in the one channel guaranteed to be noisy when things are
  # going wrong. Threads are unaffected: if Zimmer actually replied in a thread there,
  # that IS a conversation and passive_listen_thread still follows it.
  def engagement_channel?(channel_id)
    channel_id != alert_channel_id
  end

  def alert_channel_id
    return @alert_channel_id if defined?(@alert_channel_id)

    @alert_channel_id = SlackService.alert_channel_id
  end

  # The oldest a reply may be and still fire, given the baseline passive listening
  # has for a thread.
  #
  # Two baselines reach here and both can be arbitrarily stale. First sight of a
  # thread falls back to the CHANNEL cursor, which tracks top-level messages — in a
  # channel whose conversation lives in threads that is weeks old. And a thread's
  # OWN cursor is only as fresh as its last re-check, which the recheck rotation
  # bounds per sweep but nothing bounds across a gap: a deploy, a long outage, or a
  # thread that was starved by the truncation #rotating_recheck_slice replaces can
  # all leave a cursor months behind. Firing on the whole gap would spawn a session
  # per accumulated reply, on messages nobody is waiting for an answer to any more.
  #
  # Clamping to THREAD_BACKFILL_HORIZON means meeting a thread late costs at most a
  # day of catch-up instead of the whole backlog, whichever way it was met. It
  # bounds the backfill only: a thread re-checked at the ordinary cadence sits far
  # inside the clamp, so replies in it fire however old the THREAD is.
  def backfill_baseline(baseline_ts)
    [ baseline_ts, format("%.6f", SlackTriggerPollerJob::THREAD_BACKFILL_HORIZON.ago.to_f) ].max_by(&:to_f)
  end

  # Whether a message may fire a passive-listening condition, given that the
  # conversation it belongs to already qualifies.
  #
  # No bot fires passively — not Zimmer, not anyone else's app. bot_mention accepts
  # other apps because an @mention is an explicit request; a passive listener firing
  # on every CI notification that lands in a thread it once replied to is precisely
  # the noise passive listening must not make. Messages with no user (legacy
  # webhooks) have no identity to check the allow-list against, and message
  # subtypes that aren't somebody talking — joins, topic changes, edits — never
  # count as a conversation continuing.
  #
  # An @mention never fires passively either, on EITHER passive event type. A
  # mention posted inside a thread Zimmer is in is both a mention and a reply in a
  # participated thread, and a mention in an engaged channel is both a mention and a
  # top-level message there — so without this, one Slack message spawned two
  # concurrent sessions on identical text, one per matching trigger. Mentions belong
  # to bot_mention, which exists to catch being addressed directly; the passive
  # types own everything else.
  #
  # The exclusion is unconditional, and does NOT check that some bot_mention
  # condition would in fact pick the message up — conditions are polled
  # independently, and one cannot see the others. So a deployment hears nothing when
  # @mentioned if it has no bot_mention condition, if its bot_mention condition is
  # disabled or scoped to a different channel, or if its allow-lists diverge (they
  # are per-condition). That is the intended division of labour rather than an
  # oversight — being addressed directly is what bot_mention is for — but it is a
  # silent drop, so it is logged.
  def passive_candidate?(condition, message, bot_id)
    return false if message.user.blank?
    return false if message.user == bot_id
    return false if message.bot_id.present?
    return false if SlackTriggerPollerJob::PASSIVE_IGNORED_SUBTYPES.include?(message.subtype)

    if mentions_bot?(message, bot_id)
      Rails.logger.info "#{slack_log_tag} Message #{message.ts} mentions the bot — left to " \
                        "bot_mention rather than fired passively by condition #{condition.id}"
      return false
    end

    condition.user_allowed?(message.user)
  end

  # ── One message at a time ───────────────────────────────────────────────────

  # Fire +condition+ for one +message+, or fold it into the session its burst already started —
  # how a path that sees a burst one message per delivery still makes it one session. SlackEventJob
  # (via "webhook") and McpEvents::SlackPassive (via "mcp_event_passive") come through here.
  #
  # Every Slack API call this needs — the permalink, the author's name, the channel's — is made
  # here, before the transaction, so a rate-limited Slack holds no transaction, no pooled
  # connection and no lock while it retries.
  #
  # Inside, the trigger's spawn lock comes first (Trigger.lock_spawn_for_transaction!). The
  # `triggers` queue runs several of these at once, and the lock makes each fire of one trigger
  # see what the previous one committed: a burst's second message finds the first one's session
  # to fold into, and skip_if_pending_session sees a session another delivery just spawned.
  #
  # A reply to a DM a session sent the operator goes to that session instead (#answers_operator_dm?).
  #
  # Returns the session fired, :folded, :answered, or nil (claimed already, or nothing spawned).
  def deliver_slack_message(condition, message, channel_id:, dm:, via:, extra_metadata: {})
    return :answered if answers_operator_dm?(condition, message, channel_id: channel_id, dm: dm, via: via)

    trigger = condition.trigger
    return fire_slack_script(condition, [ message ], channel_id: channel_id, dm: dm, via: via) if trigger.script_backed?

    window = trigger.effective_coalesce_window_seconds
    group_key = coalescing_group_key(message, channel_id) if window.positive?

    rendered = render_slack_fire(condition, [ message ], channel_id: channel_id, dm: dm)
    fold_note = if group_key
      folded_messages_note(
        [ message ],
        trigger: trigger,
        permalinks: { message => rendered.head_permalink },
        channel_name: dm ? "this DM" : "##{rendered.channel_name}",
        window: window,
        follow_up: true
      )
    end

    outcome = nil
    ActiveRecord::Base.transaction do
      Trigger.lock_spawn_for_transaction!(trigger.id)

      if delivered_as_answer?(message, channel_id, dm)
        outcome = :answered
        next
      end

      if group_key
        group = TriggerEventClaim.open_group(condition, group_key, message.ts, window)
        target = Session.find_by(id: group.session_id) if group

        # A session that cannot take a follow-up cannot take the message, so the message opens a
        # group of its own instead of vanishing into a queue nothing will drain.
        if target&.accepts_follow_up?
          outcome = fold_slack_message_into_session(condition, message, channel_id: channel_id, group: group,
            session: target, dm: dm, rendered: rendered, note: fold_note, via: via)
          next
        end
      end

      outcome = fire_slack_event(condition, message, channel_id: channel_id, dm: dm, via: via, rendered: rendered,
        extra_metadata: extra_metadata)
    end
    outcome
  end

  # Deliver +message+ to the session whose `send_operator_dm` it answers, and say whether that
  # settled it (OperatorDmReplyDelivery). Slack is asked for the message again: neither a webhook's
  # event nor the poller's copy is what an approval is recorded from. False leaves the message to be
  # fired as any other, which is also what a failure here does.
  def answers_operator_dm?(condition, message, channel_id:, dm:, via:)
    return false unless operator_dm_reply?(message, channel_id, dm)

    copy = operator_dm_reply_copy(message, channel_id)
    answer = OperatorDmReplyDelivery.prepare(copy)
    key = TriggerEventClaim.slack_event_key(channel_id, message.ts)
    claim_via = via == "poll" && !Webhooks::Source.slack.webhook_enabled? ? "poll_record" : via
    session = nil
    ActiveRecord::Base.transaction do
      won = TriggerEventClaim.claim!(condition, [ key ], via: claim_via)
      session = OperatorDmReply.claim_message!(channel_id, message.ts)
      # A message this condition had already claimed was either delivered, or fired.
      session ||= OperatorDmReplyDelivery.deliver!(answer, condition: condition) if answer && won.any?
      raise ActiveRecord::Rollback if session.nil?

      TriggerEventClaim.attach_session!(condition, [ key ], session)
    end
    acknowledge_slack_messages(condition, [ message ], channel_id: channel_id) if session
    session.present?
  rescue => e
    Rails.logger.warn "#{slack_log_tag} Could not deliver #{channel_id}/#{message.ts} as a reply to an operator DM: " \
                      "#{e.class}: #{e.message} — routing it instead"
    false
  end

  def operator_dm_reply?(message, channel_id, dm)
    dm && slack_reply?(message) && OperatorDm.asked_in(channel_id, message.thread_ts).present?
  end

  # Slack's own copy of a reply to a session's DM, or nil. Asked for once per job, however many
  # conditions hear the message.
  def operator_dm_reply_copy(message, channel_id)
    @operator_dm_reply_copies ||= {}
    key = [ channel_id, message.ts ]
    return @operator_dm_reply_copies[key] if @operator_dm_reply_copies.key?(key)

    @operator_dm_reply_copies[key] = begin
      McpEvents::SlackMessage.read_back(channel_id, message.ts, thread_ts: message.thread_ts,
        delays: McpEvents::SlackMessage::OPERATOR_DM_RETRY_DELAYS)
    rescue SlackService::SlackError => e
      Rails.logger.warn "#{slack_log_tag} Could not read #{channel_id}/#{message.ts} back from Slack: #{e.class}: #{e.message}"
      nil
    end
  end

  # Whether another trigger delivered +message+ to the session whose DM it answers. Call it inside
  # the transaction that routes the message: it also keeps every other trigger from delivering it
  # until that commits.
  def delivered_as_answer?(message, channel_id, dm)
    operator_dm_reply?(message, channel_id, dm) && OperatorDmReply.claim_message!(channel_id, message.ts).present?
  end

  # The Slack user whose own words +message+ is, or nil: software's, a system line's and an edited
  # message's are nobody's (McpEvents::SlackMessage#attributable_author_id). A reply to a session's
  # DM may be an approval, so there Slack's own copy has to name the same author.
  def attributable_slack_author(message, channel_id, dm)
    return nil if %i[bot_id app_id edited].any? { |field| message.try(field).present? }
    return nil unless McpEvents::SlackMessage::AUTHORED_SUBTYPES.include?(message.try(:subtype).presence)

    author = message.try(:user).presence
    return author unless author && operator_dm_reply?(message, channel_id, dm)

    author if operator_dm_reply_copy(message, channel_id)&.attributable_author_id == author
  end

  # Whether +message+ carries a known person's id on words that cannot be called theirs.
  def misattributable?(message, channel_id, dm)
    attributable_slack_author(message, channel_id, dm).nil? && User.for_slack_user_id(message.try(:user)).present?
  end

  # Record +message+ on +session+ as its author's words. When it names a known person and cannot be
  # called theirs, the session is marked as one whose author was not established, so that its empty
  # record is not read as nobody having spoken.
  def record_slack_words(session, message, channel_id:, dm:, channel_name:, permalink:)
    return McpEvents::HumanCapture.mark_incomplete!(session) if misattributable?(message, channel_id, dm)

    HumanMessageCapture.record_slack_message(
      session: session,
      slack_user_id: attributable_slack_author(message, channel_id, dm),
      content: message.text.to_s,
      entry_point: dm ? "slack.dm" : "slack.channel_message",
      slack_channel: channel_name,
      slack_permalink: permalink,
      occurred_at: slack_ts_to_time(message.ts)
    )
  end

  # Queue +message+ into +session+ as a note naming it, the way the poller names a folded message
  # in the first prompt. Returns :folded, or nil when the message was already claimed.
  #
  # A queued message rather than an edit to the prompt: the session may already be running, and
  # the queue is the one sanctioned way to hand it something new. It drains at the next turn
  # boundary, or at once if the session is idle, and Sessions::ArchiveGuard refuses to archive a
  # session over a message still in it — so the session cannot finish without reading this.
  def fold_slack_message_into_session(condition, message, channel_id:, group:, session:, dm:, rendered:, note:, via:)
    won = TriggerEventClaim.claim!(
      condition, [ TriggerEventClaim.slack_event_key(channel_id, message.ts) ],
      via: via, group_key: group.group_key, anchor_ts: group.anchor_ts, session_id: session.id
    )
    # A redelivery, or a message the other path already fired.
    return nil if won.empty?

    session.lock!
    session.enqueued_messages.create!(
      content: note,
      position: Sessions::QueueTail.next_position!(session),
      status: "pending",
      source_context: TurnSource.for_genesis(SessionGenesis::SLACK).to_h
    )

    record_slack_words(session, message, channel_id: channel_id, dm: dm,
      channel_name: rendered.channel_name, permalink: rendered.head_permalink)

    acknowledge_slack_messages(condition, [ message ], channel_id: channel_id)

    Rails.logger.info "#{slack_log_tag} Folded message #{message.ts} into session #{session.id} for trigger " \
                      "#{condition.trigger_id}: same author as the message that opened the group at #{group.anchor_ts}, " \
                      "within #{condition.trigger.effective_coalesce_window_seconds}s"
    :folded
  end
end
