# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Two triggers settling one Slack reply at once, on two real connections: whichever commits first
# decides, and the other sees it (OperatorDmReply.claim_message!).
class OperatorDmReplyConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  OPERATOR = "U0RACEOPERATOR"
  DM = "D0RACE"
  THREAD = "1792990000.000100"
  REPLY = "1793000009.000200"

  setup do
    @operator = User.find_by!(key: User.admin_key)
    @slack_ids = @operator.slack_user_ids
    @operator.update!(slack_user_ids: [ OPERATOR ])
    @session = Session.create!(prompt: "x", agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git", branch: "main",
      session_id: SecureRandom.uuid, status: :running)
    dm = OperatorDm.create!(session: @session, kind: "agent", dedup_key: SecureRandom.hex, status: "sent", attempted_at: Time.current,
      slack_messages: [ OperatorDm.slack_message_key(DM, THREAD) ])
    @triggers = Array.new(2) do |n|
      Trigger.create!(name: "race #{n}", status: "enabled", agent_root_name: "zimmer", prompt_template: "{{link}}",
        trigger_conditions_attributes: [ { condition_type: "slack", configuration: { "event_type" => "dm_message" } } ])
    end
    raw = Slack::Messages::Message.new(ts: REPLY, thread_ts: THREAD, user: OPERATOR, text: "yes")
    @answer = OperatorDmReplyDelivery::Answer.new(dm: dm, message: McpEvents::SlackMessage.new(channel_id: DM, raw: raw), question: nil, edit_state: OperatorDmEditCheck::UNKNOWN)
  end

  teardown do
    @triggers&.each(&:destroy)
    HumanMessage.where(session_id: @session&.id).delete_all
    @session&.destroy
    @operator.update!(slack_user_ids: @slack_ids)
  end

  # What a trigger does with the reply: claim it, then deliver it. Leaves its claim pointing at the
  # session, as every path does.
  def settle(trigger)
    condition = TriggerCondition.find(trigger.trigger_conditions.first.id)
    key = TriggerEventClaim.slack_event_key(DM, REPLY)
    TriggerEventClaim.claim!(condition, [ key ], via: "webhook")
    session = OperatorDmReplyDelivery.deliver!(@answer, condition: condition)
    TriggerEventClaim.attach_session!(condition, [ key ], session) if session
    session
  end

  test "both triggers find it delivered, and it is delivered once" do
    second = race(holding: -> { settle(@triggers.first) }) { ActiveRecord::Base.transaction { settle(@triggers.last) } }

    assert_equal @session.id, second&.id, "the second trigger must see the delivery, or it starts a router"
    assert_equal 1, @session.enqueued_messages.count
    assert_equal 1, @session.human_messages.count
    assert_equal 1, OperatorDmReply.where(channel_id: DM).count
  end

  test "a reply being routed is not delivered as well" do
    routed = lambda do
      condition = @triggers.first.trigger_conditions.first
      assert_nil OperatorDmReply.claim_message!(DM, REPLY)
      TriggerEventClaim.claim!(condition, [ TriggerEventClaim.slack_event_key(DM, REPLY) ], via: "webhook", session_id: @session.id)
    end

    assert_nil race(holding: routed) { ActiveRecord::Base.transaction { settle(@triggers.last) } }
    assert_equal 0, @session.human_messages.count
    assert_equal 0, OperatorDmReply.where(channel_id: DM).count
  end

  private

  # Run +contend+ on its own connection while +holding+'s transaction is open, and return its value.
  def race(holding:, &contend)
    held = Queue.new
    release = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        ActiveRecord::Base.transaction { holding.call; held << true; release.pop }
      end
    end
    holder.join(1)&.value unless held.pop(timeout: 10)
    contender = Thread.new { ActiveRecord::Base.connection_pool.with_connection { contend.call } }
    sleep 0.3
    assert contender.alive?, "the second trigger must wait for the first"
    release << true
    holder.join(10)
    contender.value
  ensure
    release << true
  end
end
