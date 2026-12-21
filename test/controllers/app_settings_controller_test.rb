# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class AppSettingsControllerTest < ActionDispatch::IntegrationTest
  # The extensions param is handled generically off the registry, and no extension's
  # CODE ships in this repository -- the one name in BUILTIN_EXTENSION_CLASSES resolves
  # to nothing here -- so these register a fake one. That is the honest test of the
  # handler: it must key on whatever is registered.
  class FakeSettingsExtension < Zimmer::Extension
    def id = "fake_experiment"
    def title = "Fake experiment"
  end

  setup do
    AppSetting.delete_all
    Zimmer::ExtensionRegistry.register(FakeSettingsExtension.new)
  end

  teardown do
    Zimmer::ExtensionRegistry.reset!
    Zimmer::ExtensionRegistry.register_builtins!
  end

  test "persists a valid runtime + model pairing as the global session default" do
    patch app_settings_path, params: { app_setting: { default_runtime: "codex", default_model: "sol" } }

    assert_redirected_to settings_path
    assert_match(/Settings updated/, flash[:notice])
    setting = AppSetting.current
    assert_equal "codex", setting.default_runtime
    assert_equal "sol", setting.default_model
  end

  test "a Decision models card sets a feature's challenger, and refuses a provider with no key" do
    DecisionModels::Providers::Typesafe.stubs(:api_key).returns(nil)
    card = { feature: "slack_fast_route", provider: "openai", model: "gpt-6-sol", challenger_provider: "typesafe",
             challenger_model: "jev-1.16.0", floor: "0.8", floor_was: "0.8" }
    OpenaiClient.stubs(:api_key).returns("sk-test")

    patch app_settings_path, params: { decision_model: card }
    assert_match(/TYPESAFE_API_KEY is not set/, flash[:alert])
    assert_empty DecisionModelSetting.all

    DecisionModels::Providers::Typesafe.stubs(:api_key).returns("ts-test")
    patch app_settings_path, params: { decision_model: card }
    setting = DecisionModelSetting.sole
    assert_equal [ "openai/gpt-6-sol", "typesafe/jev-1.16.0" ], [ setting.label, setting.challenger_label ]
    assert_empty setting.floors, "a floor nobody changed is not stored against the new model"

    get settings_path
    assert_response :success
    assert_select "#decision-models-settings", /typesafe\/jev-1\.16\.0/
  end

  test "persists the MCP Apps master switch and its per-server allowlist" do
    patch app_settings_path, params: {
      app_setting: { mcp_apps_enabled: "1", mcp_apps_allowed_servers: [ "", "notion" ] }
    }

    assert_redirected_to settings_path
    setting = AppSetting.current
    assert setting.mcp_apps_enabled?
    assert_equal [ "notion" ], setting.mcp_apps_allowed_servers
  end

  test "unticking every MCP Apps server stores an empty allowlist" do
    AppSetting.create!(mcp_apps_enabled: true, mcp_apps_allowed_servers: [ "notion" ])

    patch app_settings_path, params: {
      app_setting: { mcp_apps_enabled: "1", mcp_apps_allowed_servers: [ "" ] }
    }

    assert_empty AppSetting.current.mcp_apps_allowed_servers
  end

  test "an MCP Apps allowlist entry the catalog does not offer as remote is dropped" do
    patch app_settings_path, params: {
      app_setting: { mcp_apps_enabled: "1", mcp_apps_allowed_servers: [ "notion", "context7", "invented" ] }
    }

    assert_equal [ "notion" ], AppSetting.current.mcp_apps_allowed_servers
  end

  test "a form that does not carry the MCP Apps fields leaves them alone" do
    AppSetting.create!(mcp_apps_enabled: true, mcp_apps_allowed_servers: [ "notion" ])

    patch app_settings_path, params: { app_setting: { default_runtime: "codex", default_model: "sol" } }

    setting = AppSetting.current
    assert setting.mcp_apps_enabled?
    assert_equal [ "notion" ], setting.mcp_apps_allowed_servers
  end

  test "updates the existing singleton row rather than inserting a second" do
    AppSetting.create!(default_runtime: "codex", default_model: "sol")

    patch app_settings_path, params: { app_setting: { default_runtime: "claude_code", default_model: "opus" } }

    assert_redirected_to settings_path
    assert_equal 1, AppSetting.count
    assert_equal "claude_code", AppSetting.current.default_runtime
    assert_equal "opus", AppSetting.current.default_model
  end

  test "clears the global default when both fields are blank" do
    AppSetting.create!(default_runtime: "codex", default_model: "sol")

    patch app_settings_path, params: { app_setting: { default_runtime: "", default_model: "" } }

    assert_redirected_to settings_path
    setting = AppSetting.current
    assert_nil setting.default_runtime
    assert_nil setting.default_model
  end

  test "rejects an incompatible runtime + model pairing without persisting it" do
    patch app_settings_path, params: { app_setting: { default_runtime: "claude_code", default_model: "sol" } }

    assert_redirected_to settings_path
    assert_match(/not saved/, flash[:alert])
    setting = AppSetting.current
    assert_nil setting.default_runtime
    assert_nil setting.default_model
  end

  test "a change made on the page is recorded as the page's" do
    entries = capture_log_entries do
      patch app_settings_path, params: { app_setting: { default_runtime: "codex", default_model: "sol" } }
    end

    line = entries.map(&:last).find { |message| message.include?("[AppSettings]") }
    assert line, "the page moved the session default and nothing recorded it"
    assert_includes line, "changed via #{AppSettingsController::CHANGE_SOURCE}"
    assert_includes line, 'default_runtime nil -> "codex"'
  end

  test "turns MCP tool search off via its own toggle" do
    patch app_settings_path, params: { app_setting: { mcp_tool_search_enabled: "0" } }

    assert_redirected_to settings_path
    refute AppSetting.current.mcp_tool_search_enabled?
  end

  test "turns MCP tool search back on" do
    AppSetting.create!(mcp_tool_search_enabled: false)

    patch app_settings_path, params: { app_setting: { mcp_tool_search_enabled: "1" } }

    assert_redirected_to settings_path
    assert AppSetting.current.mcp_tool_search_enabled?
  end

  test "saving runtime + model leaves MCP tool search untouched" do
    AppSetting.create!(mcp_tool_search_enabled: false)

    patch app_settings_path, params: { app_setting: { default_runtime: "claude_code", default_model: "opus" } }

    assert_redirected_to settings_path
    setting = AppSetting.current
    refute setting.mcp_tool_search_enabled?
    assert_equal "claude_code", setting.default_runtime
  end

  test "toggling MCP tool search does not clobber runtime + model defaults" do
    AppSetting.create!(default_runtime: "codex", default_model: "sol")

    patch app_settings_path, params: { app_setting: { mcp_tool_search_enabled: "0" } }

    assert_redirected_to settings_path
    setting = AppSetting.current
    refute setting.mcp_tool_search_enabled?
    assert_equal "codex", setting.default_runtime
    assert_equal "sol", setting.default_model
  end

  test "enables an extension via the extensions param" do
    patch app_settings_path, params: { app_setting: { extensions: { "fake_experiment" => "1" } } }

    assert_redirected_to settings_path
    assert AppSetting.current.extension_enabled?("fake_experiment")
  end

  test "disables an extension via the hidden-field fallback" do
    AppSetting.create!.tap { |s| s.set_extension_enabled("fake_experiment", true); s.save! }

    patch app_settings_path, params: { app_setting: { extensions: { "fake_experiment" => "0" } } }

    assert_redirected_to settings_path
    refute AppSetting.current.extension_enabled?("fake_experiment")
  end

  test "toggling an extension does not clobber existing runtime + model defaults" do
    AppSetting.create!(default_runtime: "codex", default_model: "sol")

    patch app_settings_path, params: { app_setting: { extensions: { "fake_experiment" => "1" } } }

    assert_redirected_to settings_path
    setting = AppSetting.current
    assert setting.extension_enabled?("fake_experiment")
    assert_equal "codex", setting.default_runtime
    assert_equal "sol", setting.default_model
  end

  test "saving runtime + model leaves extension enablement untouched" do
    AppSetting.create!.tap { |s| s.set_extension_enabled("fake_experiment", true); s.save! }

    patch app_settings_path, params: { app_setting: { default_runtime: "claude_code", default_model: "opus" } }

    assert_redirected_to settings_path
    setting = AppSetting.current
    assert setting.extension_enabled?("fake_experiment")
    assert_equal "claude_code", setting.default_runtime
  end

  test "a submit applies each registered extension's checkbox value independently" do
    # The per-id toggle path is exercised by enabling the registered extension in
    # one submit and disabling it in the next. An unregistered id co-submitted
    # alongside is ignored, proving the handler keys strictly on the registered
    # set rather than blindly persisting.
    patch app_settings_path, params: {
      app_setting: { extensions: { "fake_experiment" => "1", "not_a_real_extension" => "1" } }
    }
    assert_redirected_to settings_path
    setting = AppSetting.current
    assert setting.extension_enabled?("fake_experiment")
    refute setting.extension_enabled?("not_a_real_extension")

    patch app_settings_path, params: {
      app_setting: { extensions: { "fake_experiment" => "0" } }
    }
    refute AppSetting.current.extension_enabled?("fake_experiment")
  end

  test "a scalar extensions param is ignored rather than raising" do
    # A crafted submit where extensions is a scalar (not a nested hash) must not
    # blow up on #each_pair — the toggle block simply does nothing.
    patch app_settings_path, params: { app_setting: { extensions: "1" } }

    assert_redirected_to settings_path
    assert_match(/Settings updated/, flash[:notice])
  end

  test "an unregistered extension id in the extensions param is ignored" do
    patch app_settings_path, params: { app_setting: { extensions: { "not_a_real_extension" => "1" } } }

    assert_redirected_to settings_path
    assert_equal({}, AppSetting.current.extension_states)
  end

  # --- Pre-warming --------------------------------------------------------------

  test "the pre-warming form changes the knobs and writes a ledger row with a web actor" do
    PrewarmingDecision.delete_all

    patch app_settings_path, params: {
      prewarming: { warm_router_processes: "0", warm_clone_pool_size: "", warm_clone_pool_max_clones: "14",
                    reason: "router processes off while the box is short on memory" }
    }

    assert_redirected_to settings_path(anchor: "prewarming-settings")
    assert_match(/Pre-warming updated/, flash[:notice])
    setting = AppSetting.current
    assert_equal 0, setting.warm_router_processes, "a person may turn a pool off, and move more than one step"
    assert_nil setting.warm_clone_pool_size
    assert_equal 14, setting.warm_clone_pool_max_clones

    rows = PrewarmingDecision.order(:id).to_a
    assert_equal [ [ "warm_router_processes", 2, 0 ], [ "warm_clone_pool_max_clones", 10, 14 ] ],
                 rows.map { |row| [ row.knob, row.from_value, row.to_value ] }
    assert(rows.all? { |row| row.actor.start_with?(AppSettingsController::CHANGE_SOURCE) })
    assert_equal "router processes off while the box is short on memory", rows.first.reason
  end

  test "a pre-warming change without a reason is refused and records nothing" do
    PrewarmingDecision.delete_all

    patch app_settings_path, params: { prewarming: { warm_clone_pool_max_clones: "14", reason: "" } }

    assert_redirected_to settings_path(anchor: "prewarming-settings")
    assert_match(/reason is required/, flash[:alert])
    assert_nil AppSetting.current.warm_clone_pool_max_clones
    assert_equal 0, PrewarmingDecision.count
  end

  test "the settings page renders the pre-warming section" do
    get settings_path

    assert_response :success
    assert_select "#prewarming-settings input[name='prewarming[warm_router_processes]']"
    assert_select "#prewarming-settings input[name='prewarming[warm_clone_pool_size]']"
    assert_select "#prewarming-settings input[name='prewarming[warm_clone_pool_max_clones]']"
    assert_select "#prewarming-settings input[name='prewarming[reason]']"
  end
end
