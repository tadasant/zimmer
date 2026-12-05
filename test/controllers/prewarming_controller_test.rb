# frozen_string_literal: true

require "test_helper"

class PrewarmingControllerTest < ActionDispatch::IntegrationTest
  test "shows an empty state, not zeros, before any outcome is recorded" do
    get prewarming_path

    assert_response :success
    assert_select "h1", "Prewarming"
    assert_select "#prewarming-empty"
    assert_select "#prewarming-headline", count: 0
    assert_select "#strategy-warm-clone"
    assert_select "#strategy-warm-process"
    assert_select "#strategy-live-standby"
  end

  test "shows hit rate and latency once outcomes exist" do
    session = Session.create!(title: "s", prompt: "x", git_root: "https://github.com/test/repo.git", branch: "main",
                              metadata: { "agent_root_key" => "quick-router", "warm_clone" => "claimed" })
    SessionTokenUsage.create!(request_id: "req_prewarm", model: "claude-opus-5", session_id: session.id,
                              called_at: session.created_at + 6.5, input_tokens: 1, output_tokens: 1)

    get prewarming_path(days: 1)

    assert_response :success
    assert_select "#prewarming-empty", count: 0
    assert_select "#prewarming-headline", text: /100%/
    assert_select "#prewarming-latency td", text: "6.5s"
    assert_select "#prewarming-by-root td", text: "quick-router"
    assert_select "a[aria-current=page]", text: "24 hours"
  end

  test "the dashboard menu links Prewarming in both navs" do
    get root_path

    assert_select "a[href='#{prewarming_path}']", minimum: 2
  end
end
