# frozen_string_literal: true

module Mcp
  module Tools
    # The action_session a session gets pointed at *itself* (the self_session
    # tool group). Same tool name and the same action bodies as ActionSession —
    # only the self-management subset is exposed, so a session cannot drive other
    # sessions' lifecycles through the server injected into it.
    class SelfSessionActionSession < ActionSession
      tool_name "action_session"

      # `message_parent` is on this surface and NOT on the full one. It is not a
      # self-management action that happens to be safe here — it is only
      # definable here: it takes no target, because the target is whatever
      # `parent_session_id` says, and a caller that could name the target would
      # be holding a general session-to-session messaging primitive instead. The full surface already
      # has that, spelled `follow_up`.
      #
      # `rest_in_needs_input` is the other self-only action. It is a statement
      # about the turn the caller is in — "this one ends with a human" — and only
      # the session in that turn can make it truthfully.
      #
      # `set_carplay_fit` is here where `set_visibility` is not. Tidying a human's
      # board is not self-management, but "what I need from the human next, and
      # can it be done by voice" is exactly the thing a session knows about itself
      # — the `open-pr` skill holding a PR for a merge decision is the obvious
      # caller. The mark it writes is a `session` one, which a human's outranks.
      #
      # `fast_route_verdict` is self-only for the reason `rest_in_needs_input` is: it is a statement a
      # router makes about the one Slack fast-route choice it was started to check
      # (SlackFastRouteDecision.for_router), and no other session was asked to check it.
      ACTIONS = %w[update_notes update_title set_heartbeat set_carplay_fit pause_into_spot_queue rest_in_needs_input message_parent fast_route_verdict archive].freeze

      SELF_ACTION_DESC = 'Action to perform: "update_notes", "update_title", "set_heartbeat", "set_carplay_fit", "pause_into_spot_queue", "rest_in_needs_input", "message_parent", "fast_route_verdict", "archive"'

      SELF_VERDICT_DESC = 'Required for "fast_route_verdict": "right" when the session Zimmer\'s Slack fast route delivered the message to is where it belonged, "wrong" when it is not.'
      SELF_CORRECT_SESSION_ID_DESC = 'Optional for "fast_route_verdict" with verdict "wrong": the session you routed the message to instead. Leave it out when you started new work for it.'
      SELF_VERDICT_NOTE_DESC = 'Optional for "fast_route_verdict": one sentence on why, read by whoever tunes the fast route.'

      SELF_QUEUE_PROMPT_DESC = 'Optional for "pause_into_spot_queue": what you want to be resumed with when the queue reaches you, in place of the default nudge. Write it to your future self — you will read it cold, with no memory of this turn beyond the transcript.'

      SELF_CANCEL_WAKES_DESC = 'Optional for "rest_in_needs_input". Leave it unset to keep your wakes armed, so a wake can still resume you if it fires before the human answers. Set it to true to cancel every one-time wake armed on yourself — `wake_me_up_later` backstops and `wake_me_up_when_session_changes_state` watchers — when the wait they were for no longer has a reason.'

      SELF_FORCE_DESC = 'Optional for "archive". Archiving discards any message still queued for this session — nothing delivers a queued message once the session is in the trash — so an archive over a non-empty queue is refused by default, and the error names what would be lost. Leave this alone in almost every case: a message sitting in the queue arrived while you were working and you have not seen it, so the right move is to NOT archive, end your turn, and let it be delivered as your next turn — archiving after that succeeds because the queue is empty. Set it to true ONLY when you have read the message in the error and are deliberately throwing it away.'
      SELF_ACTING_SESSION_ID_DESC = 'Optional for "archive": your own session ID, recorded as provenance on the archived session\'s timeline. Set it when you archive yourself, so the line reads as a self-archive rather than as an undeclared caller — that distinction is what lets a human later tell a session that finished its work from one that was archived out from under it by something else.'

      SELF_MESSAGE_DESC = 'Required for "message_parent": what you are telling the session that started you. Write it to another agent, not to a human. For "done" or "update": what came of the work, with the URLs. For "question": the question and what you would do. For "wrong_scope" or "missing_tools": what you were asked to do, the specific thing that stopped you, and what would unblock it — the agent root you think owns the work, or the MCP server / credential / privilege you were not given. It is delivered as that session\'s next prompt with your session ID and this reason attached, so do not repeat them.'

      SELF_MESSAGE_REASON_DESC = 'Required for "message_parent": why you are reporting back. "done" — the work you were given is finished and this is what came of it. "update" — news worth your parent\'s attention while you keep working. "question" — something you cannot settle yourself. "wrong_scope" — the work belongs to a different agent root than the one you are running under. "missing_tools" — you were not given an MCP server, credential, or privilege the work needs. "other" — a real reason that is none of those; say what it is in "message". Pick the one that is true rather than the closest fit, because a parent branches on this.'

      SELF_MESSAGE_FORCE_IMMEDIATE_DESC = 'Optional for "message_parent". By default a running parent takes your report on its queue and reads it when its current turn ends, which is usually right: it is most likely mid-delegation, and killing that turn costs the other work in flight. Set this to true only when the news cannot keep — when the parent is actively spending effort on something your report makes pointless. It terminates the parent\'s in-flight turn; the parent then resumes the same conversation with your report as its next turn.'

      SELF_UNARCHIVE_PARENT_DESC = 'Optional for "message_parent". An archived parent is refused by default, because nothing delivers a message to a session in the trash and sending it would throw it away silently. Set this to true to bring that session back out of the trash and deliver to it. Do that when the work you were given still has to happen and only your parent can re-route it — not to file a note, because it re-clones the repository and interrupts a session that considered its work finished.'

      description <<~DESC
        Perform a self-management action on a session.

        **Actions (limited to self-management):**
        - **update_notes**: Update the notes on a session (requires "session_notes")
        - **update_title**: Update the title of a session (requires "title")
        - **set_heartbeat**: Toggle this session's own heartbeat and/or set its interval (provide "enabled" and/or "interval_seconds"). When the heartbeat is enabled and this session sits in needs_input, a recurring nudge prompts it to keep working toward its goal. If you are genuinely blocked or done, set "enabled" to false to stop the nudges.
        - **set_carplay_fit**: Say whether what you need next from the human can be done BY VOICE, FROM A CAR (requires "carplay_fit": "carplay_ok", "laptop_only" or "clear"; optional "carplay_fit_reason"). Set it when you come to rest needing a person: "carplay_ok" for a yes or no, a merge decision your final message already frames, a short reply, or a long document or diff they can review by talking it through by voice (reason "long_read" — length alone never makes it laptop_only); "laptop_only" only when they need a screen or a keyboard — a credential to paste, a console to click through, something to run on their own machine. Zimmer also derives this from your status summary at every rest; yours is a `session` mark that outranks that `auto` one at the same transcript position, and a human's outranks yours. If you were started or followed up from CarPlay you already carry a `carplay_ok` mark that does not go stale; set "laptop_only" when what you need next clearly needs a screen or a keyboard. Presentation and triage only — it changes which rows a driver is shown and nothing about scheduling.
        - **rest_in_needs_input**: Make the turn you are in end in `needs_input` — on the human's homepage action queue — instead of going back to sleep on a wake you have armed. Reach for it whenever your final message asks a human for something: a decision, an approval, an answer, a merge. Without it, a turn in which you arm a wake ends asleep in `waiting`, and while a `wake_me_up_later` backstop is armed so does every later turn — including one that answered a human's follow-up — so the human does not see you until the wake fires, possibly hours later. The hand-back lasts until the human replies or you arm a new wake: a machine turn in between — a wake firing, a poller notice, a router's follow-up, a recovery after an interrupted turn — does not put you back to sleep on the old one. Once the human replies, the turn that carries their reply goes back to sleep on your armed wakes when it ends, so you do not have to re-arm anything after answering them; if that turn still needs them, call this again in it. Your wakes stay armed by default, so whichever comes first, the human's reply or a wake, resumes you ("I need you, and wake me if the child finishes first"). Pass "cancel_wakes": true to also cancel every one-time wake armed on yourself, when the wait no longer has a reason. Do NOT arm a short dummy wake to destroy a backstop; this is the supported way. Call it LAST in the turn — a wake armed after it puts you back to sleep — then end the turn. It does not override a spot-queue park or another sleep you asked for without a wake.
        - **message_parent**: Send a message to the session that started this one (requires "message" and "reason"; optional "force_immediate", "unarchive_parent"). You name no target — Zimmer resolves your parent itself, and there is no way to message any other session from here. Reach for it when your parent needs to hear from you now: the work is "done", there is an "update" it should act on, or you have a "question" — and above all when you were handed a goal you cannot accomplish because of what you ARE rather than what you did: the work belongs to a different agent root ("wrong_scope"), or you were not given an MCP server, credential, or privilege it needs ("missing_tools"). Your parent is the session that chose your scope and your tools, so it is the one that can fix either — tell it what went wrong and what would unblock it, rather than filing an issue or parking in needs_input for a human. A running parent takes the report on its queue and reads it when its turn ends; a parent asleep or waiting takes it now. An archived or failed parent is refused, with the error naming what to do instead.
        - **pause_into_spot_queue**: Put yourself to sleep in the spot queue instead of at a wall-clock time. Use it in place of `wake_me_up_later` whenever the honest answer to "when should I come back" is "whenever there is quota headroom for me" rather than a time you would be inventing — waiting on nothing in particular, or on work that is not yours and has no deadline. You go dormant in "waiting" with NO wake-up trigger, and Zimmer resumes you when a Claude Code account is under both quota targets and a session slot is free, highest precedence first. It also cancels any one-time wake you had armed, and makes this session "spot" if it was "priority" — a priority session cannot sit in the queue. This is NOT the tool for waiting on a specific event or a deadline: `wake_me_up_later` and `wake_me_up_when_session_changes_state` are, and a session parked here is behind however much of the queue outranks it. End your turn after calling it.
        - **fast_route_verdict**: Record whether the Slack fast route chose right (requires "verdict": "right" or "wrong"; optional "correct_session_id", "note"). Only for a router whose prompt says Zimmer's fast route already delivered its Slack message to a session: say whether that session is where the message belonged, after intervening if it is not. It is how misroutes are counted, so record it either way.
        - **archive**: Archive a session (marks as completed). Refused when a message is still queued for the session — archiving discards it, and nothing delivers a queued message once the session is in the trash. The refusal is almost always right: a message that arrived while you were working is one you have not seen, so end your turn instead and it is delivered as your next turn, after which archiving succeeds. Set "force" to true only when you have read the message and are deliberately throwing it away.

        **Use cases:**
        - Update session notes to record progress or context
        - Set a meaningful session title
        - Turn off this session's heartbeat when blocked or finished (set_heartbeat with enabled=false)
        - Say whether the thing you are handing to a human can be done by voice from a car (set_carplay_fit)
        - Park yourself in the spot queue when there is nothing to wait FOR, only quota to wait ON
        - Hand back to a human while a wake is armed, so you rest in `needs_input` where they will see you (rest_in_needs_input)
        - Tell the session that started you that it handed you work you cannot do — the wrong agent root, or a missing MCP server or credential (message_parent)
        - Archive the session when work is complete

        **Reporting back to your parent:**
        - A report is published as a `session.message` MCP event. Your parent was subscribed to your events when it spawned you, so it arrives as a message in its conversation, waking it if it is asleep
        - "done" is for a parent that should act on your result now. Archiving already wakes a parent that is watching you, so when your final message says it all and your parent is watching, archiving alone is enough; one "done" per piece of work, and no running commentary in "update"s
        - A goal you cannot accomplish because of your scope or your tools is your PARENT's problem to fix, not a GitHub issue and not a question for a human. `message_parent` is the route: it is the only way a child can reach the session above it, and without it your final message reaches your parent only if it happens to be reading you
        - Say what would unblock it — the agent root you think owns the work, or the specific server or credential you needed. Your parent chose both, so it can change both
        - The message goes through the same queue a human follow-up does, so it cannot be accepted and then silently lost: your parent cannot archive over an unread report
        - Then decide your own ending on its merits. Reporting to your parent is what lets you archive instead of parking in `needs_input`: the first sanctioned reason for parking is lacking the scope or tools to finish AND having no parent to report back to AND being unable to spawn a session that has them

        **Archive guidelines:**
        - Self-archival is how a session signals it ran to completion, so archiving is the normal ending — not something that needs a specific instruction to permit it
        - Post your final report before you archive: the text just before the archive call is what the human reads, so never archive straight after a tool call with nothing said, a `message_parent` report included
        - Sessions in `needs_input` appear on the user's homepage as their action queue, so staying there is a claim on a person's attention. Make it only for one of the five sanctioned reasons in the Session Lifecycle Management section of your system prompt: you lacked the scope or tools to finish, have no parent to report back to, and cannot spawn a session that does; you are holding a PR whose merge disposition is unsettled; a human invoked this session to explore something or answer a question; rarely, you hit an ambiguity too dangerous and too irreversible to guess at; or the human still has to act on your deliverable outside Zimmer — a file to send on, a draft to review and send, a form to sign, a payment to make
        - "The user should read this" is not one of them, unless the user still has to act on it outside Zimmer (reason 5). Put it in your final message, or in a Slack channel if the outcome is a read-only FYI and you have a Slack server, and archive — an archived session's transcript stays readable
        - A session that opened a PR is the exception to the timing: it holds that PR rather than ending. How it holds is the `open-pr` skill's terminal steps — asleep in `waiting` on a bounded self-wake while the merge gate is still rating the PR, since that is a machine wait, and at rest in `needs_input` once the gate *holds* it, the `ready to merge` label comes off, the wake budget is spent, or the PR state cannot be read. Zimmer's pull-request poller reaches unarchived sessions only, and it delivers a message on the open → merged transition — that message is the signal to archive. A PR a merge gate holds sends none until a human merges it, which is how the session comes to rest in the queue for that human. If Zimmer recorded no PR URL for the session, no message can ever arrive — report the URL and archive rather than waiting
        - Anything you noticed but could not fix belongs in a GitHub issue, not in a parked session. File it, then archive
      DESC

      input_schema({
        type: "object",
        properties: {
          session_id: {
            oneOf: [ { type: "string" }, { type: "number" } ],
            description: SESSION_ID_DESC
          },
          action: { type: "string", enum: ACTIONS, description: SELF_ACTION_DESC },
          session_notes: { type: "string", description: SESSION_NOTES_DESC },
          title: { type: "string", description: TITLE_DESC },
          enabled: { type: "boolean", description: ENABLED_DESC },
          interval_seconds: { type: "number", description: INTERVAL_SECONDS_DESC },
          carplay_fit: { type: "string", enum: SessionCarplayFit::FITS + [ "clear" ], description: CARPLAY_FIT_DESC },
          carplay_fit_reason: { type: "string", enum: SessionCarplayFit::REASONS, description: CARPLAY_FIT_REASON_DESC },
          prompt: { type: "string", description: SELF_QUEUE_PROMPT_DESC },
          cancel_wakes: { type: "boolean", description: SELF_CANCEL_WAKES_DESC },
          # Carried on this narrowed schema deliberately. A session archiving
          # itself is the caller that meets the queued-message refusal most, and
          # without `force` here it would be the one caller with no way past it.
          force: { type: "boolean", description: SELF_FORCE_DESC },
          message: { type: "string", description: SELF_MESSAGE_DESC },
          reason: { type: "string", enum: Sessions::MessageParent::REASONS.keys, description: SELF_MESSAGE_REASON_DESC },
          force_immediate: { type: "boolean", description: SELF_MESSAGE_FORCE_IMMEDIATE_DESC },
          unarchive_parent: { type: "boolean", description: SELF_UNARCHIVE_PARENT_DESC },
          acting_session_id: { type: [ "number", "string" ], description: SELF_ACTING_SESSION_ID_DESC },
          verdict: { type: "string", enum: %w[right wrong], description: SELF_VERDICT_DESC },
          correct_session_id: { type: [ "number", "string" ], description: SELF_CORRECT_SESSION_ID_DESC },
          note: { type: "string", description: SELF_VERDICT_NOTE_DESC }
        },
        required: [ "session_id", "action" ]
      })

      private

      def allowed_actions
        ACTIONS
      end

      # `message_parent` is dispatched here rather than in ActionSession's case
      # statement because it exists only here. Everything else on this surface is
      # a narrowing of the full one and shares its single action body; this one
      # would be a new capability on the full surface, and the capability it would
      # be there ("make some other session message its parent") is not one
      # anybody asked for.
      def dispatch(action, args)
        return message_parent(args) if action == "message_parent"
        return rest_in_needs_input(find_session(args["session_id"]), args) if action == "rest_in_needs_input"
        return fast_route_verdict(args) if action == "fast_route_verdict"

        super
      end

      # Report back to the session that started this one.
      #
      # The target is never an argument. `session_id` names the REPORTER — it is
      # required by this schema like every other action here, and
      # Sessions::MessageParent reads `parent_session_id` from there. A caller
      # that could name the parent would hold a general session-to-session
      # messaging primitive, which is exactly what this surface exists not to
      # hand out.
      def message_parent(args)
        child = requester_session(args)
        enforce_self_report!(child)

        result = Sessions::MessageParent.call(
          child: child,
          message: args["message"].to_s,
          reason: args["reason"].to_s,
          force_immediate: boolean(args["force_immediate"]),
          unarchive_parent: boolean(args["unarchive_parent"]),
          source: "mcp:action_session.message_parent"
        )

        raise ToolError, result.error unless result.success?

        message_parent_result(child, result)
      end

      # End the caller's turn in `needs_input` rather than asleep on its own
      # wakes. See Sessions::RestInNeedsInput for what is and is not overridden.
      def rest_in_needs_input(session, args)
        result = Sessions::RestInNeedsInput.call(session: session, cancel_wakes: boolean(args["cancel_wakes"]))
        session.reload

        cancelled = result.cancelled_trigger_ids
        rest = if result.unconditional_sleep_reason
          "`waiting`, NOT needs_input — a sleep that does not depend on a wake is still set " \
            "(#{result.unconditional_sleep_reason}), and this action does not override it"
        elsif Sessions::LiveTurn.in_progress?(session)
          "`needs_input` when this turn ends"
        else
          "`needs_input`"
        end

        lines = [
          "## Resting In Needs Input",
          "",
          "- **Session ID:** #{session.id}",
          "- **Comes to rest in:** #{rest}"
        ]
        lines << "- **Dropped:** the #{result.dropped_sleep_reason} re-sleep this turn was going to end in" if result.dropped_sleep_reason
        lines << "- **Cancelled:** wake trigger(s) #{cancelled.join(', ')}" if cancelled.any?
        lines << if result.wakes_still_armed
          "- **Wakes:** still armed — the human's reply or the first wake to fire, whichever comes first, resumes this session"
        else
          "- **Wakes:** none armed — only a message resumes this session"
        end
        lines << ""
        lines << "End your turn now with the message you want the human to read. Arming a wake after this " \
                 "call puts the session back to sleep. A wake that already fired before this call is not " \
                 "undone: its prompt is queued and arrives as your next turn. The human's reply ends the " \
                 "hand-back: the turn that carries it goes back to sleep on any wake still armed, unless " \
                 "you call this again in it."
        lines.join("\n")
      rescue Sessions::RestInNeedsInput::Error => e
        raise ToolError, e.message
      end

      # Record the router's judgement of the fast-route choice it was started to check. Like
      # `message_parent`, it speaks for the calling session, so where the connection knows which
      # session it belongs to, that is the only one it may speak for.
      def fast_route_verdict(args)
        router = requester_session(args)
        if context.self_session_id.present? && context.self_session_id != router.id
          raise ToolError, "\"fast_route_verdict\" records the verdict of the session making the call, and this MCP " \
                           "connection belongs to session ##{context.self_session_id}. Pass \"session_id\": " \
                           "#{context.self_session_id}, your own."
        end

        verdict = args["verdict"].to_s
        unless %w[right wrong].include?(verdict)
          raise ToolError, "\"verdict\" must be \"right\" or \"wrong\" for \"fast_route_verdict\"."
        end

        decision = SlackFastRouteDecision.for_router(router)
        if decision.nil? || decision.outcome != "delivered"
          raise ToolError, "Session ##{router.id} was not started to check a Slack fast-route delivery, so there " \
                           "is no choice to record a verdict on."
        end

        corrected = nil
        if verdict == "wrong" && args["correct_session_id"].present?
          corrected = find_session(args["correct_session_id"])
        end

        decision.update!(
          verdict: verdict, verdict_source: "router", verdict_at: Time.current,
          corrected_session_id: corrected&.id, verdict_note: args["note"].to_s.squish.truncate(1_000).presence
        )

        [
          "## Fast-Route Verdict Recorded",
          "",
          "- **Message:** #{decision.channel_id}/#{decision.message_ts}",
          "- **Delivered to:** session ##{decision.chosen_session_id}",
          "- **Verdict:** #{verdict}",
          ("- **Belonged in:** session ##{corrected.id}" if corrected)
        ].compact.join("\n")
      end

      # The one place this surface DOES enforce its aim, and the exception is
      # narrow on purpose. Everywhere else, acting on another session's id is a
      # lifecycle action whose effect is visible on that session and attributable
      # to a declared actor. Here the effect lands on a THIRD session — the
      # target's parent — in a message that speaks in the target's name. The
      # connection knows which session it was written for, so where that is known
      # it is worth checking; a connection that carries no session identity (a
      # human client on `?tool_groups=self_session`) is unchanged, and the REST
      # endpoint cannot check at all. See docs/limitations.
      def enforce_self_report!(child)
        return if context.self_session_id.blank?
        return if context.self_session_id == child.id

        raise ToolError, "\"message_parent\" reports on behalf of the session making the call, and this MCP " \
                         "connection belongs to session ##{context.self_session_id} — it cannot send session " \
                         "##{child.id}'s report to session ##{child.id}'s parent. Pass \"session_id\": " \
                         "#{context.self_session_id}, your own. To message another session directly, use the " \
                         "full session tool surface."
      end

      def message_parent_result(child, result)
        return live_conversation_result(child) if result.delivery == :live_conversation

        parent = result.parent
        headline = case result.delivery
        when :queued then "queued for your parent — it will read it when its current turn ends"
        when :interrupted then "delivered to your parent immediately, ending the turn it was in"
        else "delivered to your parent now"
        end

        lines = [
          "## Report Sent to Parent Session",
          "",
          "- **Parent Session ID:** #{parent.id}",
          "- **Title:** #{parent.title}",
          "- **Parent Status:** #{parent.status}",
          "- **Delivery:** #{headline}",
          "- **Reported by:** session ##{child.id}",
          "- **Link:** #{session_url(parent)}"
        ]
        lines << "- **Note:** that session was archived and has been restored from the trash to receive this." if result.unarchived
        lines.concat(EnqueuedMessageSections.queue_depth_lines(parent, queued_message: result.enqueued_message))
        lines << ""
        lines << "Nothing else will chase this. If the reply matters to what you do next, wait for it " \
                 "(`wake_me_up_later`, or `wake_me_up_when_session_changes_state` on ##{parent.id}) rather than " \
                 "ending your turn on the assumption that it arrived."
        lines.join("\n")
      end

      def live_conversation_result(child)
        [
          "## Report Sent to the Live Conversation That Started or Messaged You",
          "",
          "- **Delivery:** queued — the Live Mode assistant brings it up on the person's next turn in that conversation",
          "- **Reported by:** session ##{child.id}",
          "",
          "Nobody reads it before that turn, and it is not on the person's action queue. If you need an answer from " \
          "them, come to rest in needs_input as well."
        ].join("\n")
      end

      # The narrowed schema does not advertise `halt`, and this is what makes
      # that a refusal rather than a suggestion. The action body is inherited
      # whole, reads `args["halt"]` directly, and no schema here sets
      # `additionalProperties: false` — so without this a session could pass the
      # flag anyway and terminate the very process waiting for this reply.
      def pause_into_spot_queue(session, args)
        super(session, args.except("halt"))
      end

      # This server is injected into a session and pointed at that session, but
      # nothing enforces the aim: the tool group narrows the *actions*, not the
      # `session_id`. So the surface is named for what it is rather than
      # claiming a self-archive, and `acting_session_id` is what turns "someone
      # on the self-session server" into "this session, archiving itself".
      def mcp_surface_name
        "self-session MCP server"
      end
    end
  end
end
