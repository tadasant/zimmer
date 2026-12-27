# frozen_string_literal: true

module Mcp
  module Tools
    # A session asking for help: the one way a session says "I need someone" as a
    # question with a form, rather than as prose at the end of a turn.
    #
    # It raises an Elicitation of kind `help` on the calling session and returns at
    # once. Nothing blocks: the turn is expected to end, the session comes to rest in
    # `needs_input` with the question on its page and its board card, and the answer
    # arrives later as a message (ElicitationAnswerDeliveryJob).
    #
    # It runs beside the older way of asking (end the turn, ask in the final message),
    # which is unchanged. The design is docs/design/human-decisions-as-elicitations.md.
    class RequestHelp < Tool
      tool_name "request_help"

      MESSAGE_LIMIT = 2_000
      MAX_FIELDS = 8
      FIELD_TYPES = %w[string number integer boolean].freeze

      # What a request with no form of its own asks for: one line of text.
      DEFAULT_SCHEMA = {
        "type" => "object",
        "properties" => { "answer" => { "type" => "string", "title" => "Your answer" } },
        "required" => [ "answer" ]
      }.freeze

      MESSAGE_SCHEMA = {
        type: "string",
        maxLength: MESSAGE_LIMIT,
        description: "The question, or the one thing you need done, with the one or two facts it turns on and " \
                     "what you would do. It is shown as written on the session's page and its board card, so " \
                     "lead with the ask. Plain text."
      }.freeze

      REQUESTED_SCHEMA_SCHEMA = {
        type: "object",
        description: "Optional. The form the answer should fill in, as a flat JSON Schema object: " \
                     '`{"type":"object","properties":{...},"required":[...]}`. Each property is a `string` ' \
                     "(add `enum` for a fixed set of choices), a `number`, an `integer` or a `boolean`, with an " \
                     "optional `title` and `description`. A boolean cannot be listed in `required`. At most #{MAX_FIELDS} fields, no nesting. Leave it out " \
                     "for a question whose answer is one line of text. Never ask for a password, a token or any " \
                     "other secret here: the answer is stored and shown."
      }.freeze

      description <<~DESC
        Ask for help with a question a person (or the session that started you) can answer in a form, and come to rest until they do.

        Use it when you cannot proceed without an answer: a decision between options, a yes or no, a short fact, or a step someone else has to take and then confirm. Say what you need in `message`. Pass `requested_schema` when the answer is a choice or has several parts; leave it out for a one-line answer.

        **What happens:** the request is recorded and shown on your session's page and board card. This call returns at once. End your turn after it: you come to rest in `needs_input`, and your armed wakes stay armed. When the request is answered, declined or dismissed, the answer arrives as your next message, starting `[ANSWER TO YOUR REQUEST FOR HELP]`.

        **Who answers:** usually a person, in the Zimmer web UI or the iOS app. Another session may answer with `respond_to_elicitation`. You cannot answer your own request. The message you get back says whether a person or an agent answered, from Zimmer's record.

        **Not for:** progress, finished work, or anything that needs no answer. Not for secrets: never ask for a credential in a form.

        **Limits:** #{Elicitation::MAX_OPEN_PER_SESSION} open requests per session. Asking the same question again while it is open returns the open request.
      DESC

      input_schema({
        type: "object",
        properties: {
          session_id: {
            oneOf: [ { type: "string" }, { type: "number" } ],
            description: "The calling session: ID (numeric) or slug. Defaults to it, and no other session may be named."
          },
          message: MESSAGE_SCHEMA,
          requested_schema: REQUESTED_SCHEMA_SCHEMA
        },
        required: [ "message" ]
      })

      def call(args)
        session = requester_session(args)
        refuse_another_session!(session)
        message = require_arg(args, :message).to_s.strip
        raise ToolError, "Missing required parameter: message" if message.empty?
        raise ToolError, "The message is too long (maximum #{MESSAGE_LIMIT} characters). Nothing was raised." if message.length > MESSAGE_LIMIT
        raise ToolError, "Session #{session.id} is archived, so nobody would see the request. Nothing was raised." if session.archived?

        schema = requested_schema(args["requested_schema"])

        open_requests = session.elicitations.open_requests
        if (existing = open_requests.find_by(message: message))
          rest_in_needs_input(session)
          return answer(existing, session, repeated: true)
        end
        if open_requests.count >= Elicitation::MAX_OPEN_PER_SESSION
          raise ToolError, "Nothing was raised: session #{session.id} already has #{Elicitation::MAX_OPEN_PER_SESSION} requests " \
                           "for help open. Wait for one to be answered."
        end

        elicitation = Elicitation.create!(
          session: session,
          request_id: "help-#{SecureRandom.uuid}",
          kind: Elicitation::HELP,
          mode: "form",
          message: message,
          requested_schema: schema,
          # jsonb does not keep key order, and a form's order is part of the question.
          meta: { "field_order" => schema["properties"].keys },
          tool_name: "request_help"
        )
        show_banner(session, elicitation)
        rest_in_needs_input(session)

        answer(elicitation, session, repeated: false)
      end

      private

      # A request for help is the calling session's own. Raised on another session it
      # would tell that session it had asked something it never asked, and let the
      # caller answer it.
      def refuse_another_session!(session)
        return if context.self_session_id == session.id

        raise ToolError, "request_help raises a request on the calling session only. " \
                         "This connection #{context.self_session_id ? "is session #{context.self_session_id}'s" : 'names no calling session'}, " \
                         "so it cannot raise one on session #{session.id}. Nothing was raised."
      end

      def answer(elicitation, session, repeated:)
        [
          repeated ? "## That request is already open" : "## Request for help raised",
          "",
          "- **Request ID:** #{elicitation.request_id}",
          "- **Session:** #{session.id}",
          "- **Shown at:** #{context.session_url(session)}",
          "",
          "End your turn now. You will come to rest in `needs_input`, and the answer will arrive as your next message."
        ].join("\n")
      end

      # The form, held to what the web banner and the app can draw: a flat object of
      # strings, numbers and booleans.
      def requested_schema(raw)
        return DEFAULT_SCHEMA.deep_dup if raw.blank?
        raise ToolError, "requested_schema must be a JSON object" unless raw.is_a?(Hash)

        schema = raw.deep_stringify_keys
        properties = schema["properties"]
        unless schema["type"] == "object" && properties.is_a?(Hash) && properties.any?
          raise ToolError, 'requested_schema must be {"type":"object","properties":{...}} with at least one property'
        end
        raise ToolError, "requested_schema has #{properties.size} fields; the most a request can ask for is #{MAX_FIELDS}" if properties.size > MAX_FIELDS

        properties.each do |name, field|
          unless field.is_a?(Hash) && FIELD_TYPES.include?(field["type"])
            raise ToolError, "requested_schema field #{name.inspect} must have a type of #{FIELD_TYPES.join(', ')}"
          end
          if field.key?("enum") && !(field["type"] == "string" && field["enum"].is_a?(Array) && field["enum"].all?(String) && field["enum"].any?)
            raise ToolError, "requested_schema field #{name.inspect}: enum must be a non-empty list of strings on a string field"
          end
        end

        required = schema["required"]
        unless required.nil? || (required.is_a?(Array) && (required - properties.keys).empty?)
          raise ToolError, "requested_schema.required must list only fields named in properties"
        end
        # The form cannot send a required yes/no as "no": it holds the answer back
        # until the box is ticked. Left optional, an unticked box is a plain false.
        if (boolean = Array(required).find { |name| properties[name]["type"] == "boolean" })
          raise ToolError, "requested_schema field #{boolean.inspect} is a boolean and cannot be required: " \
                           "leave it optional, or ask with a string field that has an enum of the choices"
        end

        schema.slice("type", "properties", "required")
      end

      # Guarded: the request is already recorded, and the page draws it on its next load.
      def show_banner(session, elicitation)
        BroadcastService.new.elicitation_banner(session, elicitation)
      rescue => e
        Rails.logger.error "[Mcp::Tools::RequestHelp] Failed to broadcast the banner for elicitation #{elicitation.id}: #{e.message}"
      end

      # A session holding an armed wake goes back to sleep in `waiting` when its turn
      # ends, off the board, with the question unseen. Asking for help is a hand-back, so
      # it is stamped as one. A session that is not in a turn has nothing to come to rest.
      def rest_in_needs_input(session)
        Sessions::RestInNeedsInput.call(session: session, cancel_wakes: false)
      rescue Sessions::RestInNeedsInput::Error
        nil
      end
    end
  end
end
