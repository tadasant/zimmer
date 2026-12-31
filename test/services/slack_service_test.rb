# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "ostruct"

class SlackServiceTest < ActiveSupport::TestCase
  setup do
    SlackService.reset!
    # Built here because building it reads ENV, which these tests stub one name of.
    SecretProviders.chain
  end

  teardown do
    SlackService.reset!
    Mocha::Mockery.instance.teardown
  end

  test "configured? returns false when SLACK_BOT_TOKEN is not set" do
    SecretsLoader.stubs(:get).with("SLACK_BOT_TOKEN").returns(nil)
    ENV.stubs(:[]).with("SLACK_BOT_TOKEN").returns(nil)
    assert_not SlackService.configured?
  end

  test "configured? returns true when SLACK_BOT_TOKEN is set via SecretsLoader" do
    SecretsLoader.stubs(:get).with("SLACK_BOT_TOKEN").returns("xoxb-test-token")
    assert SlackService.configured?
  end

  test "client raises ConfigurationError when not configured" do
    SecretsLoader.stubs(:get).with("SLACK_BOT_TOKEN").returns(nil)
    ENV.stubs(:[]).with("SLACK_BOT_TOKEN").returns(nil)

    error = assert_raises(SlackService::ConfigurationError) do
      SlackService.client
    end
    assert_includes error.message, "SLACK_BOT_TOKEN is not configured"
  end

  # Stands in for the Parameter Store link: answers from a hash, or raises the way
  # ParameterStoreProvider does when the store cannot be reached.
  class FakeStore
    def initialize(values = {}, error: nil)
      @values = values
      @error = error
    end

    def name = "parameter_store"

    def get(variable)
      raise @error if @error

      @values[variable].presence
    end

    def has?(variable) = !get(variable).nil?
    def invalidate(_variable = nil) = nil
  end

  def use_chain(*links)
    SecretProviders.stubs(:chain).returns(SecretProviders::Chain.new(links))
  end

  test "the bot token resolves from the Parameter Store when nothing else holds it" do
    use_chain(FakeStore.new({ "SLACK_BOT_TOKEN" => "xoxb-from-store" }), SecretProviders::Env.new({}))

    assert SlackService.configured?
    assert_equal "xoxb-from-store", SlackService.client.token
  end

  test "the store wins over encrypted credentials and ENV, which still work as fallbacks" do
    SecretsLoader.stubs(:get).with("SLACK_BOT_TOKEN").returns("xoxb-from-credentials")
    env = SecretProviders::Env.new({ "SLACK_BOT_TOKEN" => "xoxb-from-env" })

    use_chain(FakeStore.new({ "SLACK_BOT_TOKEN" => "xoxb-from-store" }), SecretProviders::RailsCredentials.new, env)
    assert_equal "xoxb-from-store", SlackService.client.token

    SlackService.reset!
    use_chain(FakeStore.new, SecretProviders::RailsCredentials.new, env)
    assert_equal "xoxb-from-credentials", SlackService.client.token

    SlackService.reset!
    SecretsLoader.stubs(:get).with("SLACK_BOT_TOKEN").returns(nil)
    use_chain(FakeStore.new, SecretProviders::RailsCredentials.new, env)
    assert_equal "xoxb-from-env", SlackService.client.token
  end

  test "an unreachable store reads as not configured, logging the error class and never a value" do
    use_chain(FakeStore.new(error: ParameterStore::StoreError.new("boom", 503)), SecretProviders::Env.new({ "SLACK_BOT_TOKEN" => "xoxb-env" }))
    log = StringIO.new
    Rails.stubs(:logger).returns(ActiveSupport::Logger.new(log))

    assert_not SlackService.configured?
    assert_raises(SlackService::ConfigurationError) { SlackService.client }
    assert_match(/could not resolve SLACK_BOT_TOKEN: ParameterStore::StoreError/, log.string)
    assert_no_match(/xoxb/, log.string)
  end

  test "a rotated token also forgets the cached bot user id" do
    values = { "SLACK_BOT_TOKEN" => "xoxb-old" }
    use_chain(FakeStore.new(values))
    SlackService.client
    SlackService.instance_variable_set(:@bot_user_id, "U_OLD_BOT")

    values["SLACK_BOT_TOKEN"] = "xoxb-new"
    SlackService.client
    assert_nil SlackService.instance_variable_get(:@bot_user_id)
  end

  test "a rotated token in the store rebuilds the client" do
    values = { "SLACK_BOT_TOKEN" => "xoxb-old" }
    use_chain(FakeStore.new(values))

    first = SlackService.client
    assert_same first, SlackService.client

    values["SLACK_BOT_TOKEN"] = "xoxb-new"
    second = SlackService.client
    assert_not_same first, second
    assert_equal "xoxb-new", second.token
  end

  test "resolving the token from the store does not publish it into the process environment" do
    previous = ENV.delete("SLACK_BOT_TOKEN")
    use_chain(FakeStore.new({ "SLACK_BOT_TOKEN" => "xoxb-from-store" }))

    SlackService.client
    assert_nil ENV["SLACK_BOT_TOKEN"], "agent sessions inherit ENV; the store-resolved token must stay out of it"
  ensure
    ENV["SLACK_BOT_TOKEN"] = previous if previous
  end

  test "the alert channel resolves from the Parameter Store" do
    use_chain(FakeStore.new({ "ENG_ALERTS_SLACK_CHANNEL_ID" => "C0ALERTS" }))

    assert_equal "C0ALERTS", SlackService.alert_channel_id
  end

  test "client is configured with timeouts to fail fast" do
    SecretsLoader.stubs(:get).with("SLACK_BOT_TOKEN").returns("xoxb-test-token")

    client = SlackService.client
    # Verify timeout constants are reasonable (not too long)
    assert SlackService::OPEN_TIMEOUT <= 10, "OPEN_TIMEOUT should be 10 seconds or less"
    assert SlackService::TIMEOUT <= 15, "TIMEOUT should be 15 seconds or less"

    # Verify the client was created (it should use the timeouts internally)
    assert_kind_of Slack::Web::Client, client
  end

  test "list_channels calls Slack API with correct parameters" do
    mock_client = mock("slack_client")
    mock_response = OpenStruct.new(
      channels: [
        OpenStruct.new(id: "C123", name: "general", is_private: false),
        OpenStruct.new(id: "C456", name: "random", is_private: false)
      ],
      response_metadata: nil
    )

    mock_client.expects(:conversations_list).with(
      types: "public_channel,private_channel",
      exclude_archived: true,
      limit: 200,
      cursor: nil
    ).returns(mock_response)

    SlackService.stubs(:client).returns(mock_client)

    channels = SlackService.list_channels
    assert_equal 2, channels.length
    assert_equal "C123", channels[0].id
    assert_equal "general", channels[0].name
  end

  test "list_member_channels returns only channels the bot is a member of" do
    member_channel = OpenStruct.new(id: "C123", name: "general", is_member: true)
    non_member_channel = OpenStruct.new(id: "C456", name: "random", is_member: false)

    SlackService.stubs(:list_channels).returns([ member_channel, non_member_channel ])

    channels = SlackService.list_member_channels
    assert_equal 1, channels.length
    assert_equal "C123", channels[0].id
    assert_equal "general", channels[0].name
  end

  test "list_member_channels returns empty array when no member channels" do
    non_member_channel = OpenStruct.new(id: "C456", name: "random", is_member: false)

    SlackService.stubs(:list_channels).returns([ non_member_channel ])

    channels = SlackService.list_member_channels
    assert_empty channels
  end

  # nil and [] are NOT the same thing here, and the difference is load-bearing: an
  # unrestricted bot_mention condition (the default) has an empty allow-list, and
  # "everyone" cannot be enumerated as a list of user IDs, so it passes nil. These
  # exercise the real method body -- the poller tests stub this method out, so only
  # these would catch it blowing up or filtering everything away.
  test "list_dm_channels with nil user_ids returns every DM" do
    SlackService.stubs(:client).returns(stub_im_client)

    channels = SlackService.list_dm_channels(user_ids: nil)

    assert_equal %w[D1 D2], channels.map(&:id)
  end

  test "list_dm_channels defaults to every DM when user_ids is omitted" do
    SlackService.stubs(:client).returns(stub_im_client)

    assert_equal %w[D1 D2], SlackService.list_dm_channels.map(&:id)
  end

  test "list_dm_channels with user_ids returns only those users' DMs" do
    SlackService.stubs(:client).returns(stub_im_client)

    channels = SlackService.list_dm_channels(user_ids: %w[U222])

    assert_equal %w[D2], channels.map(&:id)
  end

  test "list_dm_channels with an empty user_ids array returns nothing" do
    SlackService.stubs(:client).returns(stub_im_client)

    assert_empty SlackService.list_dm_channels(user_ids: [])
  end

  private

  def stub_im_client
    mock_client = mock("slack_client")
    mock_client.stubs(:conversations_list).returns(
      OpenStruct.new(
        channels: [
          OpenStruct.new(id: "D1", user: "U111"),
          OpenStruct.new(id: "D2", user: "U222")
        ],
        response_metadata: nil
      )
    )
    mock_client
  end

  test "get_channel_history calls Slack API with correct parameters" do
    mock_client = mock("slack_client")
    mock_response = OpenStruct.new(
      messages: [
        OpenStruct.new(ts: "1704067200.000000", text: "Hello"),
        OpenStruct.new(ts: "1704067100.000000", text: "World")
      ]
    )

    mock_client.expects(:conversations_history).with(
      channel: "C123",
      limit: 100
    ).returns(mock_response)

    SlackService.stubs(:client).returns(mock_client)

    messages = SlackService.get_channel_history("C123")
    assert_equal 2, messages.length
    assert_equal "Hello", messages[0].text
  end

  test "get_channel_history accepts oldest parameter" do
    mock_client = mock("slack_client")
    mock_response = OpenStruct.new(messages: [])

    mock_client.expects(:conversations_history).with(
      channel: "C123",
      limit: 50,
      oldest: "1704067200.000000"
    ).returns(mock_response)

    SlackService.stubs(:client).returns(mock_client)

    SlackService.get_channel_history("C123", oldest: "1704067200.000000", limit: 50)
  end

  test "get_message_permalink calls Slack API with correct parameters" do
    mock_client = mock("slack_client")
    mock_response = OpenStruct.new(permalink: "https://workspace.slack.com/archives/C123/p1704067200000000")

    mock_client.expects(:chat_getPermalink).with(
      channel: "C123",
      message_ts: "1704067200.000000"
    ).returns(mock_response)

    SlackService.stubs(:client).returns(mock_client)

    permalink = SlackService.get_message_permalink("C123", "1704067200.000000")
    assert_equal "https://workspace.slack.com/archives/C123/p1704067200000000", permalink
  end

  test "get_user calls Slack API with correct parameters" do
    mock_client = mock("slack_client")
    mock_user = OpenStruct.new(
      id: "U123",
      name: "johndoe",
      real_name: "John Doe",
      profile: OpenStruct.new(display_name: "John D")
    )
    mock_response = OpenStruct.new(user: mock_user)

    mock_client.expects(:users_info).with(user: "U123").returns(mock_response)

    SlackService.stubs(:client).returns(mock_client)

    user = SlackService.get_user("U123")
    assert_equal "U123", user.id
    assert_equal "John Doe", user.real_name
  end

  test "get_user_name returns display name when available" do
    mock_user = OpenStruct.new(
      profile: OpenStruct.new(display_name: "John D"),
      real_name: "John Doe",
      name: "johndoe"
    )

    SlackService.stubs(:get_user).returns(mock_user)

    name = SlackService.get_user_name("U123")
    assert_equal "John D", name
  end

  test "get_user_name falls back to real_name when display_name is blank" do
    mock_user = OpenStruct.new(
      profile: OpenStruct.new(display_name: ""),
      real_name: "John Doe",
      name: "johndoe"
    )

    SlackService.stubs(:get_user).returns(mock_user)

    name = SlackService.get_user_name("U123")
    assert_equal "John Doe", name
  end

  test "with_error_handling wraps Slack API errors" do
    mock_client = mock("slack_client")
    slack_error = Slack::Web::Api::Errors::SlackError.new("channel_not_found")

    mock_client.expects(:conversations_info).with(channel: "C123").raises(slack_error)

    SlackService.stubs(:client).returns(mock_client)

    error = assert_raises(SlackService::ApiError) do
      SlackService.get_channel("C123")
    end
    assert_includes error.message, "Slack API error"
  end

  test "with_error_handling retries on network errors and succeeds" do
    mock_response = OpenStruct.new(channel: OpenStruct.new(id: "C123", name: "general"))

    # Create a test client that fails twice then succeeds
    test_client = Object.new
    test_client.instance_variable_set(:@call_count, 0)
    test_client.instance_variable_set(:@mock_response, mock_response)
    def test_client.conversations_info(channel:)
      @call_count += 1
      case @call_count
      when 1 then raise Faraday::TimeoutError.new("timeout")
      when 2 then raise Faraday::ConnectionFailed.new("connection failed")
      else @mock_response
      end
    end
    def test_client.call_count
      @call_count
    end

    SlackService.stubs(:client).returns(test_client)
    SlackService.stubs(:sleep) # Don't actually sleep in tests

    channel = SlackService.get_channel("C123")
    assert_equal "C123", channel.id
    assert_equal 3, test_client.call_count
  end

  test "with_error_handling raises after max retries exceeded" do
    # Create a test client that always fails with timeout
    test_client = Object.new
    test_client.instance_variable_set(:@call_count, 0)
    def test_client.conversations_info(channel:)
      @call_count += 1
      raise Faraday::TimeoutError.new("timeout")
    end
    def test_client.call_count
      @call_count
    end

    SlackService.stubs(:client).returns(test_client)
    SlackService.stubs(:sleep) # Don't actually sleep in tests

    error = assert_raises(SlackService::ApiError) do
      SlackService.get_channel("C123")
    end
    assert_includes error.message, "Network error communicating with Slack"
    assert_equal 4, test_client.call_count # 1 initial + MAX_RETRIES (3)
    # Transient, so a caller with a job slot can defer instead of alerting.
    assert_kind_of SlackService::TransientError, error
  end

  test "with_error_handling does not retry Slack API errors" do
    # Create a test client that fails with Slack API error
    test_client = Object.new
    test_client.instance_variable_set(:@call_count, 0)
    def test_client.conversations_info(channel:)
      @call_count += 1
      raise Slack::Web::Api::Errors::SlackError.new("channel_not_found")
    end
    def test_client.call_count
      @call_count
    end

    SlackService.stubs(:client).returns(test_client)

    assert_raises(SlackService::ApiError) do
      SlackService.get_channel("C123")
    end
    assert_equal 1, test_client.call_count # No retries for API errors
  end

  # #1255: Slack's server-side failures come back as HTTP 200 with ok: false, so
  # the client raises them as SlackError subclasses, not Faraday errors. They are
  # a blip like a timeout, not a bad request, so they retry and then hand back a
  # TransientError the poller defers on instead of paging.
  test "a Slack server-side error retries with backoff and then raises TransientError" do
    test_client = Object.new
    test_client.instance_variable_set(:@call_count, 0)
    def test_client.conversations_list(**)
      @call_count += 1
      raise Slack::Web::Api::Errors::FatalError.new("fatal_error")
    end
    def test_client.call_count
      @call_count
    end

    SlackService.stubs(:client).returns(test_client)
    sleep_delays = []
    SlackService.stubs(:sleep).with { |delay| sleep_delays << delay; true }

    error = assert_raises(SlackService::TransientError) do
      SlackService.list_member_channels
    end
    assert_equal "fatal_error", error.code
    assert_includes error.message, "fatal_error"
    assert_equal 4, test_client.call_count # 1 initial + MAX_RETRIES (3)
    assert_equal [ 1, 2, 4 ], sleep_delays
  end

  test "a Slack server-side error that clears within the budget succeeds" do
    test_client = Object.new
    test_client.instance_variable_set(:@call_count, 0)
    def test_client.conversations_list(**)
      @call_count += 1
      raise Slack::Web::Api::Errors::InternalError.new("internal_error") if @call_count == 1

      OpenStruct.new(channels: [ OpenStruct.new(id: "C1", is_member: true) ], response_metadata: nil)
    end
    def test_client.call_count
      @call_count
    end

    SlackService.stubs(:client).returns(test_client)
    SlackService.stubs(:sleep)

    assert_equal [ "C1" ], SlackService.list_member_channels.map(&:id)
    assert_equal 2, test_client.call_count
  end

  test "every Slack server-side error code is transient, matched on the code string" do
    SlackService.stubs(:sleep)

    SlackService::SERVER_SIDE_ERROR_CODES.each do |code|
      mock_client = mock("slack_client")
      # A bare SlackError carrying the code, not the generated subclass: the match
      # is on the code Slack sent, whichever class the client maps it to.
      mock_client.stubs(:conversations_info).raises(Slack::Web::Api::Errors::SlackError.new(code))
      SlackService.stubs(:client).returns(mock_client)

      error = assert_raises(SlackService::TransientError, code) { SlackService.get_channel("C123") }
      assert_equal code, error.code
    end
  end

  test "post_message hands a server-side error straight back instead of risking a double post" do
    mock_client = mock("slack_client")
    mock_client.expects(:chat_postMessage).once.raises(Slack::Web::Api::Errors::FatalError.new("fatal_error"))
    SlackService.stubs(:client).returns(mock_client)
    SlackService.expects(:sleep).never

    error = assert_raises(SlackService::TransientError) do
      SlackService.post_message(channel: "C123", text: "hello")
    end
    assert_equal "fatal_error", error.code
  end

  test "a non-transient Slack error code raises ApiError at once, without retrying or sleeping" do
    test_client = Object.new
    test_client.instance_variable_set(:@call_count, 0)
    def test_client.conversations_info(channel:)
      @call_count += 1
      raise Slack::Web::Api::Errors::ChannelNotFound.new("channel_not_found")
    end
    def test_client.call_count
      @call_count
    end

    SlackService.stubs(:client).returns(test_client)
    SlackService.expects(:sleep).never

    error = assert_raises(SlackService::ApiError) { SlackService.get_channel("C123") }
    assert_not_kind_of SlackService::TransientError, error
    assert_equal "channel_not_found", error.code
    assert_equal 1, test_client.call_count
  end

  test "network retries back off exponentially instead of a flat cadence" do
    mock_response = OpenStruct.new(channel: OpenStruct.new(id: "C123"))

    # Create a test client that fails 3 times then succeeds
    test_client = Object.new
    test_client.instance_variable_set(:@call_count, 0)
    test_client.instance_variable_set(:@mock_response, mock_response)
    def test_client.conversations_info(channel:)
      @call_count += 1
      if @call_count < 4
        raise Faraday::TimeoutError.new("timeout")
      else
        @mock_response
      end
    end

    SlackService.stubs(:client).returns(test_client)

    # Track sleep calls to verify the delay doubles per attempt
    sleep_delays = []
    SlackService.stubs(:sleep).with { |delay| sleep_delays << delay; true }

    SlackService.get_channel("C123")
    assert_equal [ 1, 2, 4 ], sleep_delays
  end

  test "backoff_delay doubles per attempt and is capped at RETRY_MAX_DELAY" do
    delays = (1..6).map { |attempt| SlackService.send(:backoff_delay, attempt) }
    assert_equal [ 1, 2, 4, 8, 8, 8 ], delays
    assert delays.all? { |d| d <= SlackService::RETRY_MAX_DELAY }
  end

  test "with_error_handling respects a short rate limit retry_after in process" do
    mock_response = OpenStruct.new(channel: OpenStruct.new(id: "C123"))

    # Create a mock TooManyRequestsError with retry_after
    rate_limit_error = Slack::Web::Api::Errors::TooManyRequestsError.allocate
    rate_limit_error.instance_variable_set(:@response, nil)
    def rate_limit_error.retry_after
      5 # Slack says wait 5 seconds - short enough to ride out in process
    end
    def rate_limit_error.message
      "ratelimited"
    end

    # Create a test client that gets rate limited once then succeeds
    test_client = Object.new
    test_client.instance_variable_set(:@call_count, 0)
    test_client.instance_variable_set(:@mock_response, mock_response)
    test_client.instance_variable_set(:@rate_limit_error, rate_limit_error)
    def test_client.conversations_info(channel:)
      @call_count += 1
      if @call_count == 1
        raise @rate_limit_error
      else
        @mock_response
      end
    end
    def test_client.call_count
      @call_count
    end

    SlackService.stubs(:client).returns(test_client)

    # Track sleep calls to verify we use Slack's retry_after value
    sleep_delays = []
    SlackService.stubs(:sleep).with { |delay| sleep_delays << delay; true }

    channel = SlackService.get_channel("C123")
    assert_equal "C123", channel.id
    assert_equal 2, test_client.call_count
    assert_equal [ 5 ], sleep_delays # Used Slack's retry_after value
  end

  # The #77 regression: a `total_limit: 1` poller that sleeps out a long
  # rate-limit window IS Slack polling for the whole instance while it sleeps,
  # and every cron tick that lands in that window is rejected outright. So a wait
  # too long to be worth holding a thread for comes back as an exception carrying
  # the wait, for the caller to reschedule against.
  test "with_error_handling hands back a long rate limit wait instead of sleeping on it" do
    rate_limit_error = Slack::Web::Api::Errors::TooManyRequestsError.allocate
    rate_limit_error.instance_variable_set(:@response, nil)
    def rate_limit_error.retry_after
      60 # Slack says wait a full minute
    end
    def rate_limit_error.message
      "ratelimited"
    end

    test_client = Object.new
    test_client.instance_variable_set(:@call_count, 0)
    test_client.instance_variable_set(:@rate_limit_error, rate_limit_error)
    def test_client.conversations_info(channel:)
      @call_count += 1
      raise @rate_limit_error
    end
    def test_client.call_count
      @call_count
    end

    SlackService.stubs(:client).returns(test_client)

    sleep_delays = []
    SlackService.stubs(:sleep).with { |delay| sleep_delays << delay; true }

    error = assert_raises(SlackService::RateLimitedError) do
      SlackService.get_channel("C123")
    end

    assert_equal 60, error.retry_after
    assert_empty sleep_delays, "should not have slept in the caller's thread"
    assert_equal 1, test_client.call_count, "should not have retried in process"
    # Still an ApiError, so existing callers that rescue it keep working.
    assert_kind_of SlackService::ApiError, error
  end

  test "with_error_handling uses the base delay when rate limit has no retry_after" do
    mock_response = OpenStruct.new(channel: OpenStruct.new(id: "C123"))

    # Create a mock TooManyRequestsError without retry_after
    rate_limit_error = Slack::Web::Api::Errors::TooManyRequestsError.allocate
    rate_limit_error.instance_variable_set(:@response, nil)
    def rate_limit_error.retry_after
      nil # No retry_after provided
    end
    def rate_limit_error.message
      "ratelimited"
    end

    # Create a test client that gets rate limited once then succeeds
    test_client = Object.new
    test_client.instance_variable_set(:@call_count, 0)
    test_client.instance_variable_set(:@mock_response, mock_response)
    test_client.instance_variable_set(:@rate_limit_error, rate_limit_error)
    def test_client.conversations_info(channel:)
      @call_count += 1
      if @call_count == 1
        raise @rate_limit_error
      else
        @mock_response
      end
    end
    def test_client.call_count
      @call_count
    end

    SlackService.stubs(:client).returns(test_client)

    # Track sleep calls to verify we use fixed delay when no retry_after
    sleep_delays = []
    SlackService.stubs(:sleep).with { |delay| sleep_delays << delay; true }

    channel = SlackService.get_channel("C123")
    assert_equal "C123", channel.id
    assert_equal 2, test_client.call_count
    assert_equal [ 1 ], sleep_delays # Used RETRY_BASE_DELAY
  end

  test "get_thread_replies calls Slack API and excludes parent message" do
    mock_client = mock("slack_client")
    mock_response = OpenStruct.new(
      messages: [
        OpenStruct.new(ts: "1704067200.000000", text: "Parent message"),
        OpenStruct.new(ts: "1704067300.000000", text: "Reply 1"),
        OpenStruct.new(ts: "1704067400.000000", text: "Reply 2")
      ],
      response_metadata: nil
    )

    mock_client.expects(:conversations_replies).with(
      channel: "C123",
      ts: "1704067200.000000",
      limit: 100,
      cursor: nil
    ).returns(mock_response)

    SlackService.stubs(:client).returns(mock_client)

    replies = SlackService.get_thread_replies("C123", "1704067200.000000")
    assert_equal 2, replies.length
    assert_equal "Reply 1", replies[0].text
    assert_equal "Reply 2", replies[1].text
  end

  test "get_thread_replies passes oldest parameter to filter replies" do
    mock_client = mock("slack_client")
    mock_response = OpenStruct.new(
      messages: [
        OpenStruct.new(ts: "1704067200.000000", text: "Parent message"),
        OpenStruct.new(ts: "1704067400.000000", text: "New reply only")
      ],
      response_metadata: nil
    )

    mock_client.expects(:conversations_replies).with(
      channel: "C123",
      ts: "1704067200.000000",
      limit: 100,
      cursor: nil,
      oldest: "1704067300.000000"
    ).returns(mock_response)

    SlackService.stubs(:client).returns(mock_client)

    replies = SlackService.get_thread_replies("C123", "1704067200.000000", oldest: "1704067300.000000")
    assert_equal 1, replies.length
    assert_equal "New reply only", replies[0].text
  end

  test "get_messages_since paginates through results" do
    mock_client = mock("slack_client")

    # First page with cursor
    first_response = OpenStruct.new(
      messages: [
        OpenStruct.new(ts: "1704067300.000000", text: "Message 1", bot_id: nil, thread_ts: nil)
      ],
      response_metadata: OpenStruct.new(next_cursor: "next_page_cursor")
    )

    # Second page without cursor (end of results)
    second_response = OpenStruct.new(
      messages: [
        OpenStruct.new(ts: "1704067400.000000", text: "Message 2", bot_id: nil, thread_ts: nil)
      ],
      response_metadata: nil
    )

    mock_client.expects(:conversations_history).with(
      channel: "C123",
      oldest: "1704067200.000000",
      limit: 100,
      cursor: nil
    ).returns(first_response)

    mock_client.expects(:conversations_history).with(
      channel: "C123",
      oldest: "1704067200.000000",
      limit: 100,
      cursor: "next_page_cursor"
    ).returns(second_response)

    SlackService.stubs(:client).returns(mock_client)

    messages = SlackService.get_messages_since("C123", since_ts: "1704067200.000000")
    # Results should be reversed (oldest first)
    assert_equal 2, messages.length
    assert_equal "Message 2", messages[0].text
    assert_equal "Message 1", messages[1].text
  end

  # === DM sending (open_dm / post_message / send_dm) ===

  test "open_dm returns the IM channel id for a user" do
    mock_client = mock("slack_client")
    SlackService.stubs(:client).returns(mock_client)
    mock_client.expects(:conversations_open).with(users: "U0BFTSUN8MD").returns(
      OpenStruct.new(channel: OpenStruct.new(id: "D123"))
    )

    assert_equal "D123", SlackService.open_dm("U0BFTSUN8MD")
  end

  test "open_dm raises ArgumentError without a user id" do
    assert_raises(ArgumentError) { SlackService.open_dm(nil) }
    assert_raises(ArgumentError) { SlackService.open_dm("") }
  end

  test "open_dm raises ApiError when Slack returns no channel" do
    mock_client = mock("slack_client")
    SlackService.stubs(:client).returns(mock_client)
    mock_client.expects(:conversations_open).returns(OpenStruct.new(channel: nil))

    error = assert_raises(SlackService::ApiError) { SlackService.open_dm("U1") }
    assert_includes error.message, "no DM channel"
  end

  test "open_dm surfaces a missing scope as a non-retried ApiError" do
    # Counted by hand rather than with mocha cardinality: this file's teardown
    # calls Mocha::Mockery.instance.teardown, which resets without verifying, so
    # an `.once` here would never fail. The attempt count IS the assertion — a
    # scope does not grow back, so retrying would just burn the rate limit.
    attempts = 0
    fake_client = Object.new
    fake_client.define_singleton_method(:conversations_open) do |**_args|
      attempts += 1
      raise Slack::Web::Api::Errors::SlackError, "missing_scope"
    end
    SlackService.stubs(:client).returns(fake_client)
    SlackService.stubs(:sleep)

    error = assert_raises(SlackService::ApiError) { SlackService.open_dm("U1") }
    assert_includes error.message, "missing_scope"
    assert_equal 1, attempts, "a permission error must not be retried"
  end

  test "post_message posts text and blocks to a channel" do
    mock_client = mock("slack_client")
    SlackService.stubs(:client).returns(mock_client)
    blocks = [ { type: "section" } ]
    mock_client.expects(:chat_postMessage).with(channel: "D123", text: "hello", blocks: blocks).returns(true)

    SlackService.post_message(channel: "D123", text: "hello", blocks: blocks)
  end

  test "post_message omits blocks when not given" do
    mock_client = mock("slack_client")
    SlackService.stubs(:client).returns(mock_client)
    mock_client.expects(:chat_postMessage).with(channel: "C1", text: "hi").returns(true)

    SlackService.post_message(channel: "C1", text: "hi")
  end

  test "post_message threads the post under thread_ts when given" do
    mock_client = mock("slack_client")
    SlackService.stubs(:client).returns(mock_client)
    mock_client.expects(:chat_postMessage).with(channel: "C1", text: "hi", thread_ts: "1.0").returns(true)

    SlackService.post_message(channel: "C1", text: "hi", thread_ts: "1.0")
  end

  test "post_message raises ArgumentError without a channel" do
    assert_raises(ArgumentError) { SlackService.post_message(channel: nil, text: "hi") }
  end

  test "post_message retries a network error and succeeds" do
    attempts = 0
    fake_client = Object.new
    fake_client.define_singleton_method(:chat_postMessage) do |**_args|
      attempts += 1
      raise Faraday::TimeoutError, "timeout" if attempts < 3
      true
    end
    SlackService.stubs(:client).returns(fake_client)
    SlackService.stubs(:sleep)

    SlackService.post_message(channel: "C1", text: "hi")
    assert_equal 3, attempts
  end

  test "post_message with retry_timeouts: false does not resend a timed-out post" do
    attempts = 0
    fake_client = Object.new
    fake_client.define_singleton_method(:chat_postMessage) do |**_args|
      attempts += 1
      raise Faraday::TimeoutError, "timeout"
    end
    SlackService.stubs(:client).returns(fake_client)
    SlackService.stubs(:sleep)

    assert_raises(SlackService::TransientError) do
      SlackService.post_message(channel: "C1", text: "hi", retry_timeouts: false)
    end
    assert_equal 1, attempts
  end

  # Through the real client, whose middleware re-raises these as its own error classes.
  test "post_message with retry_timeouts: false posts once however the network fails" do
    SlackService.stubs(:sleep)
    [ Net::ReadTimeout.new, Errno::ECONNRESET.new ].each do |failure|
      SlackService.stubs(:client).returns(Slack::Web::Client.new(token: "xoxb-test"))
      Faraday::Adapter::NetHttp.any_instance.expects(:perform_request).once.raises(failure)

      assert_raises(SlackService::TransientError, failure.inspect) do
        SlackService.post_message(channel: "C1", text: "hi", retry_timeouts: false)
      end
      Faraday::Adapter::NetHttp.any_instance.unstub(:perform_request)
    end
  end

  test "send_dm opens the conversation then posts into it" do
    mock_client = mock("slack_client")
    SlackService.stubs(:client).returns(mock_client)
    mock_client.expects(:conversations_open).with(users: "U9").returns(
      OpenStruct.new(channel: OpenStruct.new(id: "D9"))
    )
    mock_client.expects(:chat_postMessage).with(channel: "D9", text: "ping").returns(true)

    SlackService.send_dm(user_id: "U9", text: "ping")
  end

  # --- reactions ----------------------------------------------------------------------

  def slack_api_error(klass, code)
    klass.new(code)
  end

  test "add_reaction reacts as the bot" do
    mock_client = mock("slack_client")
    mock_client.expects(:reactions_add).with(channel: "C1", timestamp: "1.2", name: "hourglass_flowing_sand").returns(OpenStruct.new(ok: true))
    SlackService.stubs(:client).returns(mock_client)

    assert_equal :added, SlackService.add_reaction(channel: "C1", timestamp: "1.2", name: "hourglass_flowing_sand")
  end

  test "add_reaction treats a reaction the bot already left as done" do
    mock_client = mock("slack_client")
    mock_client.expects(:reactions_add).raises(slack_api_error(Slack::Web::Api::Errors::AlreadyReacted, "already_reacted"))
    SlackService.stubs(:client).returns(mock_client)

    assert_equal :already_present, SlackService.add_reaction(channel: "C1", timestamp: "1.2", name: "x")
  end

  test "add_reaction without reactions:write raises an ApiError carrying Slack's code, once" do
    mock_client = mock("slack_client")
    mock_client.expects(:reactions_add).once.raises(slack_api_error(Slack::Web::Api::Errors::MissingScope, "missing_scope"))
    SlackService.stubs(:client).returns(mock_client)

    error = assert_raises(SlackService::ApiError) do
      SlackService.add_reaction(channel: "C1", timestamp: "1.2", name: "x")
    end
    assert_equal "missing_scope", error.code
  end

  test "add_reaction lets a rate limit through for the caller to retry" do
    mock_client = mock("slack_client")
    mock_client.expects(:reactions_add).raises(Slack::Web::Api::Errors::TooManyRequestsError.new(OpenStruct.new(headers: { "retry-after" => "30" })))
    SlackService.stubs(:client).returns(mock_client)

    assert_raises(SlackService::RateLimitedError) do
      SlackService.add_reaction(channel: "C1", timestamp: "1.2", name: "x")
    end
  end

  test "remove_reaction removes, and treats a reaction that is not there as done" do
    mock_client = mock("slack_client")
    mock_client.expects(:reactions_remove).with(channel: "C1", timestamp: "1.2", name: "x").returns(OpenStruct.new(ok: true))
    mock_client.expects(:reactions_remove).with(channel: "C1", timestamp: "1.3", name: "x")
      .raises(slack_api_error(Slack::Web::Api::Errors::NoReaction, "no_reaction"))
    SlackService.stubs(:client).returns(mock_client)

    assert_equal :removed, SlackService.remove_reaction(channel: "C1", timestamp: "1.2", name: "x")
    assert_equal :absent, SlackService.remove_reaction(channel: "C1", timestamp: "1.3", name: "x")
  end

  test "remove_reaction on a message that is gone raises with the code" do
    mock_client = mock("slack_client")
    mock_client.expects(:reactions_remove).raises(slack_api_error(Slack::Web::Api::Errors::MessageNotFound, "message_not_found"))
    SlackService.stubs(:client).returns(mock_client)

    error = assert_raises(SlackService::ApiError) do
      SlackService.remove_reaction(channel: "C1", timestamp: "1.2", name: "x")
    end
    assert_equal "message_not_found", error.code
  end

  test "get_thread_until returns the messages before one, across pages, and refuses a thread too long to reach the end of" do
    page = ->(ts, cursor) { OpenStruct.new(messages: ts.map { |t| OpenStruct.new(ts: t) }, response_metadata: OpenStruct.new(next_cursor: cursor)) }
    mock_client = mock
    SlackService.stubs(:client).returns(mock_client)
    mock_client.stubs(:conversations_replies).with { |args| args[:cursor].nil? && args[:latest] == "9.0" }.returns(page.(%w[1.0 2.0], "next"))
    mock_client.stubs(:conversations_replies).with { |args| args[:cursor] == "next" }.returns(page.(%w[1.0 3.0 9.0], ""))

    assert_equal %w[1.0 2.0 3.0], SlackService.get_thread_until("C1", "1.0", before: "9.0", pages: 2).map(&:ts)
    error = assert_raises(SlackService::ApiError) { SlackService.get_thread_until("C1", "1.0", before: "9.0", pages: 1) }
    assert_equal "thread_too_long", error.code
  end

  # One paged answer per cursor, asserting every page is asked for with +params+.
  def stub_pages(method, params, *pages)
    client = mock
    SlackService.stubs(:client).returns(client)
    pages.each_with_index do |messages, index|
      last = index == pages.size - 1
      client.expects(method).with(**params, limit: 200, cursor: index.zero? ? nil : "page#{index}")
        .returns(OpenStruct.new(messages: messages, response_metadata: OpenStruct.new(next_cursor: last ? "" : "page#{index + 1}")))
    end
  end

  def said(user, ts, thread_ts: nil) = OpenStruct.new(user: user, ts: ts, thread_ts: thread_ts)

  test "posted_in_thread? reads pages until it finds a message of the user's before the moment" do
    params = { channel: "C1", ts: "1.0", latest: "9.0" }

    stub_pages(:conversations_replies, params, [ said("U1", "1.0") ], [ said("UBOT", "5.0") ])
    assert SlackService.posted_in_thread?("C1", "1.0", "UBOT", before: "9.0")

    stub_pages(:conversations_replies, params, [ said("U1", "1.0") ], [ said("UBOT", "9.0") ])
    assert_not SlackService.posted_in_thread?("C1", "1.0", "UBOT", before: "9.0")
  end

  test "posted_top_level? counts top-level posts, not thread replies broadcast to the channel" do
    params = { channel: "C1", oldest: "2.0", latest: "9.0" }

    stub_pages(:conversations_history, params, [ said("UBOT", "8.0", thread_ts: "1.0"), said("U1", "7.0") ])
    assert_not SlackService.posted_top_level?("C1", "UBOT", after: "2.0", before: "9.0")

    stub_pages(:conversations_history, params, [ said("UBOT", "3.0", thread_ts: "3.0") ])
    assert SlackService.posted_top_level?("C1", "UBOT", after: "2.0", before: "9.0")
  end
end
