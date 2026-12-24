# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class OperatorDmDeliveryTest < ActiveSupport::TestCase
  include OperatorDmTestHelpers

  setup do
    @session = sessions(:running)
    @session.update!(title: "Fix <the> thing")
    set_up_operator
  end

  test "the DM goes to the admin's first Slack ID, titled and linked" do
    result = deliver
    assert result.sent?
    assert_equal @operator.display_name, result.recipient

    post = @posts.sole
    assert_equal DM_CHANNEL, post[:channel]
    assert_equal false, post[:retry_timeouts], "a timed-out post may have landed"
    assert_equal "*Fix &lt;the&gt; thing*\nI need a key\n<#{AppUrl.base_url}/sessions/#{@session.id}|Open session #{@session.id}>", post[:text]
    assert_equal [ "sent", nil ], OperatorDm.latest.slice(:status, :error).values
  end

  test "words in the message cannot mention a channel or forge a link" do
    deliver(body: "<!channel> see <https://evil.example|your bank>")
    assert_includes @posts.sole[:text], "&lt;!channel&gt; see &lt;https://evil.example|your bank&gt;"
  end

  test "the same key is sent once, and again only after its window" do
    assert deliver(window: 1.hour).sent?
    assert deliver(window: 1.hour).duplicate?
    assert_equal 1, @posts.size

    travel 61.minutes do
      assert deliver(window: 1.hour).sent?
      assert deliver.duplicate?, "with no window the key holds for good"
    end
    assert_equal 2, @posts.size
    assert_equal 1, OperatorDm.count
  end

  test "each reason nobody can be reached is said, and asks Slack nothing" do
    SlackService.expects(:open_dm).never
    @operator.update!(slack_user_ids: [])
    assert_match(/has no Slack user ID.*supervisor\/users/, deliver.error)

    User.stubs(:admin).returns(nil)
    assert_match(/No operator/, deliver.error)

    SlackService.stubs(:configured?).returns(false)
    result = deliver
    assert_match(/Slack is not configured/, result.error)
    assert result.failed?
    assert_not result.retryable
    assert_equal "failed", OperatorDm.sole.status
  end

  test "Slack refusing is a failure that names the reason and not the operator's ID" do
    SlackService.stubs(:open_dm).raises(SlackService::ApiError.new("missing_scope for #{OPERATOR_SLACK_ID}", code: "missing_scope"))
    result = deliver
    assert result.failed?
    assert_not result.retryable
    assert_equal "missing_scope for the operator", result.error
  end

  test "a failure before the post can be tried again, and then sends" do
    SlackService.stubs(:open_dm).raises(SlackService::TransientError, "network")
    result = deliver
    assert result.failed?
    assert result.retryable

    SlackService.stubs(:open_dm).returns(DM_CHANNEL)
    assert deliver.sent?
  end

  test "a rate-limited post did not land, so it can be tried again" do
    SlackService.stubs(:post_message).raises(SlackService::RateLimitedError.new("slow down"))
    result = deliver
    assert result.failed?
    assert result.retryable
  end

  test "a refused post is a failure that is not retried" do
    SlackService.stubs(:post_message).raises(SlackService::ApiError.new("account_inactive"))
    result = deliver
    assert result.failed?
    assert_not result.retryable
  end

  test "a post with no clear answer is unconfirmed and never sent again" do
    [ SlackService::TransientError.new("timed out"), RuntimeError.new("bad reply") ].each_with_index do |error, index|
      SlackService.stubs(:post_message).raises(error)
      assert deliver(dedup_key: "k#{index}").unconfirmed?

      SlackService.expects(:post_message).never
      result = deliver(dedup_key: "k#{index}")
      assert result.unconfirmed?
      assert_equal error.message, result.error
      assert_not result.retryable
      SlackService.unstub(:post_message)
    end
  end

  test "a DM cut off mid-post is not sent again" do
    OperatorDm.create!(kind: "test", dedup_key: "key", status: "sending", attempted_at: 1.day.ago)
    Rails.logger.expects(:error).with(regexp_matches(/may not have arrived.*cut off/))
    assert deliver.unconfirmed?
    assert_empty @posts
    assert_equal "unconfirmed", OperatorDm.sole.status
  end

  test "a failure does not write over a DM another attempt sent meanwhile" do
    SlackService.stubs(:open_dm).with do
      OperatorDm.create!(kind: "test", dedup_key: "key", status: "sent", attempted_at: Time.current)
    end.raises(SlackService::TransientError, "network")
    assert deliver.duplicate?
    assert_equal "sent", OperatorDm.sole.status
  end

  test "a failure pages once, not per stop" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    SlackService.stubs(:configured?).returns(false)
    Rails.logger.expects(:error).once
    deliver(dedup_key: "a")
    deliver(dedup_key: "b")
  end

  test "a DM about no session links the page it names" do
    OperatorDmDelivery.deliver(kind: "test", dedup_key: "x", heading: "2 decisions", body: "a", path: "/issues")
    assert_equal "*2 decisions*\na\n<#{AppUrl.base_url}/issues|Open Zimmer>", @posts.sole[:text]
  end

  private

  def deliver(**options)
    OperatorDmDelivery.deliver(kind: "test", dedup_key: "key", session: @session, body: "I need a key", **options)
  end
end
