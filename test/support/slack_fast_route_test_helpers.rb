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
      stub.returns({ "choices" => [ { "message" => { "content" => JSON.generate(answer) } } ] })
    end
    requests
  end
end
