# frozen_string_literal: true

# Delivers the operator's Slack reply to the session whose `send_operator_dm` it answers, as the
# operator's own message, instead of starting a router for it.
#
# Which session is a lookup, never a judgement: the reply is in the thread of a DM Zimmer posted
# for one session, and OperatorDm holds that DM's channel and ts. So a top-level DM is never
# delivered here, however few questions are open. Zimmer cannot tell an answer typed there from a
# new request, and agents also ask things in Slack that Zimmer has no record of. It goes to the
# router, as does everything else this declines:
#
# - a DM Zimmer sent on its own account (a failed session, an approval waiting): kind is not "agent";
# - a session that can no longer take a message (archived or failed);
# - a message somebody else, or software, wrote, or one that has been edited, or one with no text.
#
# These replies approve things, so nothing of the payload that announced one is used. Both the
# author and the words come from McpEvents::SlackMessage, which is Slack's answer to Zimmer's own
# token, and the author has to be the operator the DM was sent to.
class OperatorDmReplyDelivery
  ENTRY_POINT = "slack.operator_dm_reply"

  # What Zimmer puts on the reply once a session has it, since no router answers in the thread.
  CONFIRMATION_REACTION = "white_check_mark"

  QUESTION_LIMIT = 1_000

  # `edit_state` is OperatorDmEditCheck's, of the DM `question` is the text of.
  Answer = Data.define(:dm, :message, :question, :edit_state)

  class << self
    # The delivery +message+ calls for, or nil. May ask Slack for the question's text, so call it
    # outside a transaction.
    #
    # @param message [McpEvents::SlackMessage, nil]
    # @return [Answer, nil]
    def prepare(message)
      return nil unless message && message.dm? && message.reply? && message.text.present?

      author = User.for_slack_user_id(message.attributable_author_id) if message.attributable_author_id
      return nil if author.nil? || author != User.admin

      dm = OperatorDm.asked_in(message.channel_id, message.thread_ts)
      return nil if dm.nil?
      return nil unless dm.session&.accepts_follow_up?

      asked = asked_message(message)
      Answer.new(
        dm: dm, message: message, question: asked&.text.to_s.strip.truncate(QUESTION_LIMIT).presence,
        edit_state: OperatorDmEditCheck.call(dm.digest_of(message.channel_id, message.thread_ts), asked)
      )
    end

    # Record the reply on the asking session and queue it there, all or nothing. Call it inside the
    # transaction that claimed the message for +condition+.
    #
    # @return [Session, nil] the session that has the reply, now or from an earlier delivery; nil
    #   when it was not delivered and the message is still to be routed
    def deliver!(answer, condition:)
      message = answer.message
      OperatorDmReply.transaction(requires_new: true) do
        earlier = OperatorDmReply.claim_message!(message.channel_id, message.ts)
        next earlier if earlier

        session = Session.lock.find_by(id: answer.dm.session_id)
        raise ActiveRecord::Rollback unless session&.accepts_follow_up? && !routed?(message)

        OperatorDmReply.create!(operator_dm: answer.dm, session: session, channel_id: message.channel_id, message_ts: message.ts)
        # Before the queued message, so the record is there when the session's turn reads it.
        raise ActiveRecord::Rollback if record(session, answer).nil?

        Sessions::AddToQueue.call!(
          session: session,
          content: note(answer),
          source_context: TurnSource.for_genesis(SessionGenesis::SLACK).to_h
        )
        SlackAcknowledgementJob.react(condition, channel_id: message.channel_id, timestamps: [ message.ts ], name: CONFIRMATION_REACTION)
        Rails.logger.info "[OperatorDmReply] Delivered #{message.channel_id}/#{message.ts} to session #{session.id}"
        session
      end
    end

    # Whether any enabled trigger would hear the operator reply in their DM. Without one, a reply
    # typed there reaches nobody, and the DM must not ask for it.
    def listening?
      operator_id = User.admin&.slack_user_ids&.first
      return false if operator_id.nil?

      TriggerCondition.joins(:trigger).where(triggers: { status: "enabled" }).any? { |condition| hears_dm_replies?(condition, operator_id) }
    end

    private

    # A payload filter on anything not known before the reply exists reads as not hearing it.
    def hears_dm_replies?(condition, operator_id)
      if condition.condition_type == "mcp_event"
        arguments = condition.mcp_event_arguments.to_h
        return McpEvents::SlackMessage.source?(condition.mcp_event_server, condition.mcp_event_name) &&
          !condition.serves_slack_passive? && arguments["include_dms"] != false && arguments["top_level_only"] != true &&
          arguments["thread_ts"].blank? && arguments["channel_ids"].blank? &&
          condition.mcp_event_payload_allowed?("user_id" => operator_id, "is_dm" => true, "channel_type" => "im")
      end

      condition.condition_type == "slack" && %w[bot_mention dm_message].include?(condition.event_type) && !condition.thread_scoped? &&
        condition.user_allowed?(operator_id)
    end

    # Whether another trigger already started a session on this message, or holds it for one, before
    # Slack would say who wrote it. Delivering it as well would have two sessions act on one reply.
    def routed?(message)
      key = TriggerEventClaim.slack_event_key(message.channel_id, message.ts)
      # Through the conditions, which is what the claims' unique index leads with, and any server's:
      # one that is not trusted to name an author can still have started a router.
      conditions = TriggerCondition.where(condition_type: %w[slack mcp_event]).to_a
      servers = conditions.filter_map { |condition| condition.mcp_event_server if condition.condition_type == "mcp_event" }.uniq
      keys = [ key ] + servers.map { |server| TriggerEventClaim.mcp_event_key(server, key) }
      TriggerEventClaim.where(trigger_condition_id: conditions, event_key: keys).where.not(session_id: nil).exists? ||
        HeldSlackMessage.where(channel_id: message.channel_id, message_ts: message.ts).exists?
    end

    def record(session, answer)
      message = answer.message
      HumanMessageCapture.record_slack_message(
        session: session,
        slack_user_id: message.attributable_author_id,
        content: message.text,
        entry_point: ENTRY_POINT,
        slack_channel: "DM",
        slack_permalink: message.permalink,
        occurred_at: message.occurred_at,
        provenance: {
          "slack_channel_id" => message.channel_id,
          "slack_message_ts" => message.ts,
          "slack_thread_ts" => message.thread_ts,
          "operator_dm_id" => answer.dm.id,
          "replying_to" => answer.question,
          "replying_to_edit_state" => answer.edit_state
        }
      )
    end

    # The DM being answered, as Slack has it. Best-effort: OperatorDm keeps no text, and the reply
    # counts without it.
    def asked_message(message)
      SlackService.get_message(message.channel_id, message.thread_ts)
    rescue StandardError => e
      Rails.logger.warn "[OperatorDmReply] Could not read the DM #{message.channel_id}/#{message.thread_ts}: #{e.class}: #{e.message}"
      nil
    end

    def note(answer)
      message = answer.message
      where = [ "channel #{message.channel_id}", "thread_ts #{message.thread_ts}", "message ts #{message.ts}", message.permalink ].compact.join(", ")
      question = if answer.question
        "The DM they replied to:\n#{SlackFastRoute::Delivery.fence('question', answer.question)}\n\n"
      end
      <<~NOTE.strip
        The operator replied in Slack to a DM sent with `send_operator_dm` for this session, by you or by
        another session on your behalf. Slack confirmed they wrote it, and it is on your human-message
        record as a `here` entry (`get_session_provenance`). Read the DM before you act on a short answer.
        No other session was given this reply, so acting on it is yours. Where it is: #{where}.
        #{OperatorDmEditCheck.statement(answer.edit_state)}

        #{question}What they wrote:
        #{SlackFastRoute::Delivery.fence('message', message.text)}
      NOTE
    end
  end
end
