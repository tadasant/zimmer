require "application_system_test_case"

# A session's own request for help, in a browser at phone width: the question is on the
# board card, the form is on the session's page, and sending the answer hands it to the
# session with the record that a person gave it.
class RequestHelpTest < ApplicationSystemTestCase
  include ActiveJob::TestHelper

  setup do
    page.driver.browser.manage.window.resize_to(390, 1400)
    @session = Session.create!(
      title: "Import the customer export",
      prompt: "Import the export",
      status: :needs_input,
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    @help = Elicitation.create!(
      session: @session,
      request_id: "help-#{SecureRandom.uuid}",
      kind: "help",
      mode: "form",
      message: "The export has 14 rows with no email. Skip them, or stop so you can fix the file?",
      requested_schema: {
        "type" => "object",
        "properties" => {
          "choice" => { "type" => "string", "title" => "What to do", "enum" => [ "Skip the rows", "Stop" ] },
          "note" => { "type" => "string", "title" => "Anything else" }
        },
        "required" => [ "choice" ]
      },
      meta: { "field_order" => %w[choice note] },
      tool_name: "request_help"
    )
  end

  teardown do
    page.driver.browser.manage.window.resize_to(1400, 900)
  end

  test "the question is on the board card, and the answer goes back to the session as a person's" do
    visit root_path(view: "board_v2")
    assert_selector "[data-session-asking]", text: "Asks: The export has 14 rows with no email."
    assert_fits_the_screen
    scroll_to find("[data-session-asking]"), align: :center
    shot "1-board-card"

    visit session_path(@session)
    within "#elicitation_#{@help.id}" do
      assert_text "This session is asking for help"
      assert_text "Skip them, or stop so you can fix the file?"
      assert_button "Send answer"
      assert_button "Decline"
      assert_button "Dismiss"
      assert_equal [ "What to do *", "Anything else" ], all("label").map { |label| label.text.squish }
    end
    assert_fits_the_screen
    shot "2-session-page"

    within "#elicitation_#{@help.id}" do
      select "Skip the rows", from: "What to do"
      fill_in "Anything else", with: "Log the skipped ids"
      shot "3-filled-in"
      click_button "Send answer"
    end

    assert_no_selector "#elicitation_#{@help.id}"
    assert_eventually("the request for help is answered") { @help.reload.status == "accept" }
    assert_equal({ "choice" => "Skip the rows", "note" => "Log the skipped ids" }, @help.response_content)
    assert_equal "person", @help.answerer
    assert_equal "web_ui", @help.answered_via

    perform_enqueued_jobs(only: ElicitationAnswerDeliveryJob)

    prompt = @session.reload.metadata["pending_follow_up_prompt"].to_s
    assert_includes prompt, "[ANSWER TO YOUR REQUEST FOR HELP]"
    assert_includes prompt, "- choice: Skip the rows"
    assert_includes prompt, "Answered by: a person, through the Zimmer web UI."
    assert_not_equal "needs_input", @session.status
    assert_equal "web_ui.elicitation_answer", HumanMessage.where(session: @session).last.entry_point
  end

  private

  def assert_fits_the_screen
    assert_operator page.evaluate_script("document.documentElement.scrollWidth"), :<=, page.evaluate_script("window.innerWidth")
  end

  # For a PR that changes the page. Off unless a directory is named.
  def shot(name)
    directory = ENV["REQUEST_HELP_SHOTS"].presence or return
    page.save_screenshot(File.join(directory, "#{name}.png"))
  end
end
