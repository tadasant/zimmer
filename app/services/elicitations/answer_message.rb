# frozen_string_literal: true

module Elicitations
  # The message a session gets when its own request for help is answered
  # (ElicitationAnswerDeliveryJob). Zimmer writes it from the record, so what it says
  # about who answered is the record's word and not the answerer's.
  #
  # The marker is what the session reads. It proves nothing by itself: any caller of
  # `follow_up` can type it. The record is the Elicitation row, which `get_session` shows.
  module AnswerMessage
    MARKER = "[ANSWER TO YOUR REQUEST FOR HELP]"

    OUTCOMES = {
      "accept" => "answered",
      "decline" => "declined: the answer is no",
      "cancel" => "dismissed without an answer"
    }.freeze

    SURFACES = {
      "web_ui" => "the Zimmer web UI",
      "ios_app" => "the Zimmer iOS app",
      "api" => "the REST API",
      "mcp" => "the respond_to_elicitation MCP tool"
    }.freeze

    module_function

    # @param elicitation [Elicitation] resolved, and raised by its session
    # @return [String]
    def for(elicitation)
      lines = [
        MARKER,
        "",
        "Request #{elicitation.request_id}, which you raised with `request_help`, was #{OUTCOMES.fetch(elicitation.status, elicitation.status)}.",
        "",
        "You asked: #{elicitation.message}"
      ]
      lines.concat(content_lines(elicitation.response_content))
      lines << ""
      lines << "Answered by: #{answerer_line(elicitation)}"
      lines << ""
      lines << "Carry on from here. If you still need someone, raise a new request."
      lines.join("\n")
    end

    def content_lines(content)
      return [] unless content.is_a?(Hash) && content.any?

      [ "", "The answer:" ] + content.map { |field, value| "- #{field}: #{value.is_a?(String) ? value : value.to_json}" }
    end

    def answerer_line(elicitation)
      who = case elicitation.answerer
      when Elicitation::PERSON then "a person"
      when Elicitation::AGENT then "an agent, not a person"
      else "not recorded"
      end
      surface = SURFACES[elicitation.answered_via]
      surface ? "#{who}, through #{surface}." : "#{who}."
    end
  end
end
