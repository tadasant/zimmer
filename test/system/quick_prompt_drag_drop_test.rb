require "application_system_test_case"

# Drag-and-drop (and paste) attachment on the board's Quick Router box.
#
# A dropped file is put on the same hidden inputs the attach buttons fill, so what
# these pin is that a drop lands on the right input, adds to what is there, goes
# through the pickers' own guards, and is claimed by the page wherever it lands —
# an unclaimed file drop navigates the tab to the file and loses the typed prompt.
class QuickPromptDragDropTest < ApplicationSystemTestCase
  # A real 1x1 PNG: the image path sniffs magic bytes on submit.
  ONE_PIXEL_PNG_BASE64 =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

  BOX = "[data-controller~='quick-prompt']".freeze
  OVERLAY = "[data-quick-prompt-target='dropOverlay']".freeze
  # CI uploads this directory on success too; proof-*.png are the PR's screenshots.
  SCREENSHOT_DIR = Rails.root.join("tmp", "capybara")

  setup do
    visit root_url
    wait_for_stimulus_controller("quick-prompt")
  end

  test "an image and a file dropped on the box attach to images[] and files[]" do
    prevented = drop_files_on(BOX + " textarea[data-quick-prompt-target='textarea']",
      [ png_file("shot.png"), text_file("notes.txt") ])

    assert prevented, "the box did not claim the drop"
    assert_selector "[data-quick-prompt-target='desktopBadge']", text: "1 image, 1 file attached"
    assert_equal [ "shot.png" ], input_names("desktopImageInput")
    assert_equal [ "notes.txt" ], input_names("desktopFileInput")
  end

  test "a drop adds to what is already attached" do
    drop_files_on(BOX, [ text_file("one.txt") ])
    drop_files_on(BOX, [ text_file("two.txt") ])

    assert_selector "[data-quick-prompt-target='desktopBadge']", text: "2 files attached"
    assert_equal [ "one.txt", "two.txt" ], input_names("desktopFileInput")
  end

  test "a dropped HEIC goes to files[], by the picker's own rule" do
    drop_files_on(BOX, [ { name: "IMG_0001.heic", type: "image/heic", text: "not really heic" } ])

    assert_equal [], input_names("desktopImageInput")
    assert_equal [ "IMG_0001.heic" ], input_names("desktopFileInput")
  end

  test "a drop over the count limit is dropped and what was attached stays" do
    max = SessionsController::MAX_IMAGES_PER_REQUEST
    drop_files_on(BOX, [ png_file("first.png") ])

    # Stubbed rather than accepted: an alert raised inside evaluate_script would
    # leave the script's return value to the driver's unexpected-alert handling.
    page.execute_script("window.__alerts = []; window.alert = (m) => window.__alerts.push(m)")
    drop_files_on(BOX, (1..max).map { |i| png_file("more-#{i}.png") })

    assert_equal [ "Maximum #{max} images allowed." ], page.evaluate_script("window.__alerts")
    assert_equal [ "first.png" ], input_names("desktopImageInput")
    assert_selector "[data-quick-prompt-target='desktopBadge']", text: "1 image attached"
  end

  test "the drop overlay follows the drag and survives crossing onto a child" do
    assert_selector OVERLAY, visible: :hidden

    page.execute_script(<<~JS)
      window.__dt = new DataTransfer()
      window.__dt.items.add(new File(["x"], "a.txt", { type: "text/plain" }))
      const fire = (el, type) => el.dispatchEvent(
        new DragEvent(type, { bubbles: true, cancelable: true, dataTransfer: window.__dt })
      )
      const box = document.querySelector(#{BOX.to_json})
      const textarea = box.querySelector("textarea[data-quick-prompt-target='textarea']")
      fire(box, "dragenter")
      fire(textarea, "dragenter")
      fire(box, "dragleave")
    JS
    assert_selector OVERLAY, visible: true
    capture("drag-over")

    page.execute_script(<<~JS)
      const textarea = document.querySelector("textarea[data-quick-prompt-target='textarea']")
      textarea.dispatchEvent(new DragEvent("dragleave", { bubbles: true, cancelable: true, dataTransfer: window.__dt }))
    JS
    assert_selector OVERLAY, visible: :hidden
  end

  test "at phone width a drop goes to the open editor, and is refused with it closed" do
    page.driver.browser.manage.window.resize_to(375, 812)

    # Closed: only the pill is on screen, so there is no form to take the drop.
    drop_files_on(BOX, [ text_file("unseen.txt") ])
    assert_equal [], input_names("desktopFileInput")
    assert_equal [], input_names("mobileFileInput")

    click_button "What do you want to do?"
    assert_selector "[data-quick-prompt-target='mobileTextarea']", visible: true
    drop_files_on("[data-quick-prompt-target='mobileTextarea']", [ text_file("phone.txt") ])

    assert_selector "[data-quick-prompt-target='mobileBadge']", text: "1 file attached"
    assert_equal [ "phone.txt" ], input_names("mobileFileInput")
    assert_equal [], input_names("desktopFileInput")
  ensure
    page.driver.browser.manage.window.resize_to(1400, 900)
  end

  test "a file dropped off the box is claimed and attaches nothing" do
    prevented = drop_files_on("body", [ text_file("stray.txt") ])

    assert prevented, "a file dropped off the box was left to the browser, which navigates to it"
    assert_equal [], input_names("desktopFileInput")
    assert_current_path root_path
  end

  test "a drag carrying no files is left alone" do
    prevented = page.evaluate_script(<<~JS)
      (() => {
        const dt = new DataTransfer()
        dt.setData("text/plain", "some text")
        const event = new DragEvent("drop", { bubbles: true, cancelable: true, dataTransfer: dt })
        document.querySelector(#{BOX.to_json}).dispatchEvent(event)
        return event.defaultPrevented
      })()
    JS

    refute prevented, "a text drag was swallowed"
  end

  test "an image pasted into the textarea attaches" do
    page.execute_script(<<~JS, ONE_PIXEL_PNG_BASE64)
      const dt = new DataTransfer()
      const bytes = Uint8Array.from(atob(arguments[0]), (c) => c.charCodeAt(0))
      dt.items.add(new File([bytes], "pasted.png", { type: "image/png" }))
      document.querySelector("textarea[data-quick-prompt-target='textarea']")
        .dispatchEvent(new ClipboardEvent("paste", { bubbles: true, cancelable: true, clipboardData: dt }))
    JS

    assert_selector "[data-quick-prompt-target='desktopBadge']", text: "1 image attached"
    assert_equal [ "pasted.png" ], input_names("desktopImageInput")
  end

  test "dropped files ride along with the started session" do
    drop_files_on(BOX, [ png_file("shot.png"), text_file("notes.txt") ])
    assert_selector "[data-quick-prompt-target='desktopBadge']", text: "1 image, 1 file attached"

    find("textarea[data-quick-prompt-target='textarea']").fill_in(with: "look at these")
    capture("attached-after-drop")
    quick_prompt_sessions = Session.where("metadata->>'source' = ?", "quick_prompt")

    assert_difference -> { quick_prompt_sessions.count }, 1 do
      find("textarea[data-quick-prompt-target='textarea']").send_keys([ :control, :enter ])
      assert_selector "#flash", text: /Started session #\d+/, wait: 10
    end

    session = quick_prompt_sessions.order(:id).last
    assert session.logs.exists?(content: "Attached 1 image(s), 1 file(s) to quick prompt"),
      "the dropped attachments did not reach the session"
    # The box is reset for the next request once the server answers.
    assert_no_selector "[data-quick-prompt-target='desktopBadge']", text: "attached"
  ensure
    if session
      ImageStorageService.new(session_id: session.id).cleanup!
      FileStorageService.new(session_id: session.id).cleanup!
    end
  end

  private

  def capture(name)
    FileUtils.mkdir_p(SCREENSHOT_DIR)
    page.execute_script("document.querySelector(#{BOX.to_json}).scrollIntoView({ block: 'center' })")
    page.save_screenshot(SCREENSHOT_DIR.join("proof-quick-prompt-#{name}.png"))
  end

  def png_file(name)
    { name: name, type: "image/png", base64: ONE_PIXEL_PNG_BASE64 }
  end

  def text_file(name)
    { name: name, type: "text/plain", text: "dropped file contents\n" }
  end

  def input_names(target)
    page.evaluate_script(<<~JS)
      Array.from(document.querySelector("[data-quick-prompt-target='#{target}']").files).map((f) => f.name)
    JS
  end

  # Synthesize the external-file drag a browser produces and aim it at `selector`.
  # Returns `drop.defaultPrevented`: whether the page claimed it.
  def drop_files_on(selector, files)
    page.evaluate_script(<<~JS, selector, files.map { |f| f.transform_keys(&:to_s) })
      ((selector, specs) => {
        const dt = new DataTransfer()
        for (const spec of specs) {
          const body = spec.base64
            ? Uint8Array.from(atob(spec.base64), (c) => c.charCodeAt(0))
            : spec.text
          dt.items.add(new File([body], spec.name, { type: spec.type }))
        }
        const target = document.querySelector(selector)
        for (const type of ["dragenter", "dragover"]) {
          target.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, dataTransfer: dt }))
        }
        const drop = new DragEvent("drop", { bubbles: true, cancelable: true, dataTransfer: dt })
        target.dispatchEvent(drop)
        return drop.defaultPrevented
      })(arguments[0], arguments[1])
    JS
  end
end
