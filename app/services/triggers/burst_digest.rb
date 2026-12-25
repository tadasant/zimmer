# frozen_string_literal: true

module Triggers
  # Starts the one session that answers for the Slack messages a trigger held during a burst
  # (HeldSlackMessage), once the burst is over.
  #
  # One session, never one per message: starting a session each would be the flood the cap stopped.
  # The session's prompt is the trigger's own template rendered from the first held message, with a
  # note after it listing every one, the way a coalesced group is listed
  # (SlackTriggerFiring#folded_messages_note). Unlike a coalesced group the messages can have
  # different authors and channels, so the note says who wrote each and where to answer it.
  #
  # The fire skips burst control. It has to: with a low cap, counting it could open a burst of its
  # own and hold the messages again. It adds at most one session per burst, and a burst lasts at
  # least Trigger::BURST_COOLDOWN.
  #
  # Nothing is marked delivered unless a session took it. A fire that raises rolls back, and one that
  # starts nothing (skip_if_pending_session, a re-used session that cannot take it yet) rolls back
  # too. Either way the messages stay held and the next run tries again, every minute if it has to, so
  # a try that delivers nothing must leave no trace: not a fire time, not a missed fire.
  class BurstDigest
    # How many messages the note lists. An hour-long storm can hold thousands, and a prompt has to
    # leave the session room to work. Past this the note says how many it left out and where they
    # are, and the trigger page and /supervisor list them.
    MAX_LISTED = 200

    # Start a session for every trigger with held messages whose burst is over. One trigger's failure
    # is reported and does not stop the others. Returns the sessions started.
    def self.run
      due_trigger_ids.filter_map do |trigger_id|
        new(trigger_id).deliver
      rescue => e
        Rails.logger.error "[Triggers::BurstDigest] Could not start a session for the messages trigger #{trigger_id} " \
                           "held during a burst: #{e.class}: #{e.message}. They are still held; the next run retries"
        ErrorReporter.report_exception(
          e,
          context: {
            title: "Burst digest failed to start",
            source: "Triggers::BurstDigest",
            details: "Trigger #{trigger_id} holds Slack messages from a burst that has ended, and starting their " \
                     "session failed. The messages are still held and are retried every minute.",
            trigger_id: trigger_id
          }
        )
        nil
      end
    end

    # A disabled or failed trigger starts nothing, so its messages wait until it is enabled again.
    # Read without a lock; #deliver asks again under one.
    def self.due_trigger_ids
      Trigger.where(id: HeldSlackMessage.undelivered.select(:trigger_id), status: "enabled").reject(&:bursting?).map(&:id)
    end
    private_class_method :due_trigger_ids

    def initialize(trigger_id)
      @trigger_id = trigger_id
    end

    # The session that took the held messages, or nil when there was nothing to do yet.
    def deliver
      session = nil
      # Outside the transaction, because it reports a missing catalog name once and remembers that it
      # did. #create_session! would do both inside, and a rollback would forget only the second.
      Trigger.find_by(id: @trigger_id)&.heal_catalog_references!

      ActiveRecord::Base.transaction do
        # The spawn lock, then the re-used session's row, then the trigger's: the order any fire
        # into a re-used session takes the two rows (Trigger#follow_up_session!), so this cannot
        # deadlock with one. With the trigger's row held, every message suppressed so far is
        # committed and visible, and no fire can open a burst until this commits.
        Trigger.lock_spawn_for_transaction!(@trigger_id)
        reused_id = lock_reused_session
        @trigger = Trigger.lock.find_by(id: @trigger_id)
        next if @trigger.nil? || !@trigger.enabled? || @trigger.bursting?
        # Repointed between the two locks: the next run locks the right session.
        next if reused_id != reused_session_id(@trigger)

        messages = @trigger.held_slack_messages.undelivered.oldest_first.includes(:trigger_condition).to_a
        next if messages.empty?

        fired = @trigger.create_session!(
          prompt: prompt_for(messages), session_metadata: metadata_for(messages), burst_digest: true
        )
        raise ActiveRecord::Rollback if fired.nil? || %i[dropped skipped_pending_exists].include?(@trigger.last_follow_up_status)

        settle!(messages, fired)
        session = fired
      end

      if session
        Rails.logger.info "[Triggers::BurstDigest] Session #{session.id} takes the Slack messages trigger #{@trigger_id} held during a burst"
      end
      session
    end

    private

    def lock_reused_session
      id = reused_session_id(Trigger.find_by(id: @trigger_id))
      Session.lock.find_by(id: id) if id
      id
    end

    def reused_session_id(trigger)
      trigger.last_session_id if trigger&.reuse_session
    end

    def metadata_for(messages)
      head = messages.first
      SlackOutageMarker.source_metadata(
        channel_id: head.channel_id, message_ts: head.message_ts, event_type: head.event_type, thread_ts: head.thread_ts
      ).merge("burst_digest" => true, "burst_digest_message_count" => messages.size)
    end

    # Everything a Slack fire records about a message it started a session for, once per message.
    def settle!(messages, session)
      now = Time.current

      messages.each do |message|
        # As SlackTriggerFiring#record_slack_words: a known person's id on words that cannot be called theirs.
        unless message.attributable?
          McpEvents::HumanCapture.mark_incomplete!(session) if User.for_slack_user_id(message.author_id)
          next
        end

        HumanMessageCapture.record_slack_message(
          session: session,
          slack_user_id: message.author_id,
          content: message.text.to_s,
          entry_point: message.dm? ? "slack.dm" : "slack.channel_message",
          slack_channel: message.dm? ? "DM" : message.channel_name,
          slack_permalink: message.permalink,
          occurred_at: message.posted_at
        )
      end

      messages.group_by(&:trigger_condition).each do |condition, held|
        next if condition.nil?

        keys = held.map(&:event_key)
        TriggerEventClaim.claim!(condition, keys, via: "poll_record", session_id: session.id)
        TriggerEventClaim.attach_session!(condition, keys, session)
        condition.update_columns(last_triggered_at: now)
      end

      HeldSlackMessage.where(id: messages.map(&:id)).update_all(session_id: session.id, delivered_at: now, updated_at: now)
    end

    def prompt_for(messages)
      head = messages.first
      prompt = @trigger.interpolate_prompt(
        link: head.permalink,
        text: head.text.to_s,
        author: head.author_name,
        channel: head.dm? ? "DM" : head.channel_name,
        channel_id: head.channel_id,
        message_ts: head.message_ts,
        thread_ts: head.reply_thread_ts,
        author_id: head.author_id
      )
      [ prompt, note_for(messages) ].join("\n\n")
    end

    # Each field a person typed follows its own placeholder, in one fence per field, as in
    # SlackTriggerFiring#folded_messages_note. The numbers tie a name to its messages across the two.
    def note_for(messages)
      listed = messages.first(MAX_LISTED)
      unlisted = messages.drop(MAX_LISTED)
      lines = listed.each_with_index.map { |message, index| "#{index + 1}. #{line_for(message)}" }
      authors = listed.each_with_index
        .group_by { |message, _| message.author_name.presence || "(unknown)" }
        .map { |name, entries| "#{entries.map { |_, index| index + 1 }.join(', ')}: #{name}" }

      count = messages.size
      <<~NOTE.strip
        ---

        This session answers for #{count == 1 ? 'a Slack message' : "#{count} Slack messages"} Zimmer held during a burst. The trigger went over its
        cap, so Zimmer stopped starting sessions, held the messages it had not started one for, and
        started this single session now that the burst is over. The message above is the first of them.

        Treat every message listed here as if it had fired this trigger itself. Different people may
        have written them about different things, so do not assume they are one event, and answer each
        in its own thread. They waited for the burst to end, so check whether each one has been dealt
        with since before you act on it. A separate burst-notice session was asked to find out what
        caused the volume.

        Who wrote which:
        #{@trigger.render_appended_untrusted(authors.join("\n"), variable: "author")}

        #{count == 1 ? 'The message:' : 'All of them, oldest first:'}
        #{[ @trigger.render_appended_untrusted(lines.join("\n"), variable: "text", name: "messages"), unlisted_line(unlisted) ].compact.join("\n")}
      NOTE
    end

    def line_for(message)
      excerpt = message.text.to_s.gsub(/\s+/, " ").strip.truncate(SlackTriggerFiring::FOLDED_MESSAGE_EXCERPT)
      where = "channel_id #{message.channel_id}, thread_ts #{message.reply_thread_ts}"
      "#{stamp(message)} in #{message.channel_label}: #{[ excerpt.presence || '(no text)', message.permalink.presence ].compact.join(' — ')} (#{where})"
    end

    def unlisted_line(messages)
      return nil if messages.empty?

      "...and #{messages.size} more, NOT listed here, posted from #{stamp(messages.first)} to #{stamp(messages.last)} in " \
        "channel(s) #{messages.map(&:channel_id).uniq.join(', ')}. Read them in Slack; " \
        "#{AppUrl.base_url}/triggers/#{@trigger.id} also lists held messages."
    end

    def stamp(message) = message.posted_at.utc.strftime("%Y-%m-%d %H:%M:%S UTC")
  end
end
