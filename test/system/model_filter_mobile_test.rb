require "application_system_test_case"

# The model pickers with an inference gateway's whole list loaded, at a phone's
# width: the filter box, and ids long enough to run off the right edge.
class ModelFilterMobileTest < ApplicationSystemTestCase
  NO_DOCUMENT_OVERFLOW = "document.documentElement.scrollWidth <= document.documentElement.clientWidth + 1"
  ELEMENTS_PAST_RIGHT_EDGE = <<~JS
    Array.from(document.querySelectorAll("main *"))
      .filter((el) => el.getBoundingClientRect().right > document.documentElement.clientWidth + 1)
      .slice(0, 20)
      .map((el) => `${el.tagName.toLowerCase()}.${el.classList.value} @ ${Math.round(el.getBoundingClientRect().right)}px`)
  JS
  PICKED = "inference-gateway/acme/model-7"

  setup do
    long = gateway_model("acme-long-vendor-name/a-model-with-a-very-long-identifier-preview-2")
    store_gateway_list(long, *(1..60).map { |n| gateway_model("acme/model-#{n}") }, gateway_model("borealis/tundra-2"))
    page.driver.browser.manage.window.resize_to(375, 812)
  end

  teardown { page.driver.browser.manage.window.resize_to(1400, 900) }

  test "the Settings default filters, keeps the choice, and saves it" do
    AppSetting.editable.update!(default_runtime: "pi", default_model: PICKED)
    visit settings_path
    select_field = find("#app_setting_default_model")
    box = select_field.find(:xpath, "..").find("input[type=search]")

    box.set("tundra")
    assert_text "1 of #{ModelCatalog.models_for("pi").size} models match"
    assert_equal [ PICKED, "inference-gateway/borealis/tundra-2" ], select_field.all("option").map(&:value)
    assert_equal PICKED, select_field.value
    assert_fits

    box.set("no such model")
    assert_equal [ PICKED ], select_field.all("option").map(&:value)
    box.set("tundra")
    select_field.select("inference-gateway/borealis/tundra-2")
    box.set("")
    assert_equal ModelCatalog.models_for("pi").size, select_field.all("option").size
    assert_equal "inference-gateway/borealis/tundra-2", select_field.value
    assert_equal "inference-gateway/borealis/tundra-2", find("[name='app_setting[default_model]']", visible: :all).value
  end

  test "changing the harness gives the filter the new harness's models" do
    visit settings_path
    select_field = find("#app_setting_default_model")
    wrapper = select_field.find(:xpath, "..")
    assert_no_selector "input[aria-label='Filter models']"

    find("#app_setting_default_runtime").select(RuntimeRegistry.label_for("pi"))
    wrapper.find("input[type=search]").set("tundra")
    assert_text "1 of #{ModelCatalog.models_for("pi").size} models match"

    find("#app_setting_default_runtime").select(RuntimeRegistry.label_for("codex"))
    assert_no_selector "input[aria-label='Filter models']"
    assert_equal ModelCatalog.model_ids_for("codex").sort, select_field.all("option").map(&:value).sort
  end

  test "a session's model editor opens on the session's model with the filter cleared" do
    session = sessions(:needs_input)
    session.update!(agent_runtime: "pi", config: (session.config || {}).merge("model" => PICKED))
    # The editor is only on the desktop header.
    page.driver.browser.manage.window.resize_to(1400, 900)
    visit session_path(session)
    find("button[title='Change model']").click
    editor = find("[data-editable-model-target='editor']")
    editor.find("input[type=search]").set("tundra")
    assert_equal 2, editor.all("option").size
    assert_fits
    editor.find("button[data-action='click->editable-model#cancel']").click
    find("button[title='Change model']").click

    assert_equal PICKED, editor.find("select").value
    assert_equal "", editor.find("input[type=search]").value
    assert_equal ModelCatalog.models_for("pi").size, editor.all("option").size
  end

  test "Settings → Models lists and filters the gateway's models on a phone" do
    visit model_catalog_entries_path
    find("#inference-gateway summary").click
    assert_fits
    find("#inference-gateway input[type=search]").set("tundra")

    assert_text "1 of 62 match"
    assert_selector "#inference-gateway li", count: 1, text: "borealis/tundra-2"

    # Only ids are searched, not the facts under them.
    find("#inference-gateway input[type=search]").set("tokens of context")
    assert_text "0 of 62 match"
  end

  test "coming back to a page Turbo cached restores the whole list" do
    AppSetting.editable.update!(default_runtime: "pi", default_model: PICKED)
    visit settings_path
    find("#app_setting_default_model").find(:xpath, "..").find("input[type=search]").set("tundra")
    assert_equal 2, all("#app_setting_default_model option").size

    page.execute_script("Turbo.visit(arguments[0])", model_catalog_entries_path)
    assert_selector "#inference-gateway"
    page.go_back

    assert_selector "#app_setting_default_model option", count: ModelCatalog.models_for("pi").size
    assert_equal PICKED, find("#app_setting_default_model").value
  end

  private

  def assert_fits
    assert page.evaluate_script(NO_DOCUMENT_OVERFLOW), "the page is wider than a 375px phone"
    assert_equal [], page.evaluate_script(ELEMENTS_PAST_RIGHT_EDGE)
  end
end
