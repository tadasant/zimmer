# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The class is kept only for rows an older image queued; see the job.
class SessionProvenanceBroadcastJobTest < ActiveSupport::TestCase
  test "a row queued by an older image finishes without rendering or broadcasting" do
    session = sessions(:running)
    SessionsController.expects(:render).never

    captured = capture_turbo_broadcasts { SessionProvenanceBroadcastJob.perform_now(session.id) }

    assert_empty captured
  end
end
