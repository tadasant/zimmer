# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The session page's notes panel renders the stored markdown, server-side and
# sanitized, as the preview the WYSIWYG editor (markdown_editor_controller.js)
# replaces once it loads — and keeps the markdown itself, untouched, in the
# textarea that the editor and the autosave read. Notes are written by agents,
# so their HTML is untrusted input.
class SessionNotesRenderingTest < ActionDispatch::IntegrationTest
  NOTE = <<~MD
    # Batch Laptop-Gated Sessions

    **Goal:** clear the queue. Tracking in [PR #1770](https://github.com/tadasant/zimmer/pull/1770).

    ## Priority to-dos

    1. **Approve the custody grant** for `strad-hostd`
    2. Re-run the installer
       - confirm it is clean

    - [ ] batch the approvals
    - [x] list the sessions

    > none of this runs while the laptop sleeps

    Bad [click me](javascript:alert(1)) <script>window.__pwned = 1</script> <img src=x onerror="window.__pwned = 1">
  MD

  setup do
    Session.any_instance.stubs(:broadcast_status_change)
    @session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "x",
      title: "Notes rendering", status: :needs_input, session_notes: NOTE)
  end

  def previews
    css_select("[data-markdown-editor-target='preview']")
  end

  test "the notes panel renders the markdown — headings, lists, links, emphasis, code, quotes, to-dos" do
    get session_path(@session)
    assert_response :success

    # The mobile drawer and the desktop sidebar each carry one.
    assert_equal 2, previews.size
    preview = previews.first
    assert_equal "Batch Laptop-Gated Sessions", preview.at_css("h1")&.text
    assert_equal "Priority to-dos", preview.at_css("h2")&.text
    assert_equal "Approve the custody grant", preview.at_css("ol > li strong")&.text
    assert_equal "confirm it is clean", preview.at_css("ol li ul li")&.text&.strip
    assert_equal "https://github.com/tadasant/zimmer/pull/1770", preview.at_css("a[href^='https']")["href"]
    assert_equal "strad-hostd", preview.at_css("code")&.text
    assert preview.at_css("blockquote"), "a blockquote renders"
    assert_equal 2, preview.css("input[type='checkbox']").size, "GFM task items render as checkboxes"
  end

  test "agent-written HTML and unsafe links are neutralized in the rendered notes" do
    get session_path(@session)

    previews.each do |preview|
      assert_empty preview.css("script"), "a <script> in notes must not render as an element"
      assert_empty preview.css("img"), "an <img onerror> in notes must not render as an element"
      assert_empty preview.css("[onerror]")
      assert_empty preview.css("a[href^='javascript']"), "a javascript: link must not be clickable"
      assert_includes preview.text, "click me"
      assert_includes preview.text, "<script>", "raw HTML shows as its own text"
    end
  end

  test "the textarea the editor saves through holds the stored markdown verbatim" do
    get session_path(@session)

    sources = css_select("textarea[data-markdown-editor-target='source']")
    assert_equal 2, sources.size
    sources.each do |textarea|
      assert_equal NOTE, textarea.text.delete_prefix("\n")
      assert_equal "input->session-notes#onInput", textarea["data-action"]
    end
  end

  test "a session with no notes shows the placeholder rather than an empty panel" do
    @session.update!(session_notes: nil)
    get session_path(@session)

    assert_includes previews.first.text, "Add notes about this session"
  end
end
