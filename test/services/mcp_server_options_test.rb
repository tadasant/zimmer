# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The list every human-facing picker and REST server list is built from. Its job
# is to carry one fact the catalog cannot supply: whether Zimmer can actually
# start each server. Getting that wrong in either direction is expensive — a
# server wrongly flagged is one a human stops using, and a server wrongly cleared
# is a session that dies at prepare time.
class McpServerOptionsTest < ActiveSupport::TestCase
  setup { McpServerOptions::Cache.reset }

  teardown do
    Mocha::Mockery.instance.teardown
  end

  test "carries every catalog server, flagged, rather than filtering any out" do
    options = with_mixed_availability_catalog { McpServerOptions.all }

    assert_equal %w[context7 zimmer-self-session strad-secrets-staging-rw strad-secrets-oauth],
      options.map { |o| o[:name] },
      "the picker shows the whole catalog in catalog order — omission is get_configs's remedy, not this one"
  end

  # The one surface that answers "did the budget I declared in the catalog take
  # effect?" without a shell on the box: the catalog entry is authored in another
  # repository, a value Zimmer refuses is only a log line, and the config file it
  # lands in sits inside a session clone.
  test "carries the startup budget a catalog entry declares, and nil for the ones that declare none" do
    options = with_mixed_availability_catalog { McpServerOptions.all }

    assert_equal 20, option_for(options, "context7")[:startup_timeout_sec]
    assert_nil option_for(options, "zimmer-self-session")[:startup_timeout_sec],
      "nil is the catalog being silent, which is a different fact from asking for the default"
  end

  test "a server whose required variable does not resolve is flagged, and the reason names the variable" do
    options = with_mixed_availability_catalog { McpServerOptions.all }
    option = option_for(options, "strad-secrets-staging-rw")

    assert option[:unavailable]
    assert_equal "STRAD_STAGING_API_KEY unresolved", option[:unavailable_reason]
  end

  test "the reason is plain text — a backtick would render as a backtick in the picker" do
    options = with_mixed_availability_catalog { McpServerOptions.all }

    refute_includes option_for(options, "strad-secrets-staging-rw")[:unavailable_reason], "`"
  end

  test "a redraw takes the last list built, by any process, and does not probe in the caller" do
    holding_lists do
      with_mixed_availability_catalog do
        McpServerOptions.all
        McpServerOptions::Cache.reset
        ConnectorStatusProbe.expects(:all).never

        assert option_for(McpServerOptions.for_redraw, "strad-secrets-staging-rw")[:unavailable]
      end
    end
  end

  test "an old list is still what the redraw gets, and is rebuilt once behind it" do
    holding_lists do
      with_mixed_availability_catalog do
        McpServerOptions.all
        McpServerOptions::Cache.reset
        queued = []
        McpServerOptions.background = ->(work) { queued << work }

        travel 2.minutes do
          2.times { assert_equal 4, McpServerOptions.for_redraw.size }
          assert_equal 1, queued.size, "redraws while one rebuild is out do not start another"

          Thread.new(&queued.shift).join # as production runs it
          McpServerOptions.for_redraw
          assert_empty queued, "the rebuilt list is fresh"
        end
      end
    end
  end

  test "a slow rebuild does not undo the list of a page loaded while it ran" do
    holding_lists do
      newer = { options: [ { name: "from the page" } ], built_at: 1.second.from_now }
      ConnectorStatusProbe.stubs(:all).with { Rails.cache.write(McpServerOptions::HELD_CACHE_KEY, newer) }.returns([])

      McpServerOptions.all
      McpServerOptions::Cache.reset

      assert_equal newer[:options], McpServerOptions.for_redraw
    end
  end

  test "with nothing held yet a redraw offers the whole catalog, flagging nothing" do
    holding_lists do
      with_mixed_availability_catalog do
        McpServerOptions.background = ->(_work) { }

        options = McpServerOptions.for_redraw

        assert_equal 4, options.size
        assert(options.none? { |option| option[:unavailable] })
      end
    end
  end

  test "a rebuild that fails does not stop the next one" do
    holding_lists do
      ServersConfig.stubs(:all).returns([])
      McpServerOptions.stubs(:build).raises("no catalog")
      McpServerOptions.background = ->(work) { work.call }
      McpServerOptions.for_redraw

      assert_not McpServerOptions.instance_variable_get(:@building)
    end
  end

  test "a server the catalog declares unavailable is flagged with the catalog's own reason" do
    options = with_mixed_availability_catalog { McpServerOptions.all }
    option = option_for(options, "strad-secrets-oauth")

    assert option[:unavailable]
    assert_equal "The endpoint accepts only static bearer tokens and exposes no OAuth discovery.",
      option[:unavailable_reason]
  end

  test "a healthy server carries no flag and no reason" do
    options = with_mixed_availability_catalog { McpServerOptions.all }
    option = option_for(options, "context7")

    assert_equal false, option[:unavailable]
    assert_nil option[:unavailable_reason]
    assert_equal "Context7", option[:title]
    assert_equal "Up-to-date library documentation lookup.", option[:description]
  end

  # The failure mode worth guarding: "the secret store did not answer" is not
  # the same fact as "this secret is not set". Flagging a working server during
  # a store blip would send a human off to seed a credential that is already
  # there — and it would hit every server at once. ConnectorStatusProbe keeps
  # those states out of BLOCKING_STATES for exactly this reason; this pins that
  # the picker inherits the decision rather than re-deciding it.
  test "a server whose secret store could not be reached is NOT flagged" do
    outage = SecretsInterpolator::Resolution.new(
      state: :unavailable, error: StandardError.new("Parameter Store timed out")
    )
    options = with_mixed_availability_catalog(resolution: outage) { McpServerOptions.all }
    option = option_for(options, "strad-secrets-staging-rw")

    assert_equal false, option[:unavailable],
      "an indeterminate answer must not read as unavailable — reporting it as usable is the cheaper mistake"
    assert_nil option[:unavailable_reason]
  end

  test "the same partition get_configs makes" do
    options = with_mixed_availability_catalog { McpServerOptions.all }
    probed = with_mixed_availability_catalog { ConnectorStatusProbe.all }

    assert_equal probed.reject(&:available?).map(&:server_name).sort,
      options.select { |o| o[:unavailable] }.map { |o| o[:name] }.sort,
      "the human surfaces and the agent surface must not disagree about which servers cannot start"
  end

  # A picker that renders nothing is far worse than a picker without flags: the
  # form would offer no servers at all, which reads as an empty catalog.
  test "falls back to the catalog when the readiness computation fails outright" do
    ConnectorStatusProbe.stubs(:all).raises(StandardError, "probe exploded")

    options = with_mixed_availability_catalog { McpServerOptions.all }

    assert_equal 4, options.size
    assert options.none? { |o| o[:unavailable] }, "say nothing rather than claim everything is broken"
    assert options.all? { |o| o[:title].present? }
  end

  # A single PATCH to a session's mcp_servers reaches this three times — the
  # broadcast callback, the OAuth park, and the action's own turbo-stream locals
  # — and each one used to pay for a full probe.
  test "the probe runs once per request, however many callers ask" do
    ConnectorStatusProbe.expects(:all).once.returns([])

    McpServerOptions::Cache.reset
    3.times { McpServerOptions.all }
  end

  test "the memo does not outlive the request" do
    with_mixed_availability_catalog { McpServerOptions.all }
    McpServerOptions::Cache.reset

    ConnectorStatusProbe.expects(:all).once.returns([])
    McpServerOptions.all
  end

  test "the fallback says why in the log" do
    ConnectorStatusProbe.stubs(:all).raises(StandardError, "probe exploded")

    entries = capture_log_entries do
      with_mixed_availability_catalog { McpServerOptions.all }
    end

    assert_match(/McpServerOptions.*falling back to catalog.*probe exploded/, entries.map(&:last).join("\n"))
  end

  private

  # The suite's cache store keeps nothing.
  def holding_lists(&block)
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new, &block)
  end
end
