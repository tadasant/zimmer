# frozen_string_literal: true

# Shared setup for the Slack fast route's tests: a session already working in a Slack thread, the
# switches, and a stand-in for the fast model's answer.
module SlackFastRouteTestHelpers
  # A live session the way a router leaves its child: the thread in custom_metadata, a Slack server.
  def thread_session(fixture: :needs_input, channel:, thread_ts:, mcp_servers: [ "slack-zimmer" ], title: "Draft the emails",
                     metadata: nil)
    session = sessions(fixture)
    session.update_columns(
      title: title,
      mcp_servers: mcp_servers,
      custom_metadata: { "spawned_by" => "zimmer-orchestrator", "slack_channel_id" => channel, "slack_thread_ts" => thread_ts },
      metadata: metadata || session.metadata.to_h.except("trigger_id")
    )
    session.reload
  end

  def fast_route(mode)
    AppSetting.editable.update!(
      slack_fast_route_shadow_enabled: mode == "shadow",
      slack_fast_route_deliver_enabled: mode == "deliver"
    )
  end

  # The fast model answers +answer+ (a Hash, rendered as the JSON it is asked for), or raises
  # +error+. Records the requests it was sent.
  def stub_fast_model(answer: nil, error: nil)
    requests = []
    OpenaiClient.stubs(:api_key).returns("sk-test-fast-route")
    stub = OpenaiClient.any_instance.stubs(:chat_completion).with do |body|
      requests << body
      true
    end
    if error
      stub.raises(error)
    else
      stub.returns({ "choices" => [ { "message" => { "content" => JSON.generate(route_answer(answer)) } } ] })
    end
    requests
  end

  # What Slack returns for the thread before a reply: nothing, unless a test says otherwise.
  def stub_thread(*messages)
    SlackService.stubs(:get_thread_until).returns(messages.map { |fields| Slack::Messages::Message.new(fields) })
  end

  # The model's answer as the decision-model schema asks for it ({route, route_confidence}), from the
  # shorthand the tests write ({session_id, confidence}). A session id that is not a candidate is
  # passed through as an option the schema did not offer, which DecisionModels discards.
  def route_answer(answer)
    answer = answer.to_h.transform_keys(&:to_s)
    return answer if answer.key?("route")

    id = answer["session_id"]
    { "route" => id.nil? ? "none" : "s_#{id}", "route_confidence" => answer["confidence"] }
  end
end
