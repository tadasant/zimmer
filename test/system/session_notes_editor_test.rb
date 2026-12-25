# frozen_string_literal: true

require "application_system_test_case"

# The session notes panel in a real browser: the WYSIWYG markdown editor
# (markdown_editor_controller.js over vendor/javascript/notes_editor.js).
#
# What only a browser can prove: the editor loads and renders the note, an
# agent-written note survives the trip through the editor's document unchanged,
# agent-written HTML stays inert, markdown shortcuts typed into the document
# become formatting, and what autosave writes back is markdown.
class SessionNotesEditorTest < ApplicationSystemTestCase
  NOTE = <<~MD
    # Batch Laptop-Gated Sessions and Approvals

    **Goal:** clear every session waiting on the laptop. Tracking in [PR #1770](https://github.com/tadasant/zimmer/pull/1770).

    Touches `app/models/session.rb` and [the model](app/models/session.rb): snake_case_name, R&D, 5 * 3, [draft], ~2 min.

    ## Priority to-dos

    1. **Approve the custody grant** for `strad-hostd` — blocks 4 sessions
    2. Re-run `hostd/install/install.sh` on the Mac
       - confirm `strad-hostd messages` is clean
       - then restart the daemon
    3. *Optional:* prune stale Tailscale nodes

    ## Checklist

    - [x] list every laptop-gated session
    - [ ] batch the approvals

    > none of this can run while the laptop is asleep

    ```sh
    strad-hostd messages --since 1h
    ```
  MD

  # Whitespace marked normalizes for HTML but a note has to keep (noteWhitespace and
  # NotesTaskList in scripts/notes-editor/entry.js).
  WHITESPACE_NOTES = {
    "indentation of unfenced YAML" => "---\ntitle: x\nsidebar:\n  order: 3\n---",
    "indentation of a continuation line" => "deploy:\n  region: nyc\n    size: small",
    "indentation after a hard break" => "first  \n  second",
    "a blank line ending a code block" => "```\ncode\n\n```\n\nafter",
    "extra blank lines above a to-do list" => "# Heading\n\n\n\n- [ ] one\n- [x] two",
    "extra blank lines between a paragraph and a to-do list" => "text\n\n\n\n- [ ] one"
  }.freeze

  # Raw HTML is read back as the characters it is, so escaping inside it would add
  # backslashes on every save.
  HTML_NOTES = {
    "markdown characters inside an HTML block" => "<details>\nrun `x_y_` *now*\n</details>",
    "text under a stray closing tag" => "</pre>\nrun `x`",
    "markdown characters inside a tag" => "see <x a=\"*b*\"> there",
    "an entity inside a tag" => "see <x a=\"&amp;lt;b&amp;gt;\"> there",
    "an indented HTML block" => " <div>\n*a*",
    "an HTML block in a quote" => "> <div>\n> *a*\n> </div>",
    "an HTML block opening a list item" => "- <div>\n  *a*\n  </div>\n- b",
    "escaped text beside a tag in a heading" => "## <div> \\*a\\*",
    "escaped text beside a tag in a to-do" => "- [ ] <div> \\*a\\*",
    "escaped text beside a tag in a table" => "\n| a           |\n| ----------- |\n| <div> \\*a\\* |",
    "escaped text beside a tag in bold" => "**<div> \\*a\\* b**"
  }.freeze

  # The desktop sidebar's editor; the mobile drawer holds a second, synced copy.
  EDITOR = ".hidden.lg\\:flex .ProseMirror"

  setup do
    page.driver.browser.manage.window.resize_to(1400, 1000)
    @session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "x",
      title: "Notes editor", status: :needs_input, session_notes: NOTE)
  end

  def round_trip(note)
    page.evaluate_async_script(<<~JS, note)
      const [note, done] = arguments
      import("notes_editor").then((lib) => done(lib.roundTrip(note)))
    JS
  end

  def visit_ready(session = @session)
    visit session_path(session)
    assert_selector "[data-controller='markdown-editor'][data-markdown-editor-ready='true']", count: 2, visible: :all
  end

  def wait_for_saved_notes(timeout: 10)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      notes = @session.reload.session_notes
      return notes if yield(notes)
      flunk "autosave never wrote the expected notes; last saw: #{notes.inspect}" if
        Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep 0.2
    end
  end

  test "the note renders as a document you edit in place" do
    visit_ready

    within EDITOR do
      assert_selector "h1", text: "Batch Laptop-Gated Sessions and Approvals"
      assert_selector "h2", text: "Priority to-dos"
      assert_selector "ol > li strong", text: "Approve the custody grant"
      assert_selector "ol li ul li", text: "then restart the daemon"
      assert_selector "a[href='https://github.com/tadasant/zimmer/pull/1770']", text: "PR #1770"
      assert_selector "ul[data-type='taskList'] li[data-checked='true']", text: "list every laptop-gated session"
      assert_selector "blockquote"
      assert_selector "pre code", text: "strad-hostd messages --since 1h"
    end
    assert_equal "true", find(EDITOR)["contenteditable"]
    assert_no_selector "[data-markdown-editor-target='source']", visible: true
  end

  test "an agent-written note round-trips through the editor unchanged" do
    visit_ready

    assert_equal NOTE.rstrip, round_trip(NOTE)
  end

  test "whitespace in a note survives the editor and does not grow on each save" do
    visit_ready

    WHITESPACE_NOTES.each do |what, note|
      saved = round_trip(note)
      # An underlined heading is respelled as `##`, so YAML is checked by its indented line.
      if note.start_with?("---")
        assert_includes saved, "sidebar:\n  order: 3", what
      else
        assert_equal note, saved, what
      end
    end

    fenced = round_trip("Run:\n\n    bin/setup\n\n    bin/dev\n")
    assert_equal "Run:\n\n```\nbin/setup\n\nbin/dev\n```", fenced
    assert_equal fenced, round_trip(fenced)
  end

  test "raw HTML in a note is saved as written and never costs the text around it" do
    visit_ready

    HTML_NOTES.each { |what, note| assert_equal note, round_trip(note), what }
    assert_equal "Intro\n\n<!-- links -->", round_trip("Intro\n\n<!-- links -->\n[docs]: http://example.com")
  end

  test "clicking into a note and reading it never saves it" do
    stamp = 1.hour.ago.change(usec: 0)
    @session.update_columns(session_notes_updated_at: stamp)
    visit_ready

    # ProseMirror appends a trailing paragraph after the closing code block on
    # the first click — a document change nobody typed.
    find(EDITOR).click
    find("#{EDITOR} h2", text: "Priority to-dos").click
    sleep 2.5 # past the 1.5s autosave debounce

    @session.reload
    assert_equal NOTE, @session.session_notes
    assert_equal stamp, @session.session_notes_updated_at
    assert_no_selector "[data-session-notes-target='status']", text: /Unsaved|Saving|Saved/, visible: :all
  end

  test "agent-written HTML stays text and unsafe links are not links" do
    @session.update!(session_notes: <<~MD)
      Bad [click me](javascript:window.__pwned=1), [tabbed](<java\tscript:window.__pwned=1>) and <img src=x onerror="window.__pwned=1">

      <script>window.__pwned = 1</script>
    MD
    visit_ready

    within EDITOR do
      assert_no_selector "img"
      assert_no_selector "script", visible: :all
      assert_no_selector "a"
      assert_text "click me"
      assert_text "<script>window.__pwned = 1</script>"
    end
    assert_nil page.evaluate_script("window.__pwned")
  end

  test "markdown shortcuts become formatting as you type, and autosave stores markdown" do
    visit_ready

    find(EDITOR).click
    editor = find(EDITOR)
    editor.send_keys([ :control, :end ])
    editor.send_keys(:enter, "## Typed heading", :enter, "[ ] a new to-do with **bold** text")

    within EDITOR do
      assert_selector "h2", text: "Typed heading"
      assert_selector "ul[data-type='taskList'] li[data-checked='false'] strong", text: "bold"
    end

    saved = wait_for_saved_notes { |notes| notes.include?("a new to-do") }
    assert_includes saved, "## Typed heading\n\n- [ ] a new to-do with **bold** text"
    assert saved.start_with?(NOTE.rstrip), "the agent's note is kept as written:\n#{saved}"

    # Ticking a to-do is an edit too.
    find("#{EDITOR} ul[data-type='taskList'] li[data-checked='false'] input[type='checkbox']", match: :first).click
    saved = wait_for_saved_notes { |notes| notes.include?("- [x] batch the approvals") }
    assert_includes saved, "- [x] batch the approvals"
  end

  test "on a phone the notes drawer shows the editor without widening the page" do
    page.driver.browser.manage.window.resize_to(375, 812)
    visit_ready

    page.execute_script("document.querySelector(\"[data-session-notes-target='toggleButton']\").click()")
    within "[data-session-notes-target='drawerPanel']" do
      assert_selector ".ProseMirror h2", text: "Priority to-dos"
    end
    assert_equal page.evaluate_script("document.documentElement.clientWidth"),
      page.evaluate_script("document.documentElement.scrollWidth")
  end
end
