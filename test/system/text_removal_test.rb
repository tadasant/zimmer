require "application_system_test_case"
require "support/session_files_sandbox"

# The whole path in a browser, at phone width: type a value, see where it is, confirm, and
# read the transcript without it. The card number is a published test number.
class TextRemovalTest < ApplicationSystemTestCase
  include ActiveJob::TestHelper
  include SessionFilesSandbox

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
    shot "1-form"
    click_button "Preview"

    assert_text "2 places found"
    assert_text "lines 1"
    assert_link fork.id.to_s
    assert_no_text "4111"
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
    assert_no_text "4111"
    shot "4-transcript"
  end

  private

  # For a PR that changes the page. Off unless a directory is named.
  def shot(name)
    directory = ENV["TEXT_REMOVAL_SHOTS"].presence or return
    page.save_screenshot(File.join(directory, "#{name}.png"))
  end
end
