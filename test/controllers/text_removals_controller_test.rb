# frozen_string_literal: true

require "test_helper"
require "support/session_files_sandbox"
require "support/text_removal_leak_assertions"

class TextRemovalsControllerTest < ActionDispatch::IntegrationTest
  include SessionFilesSandbox
  include TextRemovalLeakAssertions

  CARD = "4111 1111 1111 1111"

  setup do
    @session = Session.create!(title: "s", prompt: "x", git_root: "https://github.com/test/repo.git", branch: "main", status: :needs_input)
    @session.update!(transcript: %({"text":"gate code: 731"}\n{"text":"#{CARD}"}\n))
  end

  test "preview, confirm and result, without the value in any response or log line" do
    io = StringIO.new
    Rails.logger.broadcast_to(logger = ActiveSupport::Logger.new(io))
    post text_removals_path, params: { session_ids: " #{@session.id}, ", kind: "value", removal_value: CARD }
    removal = TextRemoval.last
    assert_redirected_to text_removal_path(removal)
    assert_equal "no-store", response.headers["Cache-Control"]
    follow_redirect!
    assert_select "[data-testid=text-removal-status]", /1 place/
    assert_select "[data-testid=text-removal-not-covered]", /backups/
    assert_not_leaked(/4111/, response.body, ids: [ removal.id, @session.id ])

    post confirm_text_removal_path(removal), params: { expected_count: 9 }
    assert_match(/Nothing was changed/, flash[:alert])
    assert_enqueued_with(job: TextRemovalJob, args: [ removal.id ]) { post confirm_text_removal_path(removal), params: { expected_count: 1 } }
    perform_enqueued_jobs(only: TextRemovalJob)
    get text_removal_path(removal)
    assert_select "[data-testid=text-removal-status]", /Removed from 1 place/
    assert_equal %({"text":"gate code: 731"}\n{"text":"[TEXT REMOVED]"}\n), @session.reload.transcript
    assert_equal [ "web", "web" ], [ removal.reload.previewed_by, removal.confirmed_by ]
    # The whole number: four digits alone turn up in a digest by chance.
    assert_no_match(/4111.?1111/, io.string)
    assert_match(/removal_value/, io.string)
  ensure
    Rails.logger.stop_broadcasting_to(logger) if logger
  end

  test "a short value is located, for somebody to choose from, or removed after its label" do
    post text_removals_path, params: { session_ids: @session.id, kind: "value", removal_value: "731" }
    located = TextRemoval.last
    get text_removal_path(located)
    assert_select "input[name='events[]'][value='#{@session.id}:0.0']"
    assert_select "form[action='#{confirm_text_removal_path(located)}']", false
    assert_not_leaked(/731/, response.body, ids: [ located.id, @session.id ])
    assert_select "input[type=checkbox][name=copies][checked]"
    post confirm_text_removal_path(located), params: { expected_count: located.match_count }
    assert_match(/too short/, flash[:alert])
    post text_removals_path, params: { kind: "events", copies: "0", events: [ "#{@session.id}:0" ] }
    get text_removal_path(TextRemoval.last)
    assert_select "[data-testid=text-removal-status]", /in other events, logs and prompts stays/
    assert_select "input[type=checkbox][name=copies][checked]", false
    assert_equal [ 1, [ @session.id ] ], TextRemoval.last.then { |removal| [ removal.match_count, removal.session_ids ] }

    post text_removals_path, params: { session_ids: @session.id, kind: "value", removal_value: "731", removal_after: "gate code" }
    assert_equal 1, TextRemoval.last.match_count
  end

  test "the other two kinds" do
    post text_removals_path, params: { session_ids: @session.id, kind: "pattern", pattern: "payment_card" }
    assert_equal "Payment card numbers", TextRemoval.last.target
    post text_removals_path, params: { session_ids: @session.id, kind: "after", removal_after: "gate code", take: "digits", line: "0" }
    assert_match(/line 0/, TextRemoval.last.target)
    assert_no_difference("TextRemoval.count") { post text_removals_path, params: { session_ids: @session.id, kind: "after", removal_after: "gate code", take: "digits", line: "1" } }
  end

  test "the form is prefilled from a link, and the record is in the supervisor panel" do
    get text_removals_path(session_ids: "12")
    assert_select "input[name=session_ids][value='12']"
    get settings_path
    assert_select "a[href='#{text_removals_path}']"
    get "/supervisor/text_removals"
    assert_response :success
  end
end
