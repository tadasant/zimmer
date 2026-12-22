require "application_system_test_case"
require "support/session_files_sandbox"
require "support/text_removal_leak_assertions"

# The whole path in a browser, at phone width: type a value, see where it is, confirm, and
# read the transcript without it. The card number is a published test number.
class TextRemovalTest < ApplicationSystemTestCase
  include ActiveJob::TestHelper
  include SessionFilesSandbox
  include TextRemovalLeakAssertions

  test "an operator removes a value from a session" do
    session = Session.create!(title: "Fill in the form", prompt: "Read the form", git_root: "https://github.com/test/repo.git", branch: "main", status: :needs_input)
    fork = Session.create!(title: "Fork", prompt: "x", git_root: "https://github.com/test/repo.git", branch: "main", status: :needs_input, metadata: { "forked_from_session_id" => session.id })
    session.update!(transcript: [
      { type: "user", uuid: "u1", timestamp: Time.current.iso8601, message: { role: "user", content: "Read the form" } },
      { type: "assistant", uuid: "u2", timestamp: Time.current.iso8601, message: { role: "assistant", content: [ { type: "text", text: "The form lists card 4111 1111 1111 1111, and a delivery window of 9 to 12." } ] } }
    ].map { |event| JSON.generate(event) + "\n" }.join)
    session.logs.create!(level: "info", content: "Read 4111-1111-1111-1111")
    page.driver.browser.manage.window.resize_to(390, 1400)

    visit text_removals_path(session_ids: session.id)
    fill_in "removal_value", with: "4111111111111111"
    assert_field "removal_value", with: "4111111111111111"
    shot "1-form"
    click_button "Preview"

    assert_text "2 places found"
    assert_text "lines 1"
    assert_link fork.id.to_s
    assert_not_leaked(/4111/, page.text, ids: [ TextRemoval.last.id, session.id, fork.id ])
    assert_operator page.evaluate_script("document.documentElement.scrollWidth"), :<=, page.evaluate_script("window.innerWidth")
    shot "2-preview"
    accept_confirm { click_button "Remove from 2 places" }
    assert_text "Reload"
    perform_enqueued_jobs(only: TextRemovalJob)
    click_link "Reload"
    assert_text "Removed from 2 places."
    shot "3-result"

    visit session_path(session)
    assert_text "The form lists card [TEXT REMOVED], and a delivery window of 9 to 12."
    assert_not_leaked(/4111/, page.text, ids: [ TextRemoval.last.id, session.id, fork.id ])
    shot "4-transcript"
  end

  test "an operator finds a short value and removes one event that holds it, not the other" do
    result = { type: "tool_result", tool_use_id: "toolu_a", content: "gate pin 731" }
    session = Session.create!(title: "Pins", prompt: "x", git_root: "https://github.com/test/repo.git", branch: "main", status: :needs_input)
    session.update!(transcript: [
      { type: "assistant", uuid: "u1", timestamp: "2026-01-01T09:00:00Z", message: { role: "assistant", content: [ { type: "tool_use", id: "toolu_a", name: "Read", input: { file_path: "/x/notes.txt" } } ] } },
      { type: "user", uuid: "u2", timestamp: "2026-01-01T09:00:01Z", message: { role: "user", content: [ result ] }, toolUseResult: { file: "gate pin 731" } },
      { type: "api-request-blob", hash: "h", message: { role: "user", content: [ result ] } },
      { type: "assistant", uuid: "u3", timestamp: "2026-01-01T09:00:02Z", message: { role: "assistant", content: [ { type: "text", text: "There are 731 lines." } ] } }
    ].map { |event| JSON.generate(event) + "\n" }.join)
    page.driver.browser.manage.window.resize_to(390, 1400)

    visit text_removals_path(session_ids: session.id)
    fill_in "removal_value", with: "731"
    assert_field "removal_value", with: "731"
    click_button "Preview"
    assert_text "too short to remove wherever it appears"
    assert_no_button "Remove from"
    assert_operator page.evaluate_script("document.documentElement.scrollWidth"), :<=, page.evaluate_script("window.innerWidth")
    shot "5-choose"
    find("input[value='#{session.id}:1.0']").check
    click_button "Preview only the ticked events"
    accept_confirm { click_button "Remove from 2 places" }
    assert_text "Reload"
    perform_enqueued_jobs(only: TextRemovalJob)
    assert_equal [ 1, 2 ], session.reload.transcript.lines.each_index.select { |index| session.transcript.lines[index].include?("[TEXT REMOVED]") }
    assert_not_includes session.transcript, "gate pin"
    assert_includes session.transcript, "There are 731 lines."
  end

  private

  # For a PR that changes the page. Off unless a directory is named.
  def shot(name)
    directory = ENV["TEXT_REMOVAL_SHOTS"].presence or return
    page.save_screenshot(File.join(directory, "#{name}.png"))
  end
end
