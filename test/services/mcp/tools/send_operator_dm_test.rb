# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class SendOperatorDmTest < ActiveSupport::TestCase
  include OperatorDmTestHelpers

  setup do
    @session = sessions(:running)
    set_up_operator
  end

  test "it is on the self-session surface and the full one, and not Live Mode's" do
    [ [ "self_session" ], [ "notifications" ], Mcp::Registry.parse_groups(nil) ].each do |groups|
      assert_includes names(groups), "send_operator_dm", groups.inspect
    end
    [ [ "live_mode" ], [ "notifications_readonly" ] ].each { |groups| assert_not_includes names(groups), "send_operator_dm" }
  end

  test "the caller supplies the message and cannot name a recipient" do
    assert_equal %i[message session_id], Mcp::Tools::SendOperatorDm.input_schema_value.to_h[:properties].keys.sort
  end

  test "both forms of the tool ask for the same short message the system prompt does" do
    [ Mcp::Tools::SendOperatorDm, Mcp::Tools::SelfOnlySendOperatorDm ].each do |tool|
      assert_includes tool.input_schema_value.to_h[:properties][:message][:description],
        "At most 60 words for one decision, 120 in total for several, not counting URLs."
    end
  end

  test "it DMs the operator about the calling session" do
    text, error = call(message: "I need a key")
    assert_not error
    assert_match(/DM sent to #{@operator.display_name}/, text)
    assert_includes @posts.sole[:text], "/sessions/#{@session.id}|"
  end

  test "a retry says so and sends nothing" do
    call(message: "I need a key")
    text, error = call(message: " I need  a key\n")
    assert_not error
    assert_match(/Already sent/, text)
    assert_equal 1, @posts.size

    call(message: "Something else")
    call(message: "I need a key", session_id: sessions(:needs_input).id)
    assert_equal 3, @posts.size
  end

  test "a DM that did not go out is an error that says nobody was told" do
    @operator.update!(slack_user_ids: [])
    text, error = call(message: "I need a key")
    assert error
    assert_match(/NOT sent. Nobody has been told.*no Slack user ID/, text)
  end

  test "a DM Slack never confirmed is an error too" do
    SlackService.stubs(:post_message).raises(SlackService::TransientError, "timed out")
    2.times do
      text, error = call(message: "I need a key")
      assert error
      assert_match(/may not have arrived: timed out/, text)
    end
  end

  test "a session that keeps rewording its message is stopped" do
    5.times { |n| call(message: "attempt #{n}") }
    text, error = call(message: "attempt 6")
    assert error
    assert_match(/Nothing was sent.*5 DMs/, text)
    assert_equal 5, @posts.size
  end

  test "a blank or oversized message is refused" do
    [ "  ", "x" * 3001 ].each do |message|
      _, error = call(message: message)
      assert error
    end
    assert_empty @posts
  end

  test "with push off, send_push_notification is not listed and says where to go instead" do
    [ [ "self_session" ], [ "live_mode" ], nil ].each do |groups|
      assert_includes listed(groups), "send_push_notification"
    end
    turn_push_off
    [ [ "self_session" ], [ "live_mode" ], nil ].each do |groups|
      assert_not_includes listed(groups), "send_push_notification"
    end

    assert_no_enqueued_jobs do
      response = Mcp::Tools::SendPushNotification.call(server_context: context, session_id: @session.id, message: "hi")
      assert response.error?
      assert_match(/turned off.*Nothing was queued.*send_operator_dm/, response.content.first[:text])
    end
  end

  include ActiveJob::TestHelper

  private

  def names(groups) = Mcp::Registry.tools_for(groups).map(&:tool_name)
  def listed(groups) = Mcp::Context.new(tool_groups: groups, session_id: @session.id).tools.map(&:tool_name)
  def context = Mcp::Context.new(tool_groups: "self_session", session_id: @session.id)

  def call(**args)
    response = Mcp::Tools::SendOperatorDm.call(server_context: context, **args)
    [ response.content.first[:text], response.error? ]
  end
end
