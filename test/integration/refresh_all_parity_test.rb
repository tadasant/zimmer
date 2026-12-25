# frozen_string_literal: true

require "test_helper"

# "Refresh All" is one action behind three doors: the web button, the REST endpoint the iOS app
# uses, and the MCP tool. This pins which resting sessions each of them may resume.
class RefreshAllParityTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  API_KEY = "refresh-all-parity-key"

  setup do
    @original_api_keys = ENV["API_KEYS"]
    ENV["API_KEYS"] = API_KEY
    Session.update_all(status: Session.statuses[:archived])
    @session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "p",
                               session_id: SecureRandom.uuid, status: :running)
  end

  teardown { ENV["API_KEYS"] = @original_api_keys }

  DOORS = {
    web: ->(test) { test.post test.refresh_all_sessions_url },
    rest: ->(test) { test.post test.refresh_all_api_v1_sessions_url, headers: { "X-API-Key" => API_KEY } },
    mcp: ->(_test) {
      Mcp::Tools::ActionSession.new(context: Mcp::Context.new(tool_groups: "sessions")).call("action" => "refresh_all")
    }
  }.freeze

  DOORS.each do |door, refresh_all|
    # The agent process is alive, waiting for the answer. Resuming takes the question off the
    # action queue with nobody having answered it, and the answer can no longer wake the session.
    test "#{door} refresh all leaves a session waiting on an approval alone" do
      elicitation = Elicitation.create!(session: @session, request_id: SecureRandom.uuid, mode: "form",
                                        message: "Approve?", expires_at: 10.minutes.from_now)
      assert @session.reload.needs_input? && @session.blocked_on_elicitation?

      assert_no_enqueued_jobs(only: AgentSessionJob) { refresh_all.call(self) }

      assert_predicate @session.reload, :needs_input?
      assert_predicate @session, :blocked_on_elicitation?

      elicitation.resolve!(action: "accept")
      assert_predicate @session.reload, :running?, "answering must still hand the turn back to the agent"
    end

    test "#{door} refresh all continues a paused session that no one paused by hand" do
      @session.update_columns(status: Session.statuses[:needs_input])

      assert_enqueued_jobs(1, only: AgentSessionJob) { refresh_all.call(self) }

      assert_not_predicate @session.reload, :needs_input?
    end

    test "#{door} refresh all leaves a session a person paused alone" do
      @session.update_columns(status: Session.statuses[:needs_input], metadata: { "paused_by" => "user" })

      assert_no_enqueued_jobs(only: AgentSessionJob) { refresh_all.call(self) }

      assert_predicate @session.reload, :needs_input?
    end
  end
end
