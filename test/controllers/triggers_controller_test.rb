# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "ostruct"

class TriggersControllerTest < ActionDispatch::IntegrationTest
  setup do
    @trigger = triggers(:enabled_slack_trigger)
    ServersConfig.stubs(:exists?).returns(true)
  end

  teardown do
    Mocha::Mockery.instance.teardown
  end

  test "should get index" do
    get triggers_path
    assert_response :success
    assert_select "h1", "Triggers"
  end

  # A row that outlived its condition type (post-deploy task
  # DisableTriggersWithRetiredEmailAndWhatsappConditions disables it) must not break a page.
  test "a trigger still holding a native email or whatsapp condition lists, shows, edits and toggles" do
    { "email" => { "query" => "in:inbox" }, "whatsapp" => { "chat_id" => "*", "mode" => "listen" } }.each do |type, configuration|
      trigger = Trigger.create!(
        name: "Left over #{type}", status: "enabled", agent_root_name: "zimmer", prompt_template: "{{message_id}} {{text}}",
        trigger_conditions_attributes: [ { condition_type: "schedule", configuration: { "unit" => "hours", "interval" => 1 } } ]
      )
      trigger.trigger_conditions.first.update_columns(condition_type: type, configuration: configuration)

      [ triggers_path, trigger_path(trigger), edit_trigger_path(trigger) ].each do |path|
        get path
        assert_response :success, "#{path} with a leftover #{type} condition"
      end
      assert_select "option[value=#{type}]", false, "the edit form does not offer #{type}"

      post toggle_trigger_path(trigger)
      assert_equal "disabled", trigger.reload.status
      assert_match "Left over #{type}", Mcp::Tools::SearchTriggers.new(context: Mcp::Context.new).call({ "id" => trigger.id }).to_s
    end
  end

  # --- agent_root_name against the catalog (zimmer#448) ---------------------

  def trigger_named_for_a_root_that_does_not_exist
    Trigger.create!(
      name: "Written before its root exists",
      status: "enabled",
      agent_root_name: "root-that-lands-tomorrow",
      prompt_template: "Do the thing",
      trigger_conditions: [ TriggerCondition.new(condition_type: "schedule",
                                                 configuration: { "interval" => 1, "unit" => "days", "time" => "03:00" }) ]
    )
  end

  test "creating a trigger against a root the catalog does not carry succeeds and says so" do
    AgentRootsConfig.stubs(:names).returns(%w[zimmer general-agent])

    assert_difference("Trigger.count", 1) do
      post triggers_path, params: { trigger: {
        name: "Written before its root exists",
        status: "enabled",
        agent_root_name: "root-that-lands-tomorrow",
        prompt_template: "Do the thing",
        trigger_conditions_attributes: {
          "0" => { condition_type: "schedule", configuration: { interval: 1, unit: "days", time: "03:00" } }
        }
      } }
    end

    assert_redirected_to trigger_path(Trigger.last)
    assert_equal "root-that-lands-tomorrow", Trigger.last.agent_root_name
    assert_includes flash[:notice], "Trigger created successfully."
    assert_includes flash[:notice], "root-that-lands-tomorrow' is not in this deployment's catalog"
  end

  test "creating a trigger against a known root says only that it was created" do
    AgentRootsConfig.stubs(:names).returns(%w[zimmer general-agent])

    post triggers_path, params: { trigger: {
      name: "Ordinary Trigger",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Do the thing",
      trigger_conditions_attributes: {
        "0" => { condition_type: "schedule", configuration: { interval: 1, unit: "days", time: "03:00" } }
      }
    } }

    assert_equal "Trigger created successfully.", flash[:notice]
  end

  test "the list badges a trigger whose agent root is not in the catalog" do
    AgentRootsConfig.stubs(:names).returns(%w[zimmer general-agent])
    trigger_named_for_a_root_that_does_not_exist

    get triggers_path
    assert_response :success
    assert_select "span", text: "Agent root not in catalog", count: 1
  end

  # The @catalog_agent_root_names ivar is the whole reason the badge is not an
  # N+1 — AgentRootsConfig.all rebuilds every root and reads AppSetting.current
  # per call. Nothing else fails if a future edit drops it, so this does.
  # A catalog that failed to resolve leaves AgentRootsConfig.all == [], so EVERY
  # stored root falls into the "no option for it" branch. Carrying the name is
  # still right — the form has to post it back — but labelling it "(not in
  # catalog)" on that reading would smear the outage across every trigger.
  test "the edit form carries the stored root unlabelled when the catalog could not be read" do
    AgentRootsConfig.stubs(:all).returns([])
    AgentRootsConfig.stubs(:names).returns([])
    trigger = trigger_named_for_a_root_that_does_not_exist

    get edit_trigger_path(trigger)
    assert_response :success
    assert_select "select#trigger_agent_root_name option[selected][value=?]", "root-that-lands-tomorrow"
    assert_not_includes response.body, "root-that-lands-tomorrow (not in catalog)"
  end

  test "the list reads the catalog once for the whole page" do
    trigger_named_for_a_root_that_does_not_exist
    assert_operator Trigger.count, :>, 1

    AgentRootsConfig.expects(:names).at_most_once.returns(%w[zimmer general-agent])

    get triggers_path
    assert_response :success
  end

  test "the list badges nothing when the catalog could not be read" do
    AgentRootsConfig.stubs(:names).returns([])
    trigger_named_for_a_root_that_does_not_exist

    get triggers_path
    assert_response :success
    assert_select "span", text: "Agent root not in catalog", count: 0
  end

  test "the trigger page marks an agent root the catalog does not carry" do
    AgentRootsConfig.stubs(:names).returns(%w[zimmer general-agent])
    trigger = trigger_named_for_a_root_that_does_not_exist

    get trigger_path(trigger)
    assert_response :success
    assert_includes response.body, "root-that-lands-tomorrow (not in catalog)"
  end

  test "the edit form carries an agent root the catalog does not carry, so an unrelated edit still saves" do
    AgentRootsConfig.stubs(:names).returns(%w[zimmer general-agent])
    trigger = trigger_named_for_a_root_that_does_not_exist

    get edit_trigger_path(trigger)
    assert_response :success
    # Without the option the select would fall back to the blank prompt, post
    # back "", and fail presence — locking the operator out of the whole form.
    assert_select "select#trigger_agent_root_name option[selected][value=?]", "root-that-lands-tomorrow"

    patch trigger_path(trigger), params: { trigger: { name: "Renamed, root untouched" } }
    assert_redirected_to trigger_path(trigger)
    assert_equal "Renamed, root untouched", trigger.reload.name
    assert_equal "root-that-lands-tomorrow", trigger.agent_root_name
  end

  # The icon a row renders is asserted by name, not merely by presence: a
  # `system_event` trigger that quietly fell through to the gray fallback would
  # still show *an* icon, and that is the shape of the bug this pins.
  test "the list renders the system-event icon for a system_event trigger" do
    trigger = Trigger.create!(
      name: "Quota available — wake waiting sessions",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Quota is back. {{event}}",
      trigger_conditions_attributes: [
        { condition_type: "system_event", configuration: { "event_name" => "quota_available" } }
      ]
    )

    get triggers_path
    assert_response :success
    assert_select "#trigger_#{trigger.id} svg[aria-label=?]", "System event", 1
  end

  # The account-reauth trigger is an `ao_event`, and the operator reads the two
  # kinds of platform trigger apart by their icons, so both are pinned.
  test "the list renders the Zimmer-event icon for an ao_event trigger" do
    trigger = triggers(:ao_event_trigger)

    get triggers_path
    assert_response :success
    assert_select "#trigger_#{trigger.id} svg[aria-label=?]", "Zimmer event", 1
  end

  test "should get new" do
    get new_trigger_path
    assert_response :success
    assert_select "h1", "New Trigger"
  end

  # The event has to be reachable from the form, or "add a trigger for it" means
  # editing the database by hand.
  test "new form offers both system events" do
    get new_trigger_path
    assert_response :success

    assert_select "select[name=?] option[value=?]", "trigger[trigger_conditions_attributes][0][configuration][event_name]", "quota_available"
    assert_select "select[name=?] option[value=?]", "trigger[trigger_conditions_attributes][0][configuration][event_name]", "no_sessions_in_progress"
  end

  # A card carries two selects named `configuration[event_name]` — one per event
  # vocabulary — so the hidden one has to be disabled or the browser submits the
  # key twice and the LAST one in the DOM wins, silently blanking the chosen
  # ao_event.
  test "only the event_name select for the condition's own type is submittable" do
    get new_trigger_path
    assert_response :success

    name = "trigger[trigger_conditions_attributes][0][configuration][event_name]"
    assert_select "select[name=?]", name, 2, "both event vocabularies render on a blank card"
    assert_select "select[name=?]:not([disabled])", name, 0,
      "a blank card has no condition type yet, so neither select may submit"
  end

  test "the event_name select of an edited condition's own type is enabled" do
    trigger = Trigger.create!(
      name: "Idle fleet groomer",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Groom the backlog. {{event}}",
      trigger_conditions_attributes: [
        { condition_type: "system_event", configuration: { "event_name" => "no_sessions_in_progress" } }
      ]
    )

    get edit_trigger_path(trigger)
    assert_response :success

    name = "trigger[trigger_conditions_attributes][0][configuration][event_name]"
    assert_select "select[name=?]:not([disabled])", name, 1
    assert_select "select[name=?]:not([disabled]) option[selected][value=?]", name, "no_sessions_in_progress", 1
  end

  test "new form offers the DM and passive-listening event types, and not the removed alias" do
    get new_trigger_path
    assert_response :success

    assert_select "select[name=?]", "trigger[trigger_conditions_attributes][0][configuration][event_type]" do
      assert_select "option[value=passive_listen_thread]", 1
      assert_select "option[value=passive_listen_channel]", 1
      assert_select "option[value=dm_message]", 1
      assert_select "option[value=passive_listen]", 0
    end
  end

  test "the edit form offers only the two passive halves, never the removed alias" do
    trigger = triggers(:passive_listen_all_channels_trigger)
    get edit_trigger_path(trigger)
    assert_response :success

    assert_select "option[value=passive_listen_thread]", 1
    assert_select "option[value=passive_listen_channel]", 1
    assert_select "option[value=passive_listen]", 0
  end

  test "submitting the removed passive_listen alias is rejected with a comprehensible error" do
    trigger = triggers(:passive_listen_all_channels_trigger)
    condition = trigger.trigger_conditions.first

    patch trigger_path(trigger), params: {
      trigger: {
        name: trigger.name,
        trigger_conditions_attributes: [
          {
            id: condition.id,
            condition_type: "slack",
            configuration: { channel_id: "", channel_name: "", event_type: "passive_listen" }
          }
        ]
      }
    }

    assert_response :unprocessable_entity
    assert_match "event_type must be one of", response.body
    assert_equal "passive_listen_thread", condition.reload.event_type
  end

  # Both cards of a condition carry the field under one name; the one its type hides must not win.
  test "the form renders, saves and clears a Slack condition's ack_reaction" do
    trigger = triggers(:passive_listen_all_channels_trigger)
    condition = trigger.trigger_conditions.first
    save = ->(value) do
      patch trigger_path(trigger), params: { trigger: { name: trigger.name, trigger_conditions_attributes: [
        { id: condition.id, condition_type: "slack",
          configuration: { channel_id: "", event_type: "passive_listen_thread", ack_reaction: value } }
      ] } }
    end

    save.call(":eyes:")
    assert_equal "eyes", condition.reload.ack_reaction
    get trigger_path(trigger)
    assert_includes response.body, "acknowledged with :eyes:"
    get edit_trigger_path(trigger)
    assert_select "input[name$='[ack_reaction]']:not([disabled])", 1
    assert_select "input[name$='[ack_reaction]']:not([disabled])[value=eyes]", 1
    # Switched to MCP Event, both inputs post under one name and the last one wins.
    assert_operator response.body.index('data-trigger-form-target="slackConfig"'), :<, response.body.index('data-trigger-form-target="mcpEventConfig"')

    save.call("")
    assert_nil condition.reload.ack_reaction
  end

  # The form renders none of the poller's cursor keys, so without
  # TriggerCondition::SLACK_POLL_STATE_KEYS a plain "save" would submit a
  # configuration hash without them and reset a live condition to un-baselined.
  test "saving a Slack condition from the form preserves its poller cursors and allowlist" do
    trigger = triggers(:passive_listen_all_channels_trigger)
    condition = trigger.trigger_conditions.first
    condition.update!(configuration: condition.configuration.merge(
      "channel_timestamps" => { "C_GENERAL" => "1704067200.000000" },
      "thread_timestamps" => { "C_GENERAL:1704060000.000000" => "1704067100.000000" },
      "bot_activity_timestamps" => { "C_GENERAL" => "1704067000.000000" },
      "participating_threads" => [ "C_GENERAL:1704060000.000000" ],
      "allowed_user_ids" => %w[U222]
    ))

    patch trigger_path(trigger), params: {
      trigger: {
        name: trigger.name,
        trigger_conditions_attributes: [
          {
            id: condition.id,
            condition_type: "slack",
            configuration: { channel_id: "", channel_name: "", event_type: "passive_listen_thread" }
          }
        ]
      }
    }

    condition.reload
    assert_equal "passive_listen_thread", condition.event_type
    assert_equal({ "C_GENERAL" => "1704067200.000000" }, condition.channel_timestamps)
    assert_equal({ "C_GENERAL:1704060000.000000" => "1704067100.000000" }, condition.thread_timestamps)
    assert_equal({ "C_GENERAL" => "1704067000.000000" }, condition.bot_activity_timestamps)
    assert_equal [ "C_GENERAL:1704060000.000000" ], condition.participating_threads
    assert_equal %w[U222], condition.allowed_user_ids
  end

  test "the edit form renders the exclude-labels field for a github_issue condition" do
    condition = trigger_conditions(:github_issue_condition)
    condition.update!(configuration: condition.configuration.merge(
      "exclude_labels" => [ "hold issue work gate" ]
    ))

    get edit_trigger_path(condition.trigger)
    assert_response :success

    assert_select "textarea[name=?]",
                  "trigger[trigger_conditions_attributes][0][configuration][exclude_labels][]",
                  text: "hold issue work gate"
    # The block is only unhidden for github_issue — a github_label condition never sees it.
    assert_select "[data-trigger-form-target=githubIssueFields]:not(.hidden)", 1
  end

  test "the exclude-labels block is hidden for a github_label condition" do
    get edit_trigger_path(trigger_conditions(:github_label_condition).trigger)
    assert_response :success

    assert_select "[data-trigger-form-target=githubIssueFields].hidden", 1
  end

  test "saving a github_issue condition from the form stores the exclusion and keeps its cursor" do
    condition = trigger_conditions(:github_issue_condition)
    condition.update!(configuration: condition.configuration.merge(
      "last_issue_at" => "2026-07-12T09:00:00Z",
      "seen_issue_keys" => [ "tadasant/zimmer#42" ]
    ))

    patch trigger_path(condition.trigger), params: {
      trigger: {
        name: condition.trigger.name,
        trigger_conditions_attributes: [
          {
            id: condition.id,
            condition_type: "github_issue",
            # The textarea shape: one element carrying newlines.
            configuration: { repos: [ "tadasant/zimmer" ], exclude_labels: [ "hold issue work gate" ] }
          }
        ]
      }
    }

    condition.reload
    assert_equal [ "hold issue work gate" ], condition.github_exclude_labels
    assert_equal "2026-07-12T09:00:00Z", condition.github_last_issue_at
    assert_equal [ "tadasant/zimmer#42" ], condition.github_seen_issue_keys
  end

  # #745, on the path an operator actually takes. The form rebuilds the whole
  # `configuration` hash and its timezone select always submits a value, so a
  # condition created through the API without a `timezone` key comes back from a
  # no-op Save carrying "UTC". If arming compared raw keys that would read as a moved
  # slot and defer the pending 03:00 run by a day — the #447 slot-skip, produced by
  # the mechanism meant to prevent it.
  test "re-saving a schedule from the form does not re-arm it" do
    trigger = triggers(:enabled_schedule_trigger)
    condition = trigger_conditions(:enabled_schedule_condition)
    condition.update!(
      configuration: { "unit" => "days", "interval" => 1, "time" => "03:00" }, # no timezone
      last_triggered_at: nil,
      armed_at: Time.utc(2026, 5, 12, 1, 0)
    )

    travel_to Time.utc(2026, 5, 12, 2, 0) do
      patch trigger_path(trigger), params: {
        trigger: {
          name: trigger.name,
          trigger_conditions_attributes: [
            {
              id: condition.id,
              condition_type: "schedule",
              # What the form submits for an unchanged daily schedule: every rendered
              # field, including the timezone select's default.
              configuration: { unit: "days", interval: "1", time: "03:00", timezone: "UTC", day_of_week: "" }
            }
          ]
        }
      }
    end

    assert_equal Time.utc(2026, 5, 12, 1, 0), condition.reload.armed_at,
      "a Save that changed nothing must not move the pending first fire"

    travel_to Time.utc(2026, 5, 12, 3, 0) do
      assert condition.schedule_due?, "the 03:00 UTC run it was armed for still happens"
    end
  end

  # The other half: the same form submission, but the operator also switches the
  # trigger back on. The condition edit here deliberately leaves the slot alone — only
  # `interval` moves — so nothing but the enable can arm it, which is what makes the
  # assertion mean something. A schedule re-enabled after its slot passed must wait
  # for the next one rather than firing at the moment of the toggle.
  test "enabling a schedule while editing it in the same save arms it" do
    trigger = triggers(:disabled_schedule_trigger)
    condition = trigger_conditions(:disabled_schedule_condition)
    condition.update!(
      configuration: { "unit" => "days", "interval" => 1, "time" => "03:00",
                      "timezone" => "America/Los_Angeles" },
      last_triggered_at: nil,
      armed_at: Time.utc(2026, 5, 11, 16, 0) # Monday 09:00 PT
    )

    travel_to Time.utc(2026, 5, 12, 22, 0) do # Tuesday 15:00 PT
      patch trigger_path(trigger), params: {
        trigger: {
          name: trigger.name,
          status: "enabled",
          trigger_conditions_attributes: [
            {
              id: condition.id,
              condition_type: "schedule",
              configuration: { unit: "days", interval: "3", time: "03:00", timezone: "America/Los_Angeles", day_of_week: "" }
            }
          ]
        }
      }
    end

    assert_predicate trigger.reload, :enabled?
    assert_equal Time.utc(2026, 5, 12, 22, 0), condition.reload.armed_at

    travel_to Time.utc(2026, 5, 12, 22, 1) do # Tuesday 15:01 PT, past the 03:00 slot
      assert_not condition.schedule_due?, "an enable is not a fire"
    end

    travel_to Time.utc(2026, 5, 13, 10, 0) do # 03:00 PT the next day
      assert condition.schedule_due?
    end
  end

  test "an explicit empty allowlist still clears it" do
    condition = trigger_conditions(:passive_listen_all_channels_condition)
    condition.update!(configuration: condition.configuration.merge("allowed_user_ids" => %w[U222]))

    condition.update!(configuration: condition.configuration.merge("allowed_user_ids" => []))

    assert_empty condition.reload.configuration["allowed_user_ids"]
  end

  test "new form renders the lazy-loaded channel dropdown instead of free-text name and ID inputs" do
    get new_trigger_path
    assert_response :success

    # The Slack channel is now picked from a dropdown, backed by hidden fields.
    assert_select "select[data-trigger-form-target='channelSelect']", 1
    assert_select "input[type=hidden][name=?][data-trigger-form-target='channelId']",
                  "trigger[trigger_conditions_attributes][0][configuration][channel_id]"
    assert_select "input[type=hidden][name=?][data-trigger-form-target='channelName']",
                  "trigger[trigger_conditions_attributes][0][configuration][channel_name]"

    # No free-text channel-name input is rendered — the name is derived from the pick.
    assert_select "input[type=text][placeholder=?]", "Channel name (e.g., eng-ci)", false
  end

  test "edit form pre-selects the saved channel in the dropdown" do
    trigger = triggers(:enabled_slack_trigger)
    condition = trigger.trigger_conditions.slack.first

    get edit_trigger_path(trigger)
    assert_response :success

    # The saved channel is rendered as a pre-selected option so it survives even
    # before (or without) the async channel list loading.
    assert_select "select[data-trigger-form-target='channelSelect'] option[selected][value=?]",
                  condition.channel_id
    assert_select "input[type=hidden][data-trigger-form-target='channelId'][value=?]",
                  condition.channel_id
  end

  test "should get new with schedule type" do
    get new_trigger_path(type: "schedule")
    assert_response :success
    assert_select "h1", "New Trigger"
  end

  test "should get new with ao_event type" do
    get new_trigger_path(type: "ao_event")
    assert_response :success
    assert_select "h1", "New Trigger"
  end

  test "should create slack trigger with conditions" do
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "New Test Trigger",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "New message: {{link}}",
          mcp_servers: [],
          trigger_conditions_attributes: [
            {
              condition_type: "slack",
              configuration: {
                channel_id: "C123456",
                channel_name: "test-channel",
                event_type: "new_message"
              }
            }
          ]
        }
      }
    end

    assert_redirected_to trigger_path(Trigger.last)
    follow_redirect!
    assert_response :success
  end

  test "should create trigger with a burst cap, and treat a blank cap as unbounded" do
    post triggers_path, params: {
      trigger: {
        name: "Capped Alerts Trigger",
        status: "enabled",
        agent_root_name: "zimmer",
        prompt_template: "New alert: {{link}}",
        max_sessions_per_minute: "3",
        mcp_servers: [],
        trigger_conditions_attributes: [
          { condition_type: "slack", configuration: { channel_id: "C123456", channel_name: "alerts", event_type: "new_message" } }
        ]
      }
    }

    trigger = Trigger.find_by!(name: "Capped Alerts Trigger")
    assert_equal 3, trigger.max_sessions_per_minute

    # Clearing the field means "no limit", not zero.
    patch trigger_path(trigger), params: { trigger: { max_sessions_per_minute: "" } }
    assert_nil trigger.reload.max_sessions_per_minute
  end

  test "the form saves a schedule's reachability gate from its text field and renders it back" do
    post triggers_path, params: {
      trigger: {
        name: "Laptop Gated Trigger",
        status: "enabled",
        agent_root_name: "zimmer",
        prompt_template: "Sweep",
        mcp_servers: [],
        trigger_conditions_attributes: [
          { condition_type: "schedule",
            configuration: { unit: "days", interval: "1", time: "03:30", timezone: "Pacific Time (US & Canada)",
                             require_reachable: "zimmer", reachable_dwell_minutes: "15" } }
        ]
      }
    }

    condition = Trigger.find_by!(name: "Laptop Gated Trigger").trigger_conditions.first
    assert_equal [ "zimmer" ], condition.configuration["require_reachable"]
    assert_equal 15, condition.schedule_reachable_dwell_minutes

    get edit_trigger_path(condition.trigger)
    assert_response :success
    assert_select "input[name$='[configuration][require_reachable]'][value='zimmer']"
  end

  test "the form saves a reachability tool rule and renders it back, with the default exclusion visible" do
    post triggers_path, params: {
      trigger: {
        name: "Tool Rule Trigger", status: "enabled", agent_root_name: "zimmer", prompt_template: "Sweep", mcp_servers: [],
        trigger_conditions_attributes: [
          { condition_type: "schedule",
            configuration: { unit: "days", interval: "1", time: "03:30", timezone: "Pacific Time (US & Canada)",
                             require_reachable: "zimmer", reachable_tools_include: "send_message, read_*",
                             reachable_tools_include_mode: "all", reachable_tools_exclude: "troubleshoot_host" } }
        ]
      }
    }

    condition = Trigger.find_by!(name: "Tool Rule Trigger").trigger_conditions.first
    assert_equal %w[send_message read_*], condition.configuration["reachable_tools_include"]
    assert_equal "all", condition.configuration["reachable_tools_include_mode"]
    assert_equal %w[troubleshoot_host], condition.configuration["reachable_tools_exclude"]

    get edit_trigger_path(condition.trigger)
    assert_select "input[name$='[configuration][reachable_tools_include]'][value='send_message, read_*']"
    assert_select "select[name$='[configuration][reachable_tools_include_mode]'] option[selected][value='all']"
    assert_select "input[name$='[configuration][reachable_tools_exclude]'][value='troubleshoot_host']"

    condition.update!(configuration: condition.configuration.except(*TriggerCondition::SCHEDULE_TOOL_RULE_KEYS))
    get edit_trigger_path(condition.trigger)
    assert_select "input[name$='[configuration][reachable_tools_exclude]'][value='troubleshoot_host']", 1,
                  "a condition without the key shows the default exclusion"
  end

  test "the form saves a coalescing window, and blanking it returns the trigger to the default" do
    post triggers_path, params: {
      trigger: {
        name: "Coalescing Alerts Trigger",
        status: "enabled",
        agent_root_name: "zimmer",
        prompt_template: "New alert: {{link}}",
        coalesce_window_seconds: "120",
        mcp_servers: [],
        trigger_conditions_attributes: [
          { condition_type: "slack", configuration: { channel_id: "C123456", channel_name: "alerts", event_type: "new_message" } }
        ]
      }
    }

    trigger = Trigger.find_by!(name: "Coalescing Alerts Trigger")
    assert_equal 120, trigger.coalesce_window_seconds

    get trigger_path(trigger)
    assert_response :success
    assert_select "#trigger-coalesce-window-seconds", text: /120s/

    # 0 is a value an operator means — it must not be rewritten to "the default".
    patch trigger_path(trigger), params: { trigger: { coalesce_window_seconds: "0" } }
    assert_equal 0, trigger.reload.coalesce_window_seconds
    get trigger_path(trigger)
    assert_select "#trigger-coalesce-window-seconds", text: /Off/

    # Clearing the field means "inherit the default", which is not the same thing.
    patch trigger_path(trigger), params: { trigger: { coalesce_window_seconds: "" } }
    assert_nil trigger.reload.coalesce_window_seconds
    assert_equal Trigger::DEFAULT_COALESCE_WINDOW_SECONDS, trigger.effective_coalesce_window_seconds
  end

  test "the new trigger form renders the coalescing-window field" do
    get new_trigger_path
    assert_response :success
    assert_select "input[type=number][name='trigger[coalesce_window_seconds]']"
  end

  test "the form saves skip_if_pending_session, and the detail page reports what it is doing" do
    post triggers_path, params: {
      trigger: {
        name: "Deduped Alerts Trigger",
        status: "enabled",
        agent_root_name: "zimmer",
        prompt_template: "New alert: {{link}}",
        skip_if_pending_session: "1",
        mcp_servers: [],
        trigger_conditions_attributes: [
          { condition_type: "slack", configuration: { channel_id: "C123456", channel_name: "alerts", event_type: "new_message" } }
        ]
      }
    }

    trigger = Trigger.find_by!(name: "Deduped Alerts Trigger")
    assert trigger.skip_if_pending_session

    get trigger_path(trigger)
    assert_response :success
    assert_select "#trigger-skip-if-pending-session", text: /Enabled/
    assert_select "body", text: /nothing pending/

    # A pending session it spawned: the page names the one it is deferring to.
    pending = sessions(:waiting)
    pending.update!(metadata: pending.metadata.merge("trigger_id" => trigger.id))
    get trigger_path(trigger)
    assert_select "body", text: /Skipping/

    # Unchecking the box turns it off (the form posts "0").
    patch trigger_path(trigger), params: { trigger: { skip_if_pending_session: "0" } }
    assert_not trigger.reload.skip_if_pending_session
  end

  test "archive_when_done is off by default, saves from the form, and carries its warning" do
    get new_trigger_path
    assert_select "input[type=checkbox][name='trigger[archive_when_done]']:not([checked])"
    assert_select "form", text: /must tell the agent to call rest_in_needs_input/

    get trigger_path(@trigger)
    assert_select "#trigger-archive-when-done", "Disabled"

    patch trigger_path(@trigger), params: { trigger: { archive_when_done: "1" } }
    assert @trigger.reload.archive_when_done

    get trigger_path(@trigger)
    assert_select "#trigger-archive-when-done", "Enabled"
    assert_select "dd", text: /must tell the agent to call rest_in_needs_input/
    get triggers_path
    assert_select "span", text: "Archives when done"

    patch trigger_path(@trigger), params: { trigger: { archive_when_done: "0" } }
    assert_not @trigger.reload.archive_when_done
  end

  test "the new trigger form renders the skip-while-pending checkbox" do
    get new_trigger_path
    assert_response :success
    assert_select "input[type=checkbox][name='trigger[skip_if_pending_session]']"
  end

  test "should create trigger with skip_if_pending_session, and toggle it off from the edit form" do
    post triggers_path, params: {
      trigger: {
        name: "Deduped Alerts Trigger",
        status: "enabled",
        agent_root_name: "zimmer",
        prompt_template: "New alert: {{link}}",
        skip_if_pending_session: "1",
        mcp_servers: [],
        trigger_conditions_attributes: [
          { condition_type: "slack", configuration: { channel_id: "C123456", channel_name: "alerts", event_type: "new_message" } }
        ]
      }
    }

    trigger = Trigger.find_by!(name: "Deduped Alerts Trigger")
    assert trigger.skip_if_pending_session

    patch trigger_path(trigger), params: { trigger: { skip_if_pending_session: "0" } }
    assert_not trigger.reload.skip_if_pending_session
  end

  test "the show page reports the dedup setting and names the session it is skipping for" do
    @trigger.update!(skip_if_pending_session: true)

    get trigger_path(@trigger)
    assert_response :success
    assert_select "#trigger-skip-if-pending-session", "Enabled"
    assert_select "body", { text: /nothing pending/, count: 1 }

    pending = sessions(:waiting)
    pending.update!(metadata: pending.metadata.merge("trigger_id" => @trigger.id))

    get trigger_path(@trigger)
    assert_response :success
    assert_select "body", { text: /is still pending/ }
    assert_select "a[href=?]", session_path(pending), text: "session ##{pending.id}"
  end

  test "should reject a non-positive burst cap" do
    patch trigger_path(@trigger), params: { trigger: { max_sessions_per_minute: "0" } }

    assert_response :unprocessable_entity
    assert_nil @trigger.reload.max_sessions_per_minute
  end

  test "should create slack trigger with bot_mention event type" do
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "Bot Mention Trigger",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Bot was mentioned: {{text}}",
          mcp_servers: [],
          trigger_conditions_attributes: [
            {
              condition_type: "slack",
              configuration: {
                channel_id: "",
                channel_name: "",
                event_type: "bot_mention"
              }
            }
          ]
        }
      }
    end

    trigger = Trigger.last
    assert_redirected_to trigger_path(trigger)
    condition = trigger.trigger_conditions.first
    assert_equal "slack", condition.condition_type
    assert_equal "bot_mention", condition.event_type
  end

  test "should create slack trigger with the dm_message event type and no channel" do
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "DM Listener",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Someone DM'd you: {{text}}",
          mcp_servers: [],
          trigger_conditions_attributes: [
            {
              condition_type: "slack",
              configuration: {
                channel_id: "",
                channel_name: "",
                event_type: "dm_message"
              }
            }
          ]
        }
      }
    end

    trigger = Trigger.last
    assert_redirected_to trigger_path(trigger)
    condition = trigger.trigger_conditions.first
    assert_equal "dm_message", condition.event_type
    assert_equal "", condition.channel_id
  end

  test "should create slack trigger with a passive-listening event type and no channel" do
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "Passive Listener",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Something landed in a thread you are in: {{text}}",
          mcp_servers: [],
          trigger_conditions_attributes: [
            {
              condition_type: "slack",
              configuration: {
                channel_id: "",
                channel_name: "",
                event_type: "passive_listen_thread"
              }
            }
          ]
        }
      }
    end

    trigger = Trigger.last
    assert_redirected_to trigger_path(trigger)
    condition = trigger.trigger_conditions.first
    assert_equal "slack", condition.condition_type
    assert_equal "passive_listen_thread", condition.event_type
    assert condition.passive_threads?
    assert_not condition.passive_channel?
  end

  test "should create trigger with browser-style hash-indexed nested attributes" do
    # Browsers submit nested attributes with hash-style indexes (e.g., "0", "1")
    # instead of array format. This test ensures the controller handles both.
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "Hash Indexed Trigger",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Test prompt: {{link}}",
          mcp_servers: [],
          trigger_conditions_attributes: {
            "0" => {
              condition_type: "slack",
              _destroy: "0",
              configuration: {
                channel_id: "C999888",
                channel_name: "test-hash",
                event_type: "new_message"
              }
            }
          }
        }
      }
    end

    trigger = Trigger.last
    assert_redirected_to trigger_path(trigger)
    condition = trigger.trigger_conditions.first
    assert_equal "slack", condition.condition_type
    assert_equal "C999888", condition.channel_id
  end

  test "should create schedule trigger with conditions" do
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "New Schedule Trigger",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Run daily check at {{time}}",
          mcp_servers: [],
          trigger_conditions_attributes: [
            {
              condition_type: "schedule",
              configuration: {
                interval: "1",
                unit: "days",
                time: "09:00",
                timezone: "Eastern Time (US & Canada)"
              }
            }
          ]
        }
      }
    end

    trigger = Trigger.last
    assert_redirected_to trigger_path(trigger)
    condition = trigger.trigger_conditions.first
    assert_equal "schedule", condition.condition_type
    assert_equal "days", condition.schedule_unit
    assert_equal 1, condition.schedule_interval
    assert_equal "09:00", condition.schedule_time
  end

  test "should create ao_event trigger with conditions" do
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "Zimmer Event Trigger",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Session needs input: {{event}}",
          mcp_servers: [],
          trigger_conditions_attributes: [
            {
              condition_type: "ao_event",
              configuration: {
                event_name: "session_needs_input"
              }
            }
          ]
        }
      }
    end

    trigger = Trigger.last
    assert_redirected_to trigger_path(trigger)
    condition = trigger.trigger_conditions.first
    assert_equal "ao_event", condition.condition_type
    assert_equal "session_needs_input", condition.ao_event_name
  end

  test "should create trigger with multiple conditions" do
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "Multi Condition Trigger",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Triggered: {{event}} {{link}}",
          mcp_servers: [],
          trigger_conditions_attributes: [
            {
              condition_type: "slack",
              configuration: {
                channel_id: "C123456",
                channel_name: "test",
                event_type: "new_message"
              }
            },
            {
              condition_type: "schedule",
              configuration: {
                interval: "15",
                unit: "minutes"
              }
            }
          ]
        }
      }
    end

    trigger = Trigger.last
    assert_equal 2, trigger.trigger_conditions.count
  end

  test "should create trigger with reuse_session enabled" do
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "Reuse Session Trigger",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Check at {{time}}",
          reuse_session: "1",
          mcp_servers: [],
          trigger_conditions_attributes: [
            {
              condition_type: "schedule",
              configuration: {
                interval: "5",
                unit: "minutes"
              }
            }
          ]
        }
      }
    end

    assert Trigger.last.reuse_session
  end

  test "should not create trigger with invalid params" do
    assert_no_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "",
          agent_root_name: "zimmer",
          prompt_template: "Test",
          trigger_conditions_attributes: [
            {
              condition_type: "slack",
              configuration: {
                channel_id: "C123"
              }
            }
          ]
        }
      }
    end

    assert_response :unprocessable_entity
  end

  test "should show trigger" do
    get trigger_path(@trigger)
    assert_response :success
    assert_select "h1", @trigger.name
  end

  test "show lists held Slack messages, waiting ones first, each with the session that took it" do
    get trigger_path(@trigger)
    assert_select "#held-slack-messages", 0

    taken = sessions(:active_session)
    @trigger.held_slack_messages.create!(channel_id: "C1", channel_name: "alerts", message_ts: "2.1", posted_at: 1.minute.ago,
      text: "taken one", author_name: "Alice", session: taken, delivered_at: Time.current)
    @trigger.held_slack_messages.create!(channel_id: "C1", channel_name: "alerts", message_ts: "1.1", posted_at: 1.hour.ago,
      text: "<b>waiting one</b>", author_name: "Bob", permalink: "https://example.slack.com/m1")

    get trigger_path(@trigger)
    assert_select "#held-slack-messages li", 2
    assert_select "#held-slack-messages li:first-child", /<b>waiting one<\/b>.*Waiting.*Bob in #alerts/m
    assert_select "#held-slack-messages li:first-child a[href='https://example.slack.com/m1']", "Open in Slack"
    assert_select "#held-slack-messages li:last-child a[href='#{session_path(taken)}']", "Session ##{taken.id}"
  end

  test "should show schedule trigger" do
    trigger = triggers(:enabled_schedule_trigger)
    get trigger_path(trigger)
    assert_response :success
    assert_select "h1", trigger.name
  end

  test "should show ao_event trigger" do
    trigger = triggers(:ao_event_trigger)
    get trigger_path(trigger)
    assert_response :success
    assert_select "h1", trigger.name
  end

  # The badge is asserted by its text: a `system_event` condition that fell
  # through to the fallback would still render *a* pill, carrying the raw enum
  # value, which is the shape of the bug this pins.
  test "show badges a system_event condition with words rather than its raw enum value" do
    trigger = Trigger.create!(
      name: "Quota available — wake waiting sessions",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Quota is back. {{event}}",
      trigger_conditions_attributes: [
        { condition_type: "system_event", configuration: { "event_name" => "quota_available" } }
      ]
    )

    get trigger_path(trigger)
    assert_response :success
    assert_select "span", text: "System Event", count: 1
    assert_select "span", text: "Quota available again", count: 1
    assert_select "span", text: "system_event", count: 0
  end

  test "should get edit" do
    get edit_trigger_path(@trigger)
    assert_response :success
    assert_select "h1", "Edit Trigger"
  end

  test "should update trigger" do
    patch trigger_path(@trigger), params: {
      trigger: {
        name: "Updated Name"
      }
    }

    assert_redirected_to trigger_path(@trigger)
    @trigger.reload
    assert_equal "Updated Name", @trigger.name
  end

  test "should update trigger reuse_session" do
    patch trigger_path(@trigger), params: {
      trigger: {
        reuse_session: "1"
      }
    }

    assert_redirected_to trigger_path(@trigger)
    @trigger.reload
    assert @trigger.reuse_session
  end

  test "should not update trigger with invalid params" do
    patch trigger_path(@trigger), params: {
      trigger: {
        name: ""
      }
    }

    assert_response :unprocessable_entity
  end

  test "should destroy trigger" do
    assert_difference("Trigger.count", -1) do
      delete trigger_path(@trigger)
    end

    assert_redirected_to triggers_path
  end

  test "should toggle trigger from enabled to disabled" do
    assert @trigger.enabled?

    post toggle_trigger_path(@trigger)

    @trigger.reload
    assert @trigger.disabled?
    assert_redirected_to triggers_path
  end

  test "should toggle trigger from disabled to enabled" do
    disabled_trigger = triggers(:disabled_slack_trigger)
    assert disabled_trigger.disabled?

    post toggle_trigger_path(disabled_trigger)

    disabled_trigger.reload
    assert disabled_trigger.enabled?
    assert_redirected_to triggers_path
  end

  # === Failed triggers stay visible and re-armable (issue #76) ===

  test "index shows a failed trigger with its error rather than hiding or dropping it" do
    @trigger.mark_failed(StandardError.new("Agent root 'gone' not found in catalog"))

    get triggers_path

    assert_response :success
    assert_match @trigger.name, response.body, "the failed trigger is still listed"
    assert_match "Failed", response.body
    assert_match "Agent root &#39;gone&#39; not found in catalog", response.body
    assert_match "Re-arm", response.body
  end

  test "show explains the failure and offers a re-arm" do
    @trigger.mark_failed(StandardError.new("Agent root 'gone' not found in catalog"))

    get trigger_path(@trigger)

    assert_response :success
    assert_match "This trigger failed to fire", response.body
    assert_match "Agent root &#39;gone&#39; not found in catalog", response.body
    assert_match "Re-arm", response.body
  end

  test "toggling a failed trigger re-arms it" do
    @trigger.mark_failed(StandardError.new("boom"))

    post toggle_trigger_path(@trigger)

    @trigger.reload
    assert @trigger.enabled?
    assert_nil @trigger.failed_at
    assert_nil @trigger.last_error
    assert_redirected_to triggers_path
    assert_equal "Trigger re-armed.", flash[:notice]
  end

  test "toggle returns turbo stream when requested" do
    post toggle_trigger_path(@trigger), headers: {
      "Accept" => "text/vnd.turbo-stream.html"
    }

    assert_response :success
    assert_match "turbo-stream", response.content_type
  end

  test "channels endpoint returns error when Slack not configured" do
    SlackService.stubs(:configured?).returns(false)
    get channels_triggers_path
    assert_response :service_unavailable
    json = JSON.parse(response.body)
    assert_includes json["error"], "Slack is not configured"
  end

  test "channels endpoint returns channels when Slack is configured" do
    SlackService.stubs(:configured?).returns(true)
    mock_channels = [
      OpenStruct.new(id: "C123", name: "general", is_private: false, num_members: 50),
      OpenStruct.new(id: "C456", name: "random", is_private: false, num_members: 30)
    ]
    SlackService.stubs(:list_channels).returns(mock_channels)

    get channels_triggers_path
    assert_response :success

    json = JSON.parse(response.body)
    assert_equal 2, json["channels"].length
    assert_equal "C123", json["channels"][0]["id"]
    assert_equal "general", json["channels"][0]["name"]
    assert_equal false, json["channels"][0]["is_private"]
    assert_equal 50, json["channels"][0]["num_members"]
  end

  # Not stubbing configured?: the token sits only in the store, the way a deployment
  # that keeps its secrets in Parameter Manager has it.
  test "channels endpoint lists channels when the bot token is only in the Parameter Store" do
    store = SecretProviders::Env.new({ "SLACK_BOT_TOKEN" => "xoxb-from-store" })
    SecretProviders.stubs(:chain).returns(SecretProviders::Chain.new([ store ]))
    SlackService.reset!
    SlackService.stubs(:list_channels).returns([ OpenStruct.new(id: "C123", name: "general", is_private: false, num_members: 5) ])

    get channels_triggers_path

    assert_response :success
    assert_equal "C123", JSON.parse(response.body)["channels"][0]["id"]
  ensure
    SlackService.reset!
  end

  test "channels endpoint handles Slack API errors" do
    SlackService.stubs(:configured?).returns(true)
    SlackService.stubs(:list_channels).raises(SlackService::ApiError.new("Rate limited"))

    get channels_triggers_path
    assert_response :service_unavailable

    json = JSON.parse(response.body)
    assert_includes json["error"], "Rate limited"
  end

  # Enqueue messages toggle tests
  test "should toggle enqueue_messages on when reuse_session is enabled" do
    @trigger.update!(reuse_session: true, enqueue_messages: false)

    post toggle_enqueue_messages_trigger_path(@trigger)

    @trigger.reload
    assert @trigger.enqueue_messages
    assert_redirected_to trigger_path(@trigger)
  end

  test "should toggle enqueue_messages off" do
    @trigger.update!(reuse_session: true, enqueue_messages: true)

    post toggle_enqueue_messages_trigger_path(@trigger)

    @trigger.reload
    assert_not @trigger.enqueue_messages
    assert_redirected_to trigger_path(@trigger)
  end

  test "should not toggle enqueue_messages when reuse_session is disabled" do
    @trigger.update!(reuse_session: false, enqueue_messages: false)

    post toggle_enqueue_messages_trigger_path(@trigger)

    @trigger.reload
    assert_not @trigger.enqueue_messages
    assert_redirected_to trigger_path(@trigger)
    assert_equal "Enqueue messages can only be enabled when re-use session is enabled.", flash[:alert]
  end

  test "toggle_enqueue_messages returns turbo stream when requested" do
    @trigger.update!(reuse_session: true, enqueue_messages: false)

    post toggle_enqueue_messages_trigger_path(@trigger), headers: {
      "Accept" => "text/vnd.turbo-stream.html"
    }

    assert_response :success
    assert_match "turbo-stream", response.content_type
  end

  # Resuscitate archived toggle tests
  test "should toggle resuscitate_archived on when reuse_session is enabled" do
    @trigger.update!(reuse_session: true, resuscitate_archived: false)

    post toggle_resuscitate_archived_trigger_path(@trigger)

    @trigger.reload
    assert @trigger.resuscitate_archived
    assert_redirected_to trigger_path(@trigger)
  end

  test "should toggle resuscitate_archived off" do
    @trigger.update!(reuse_session: true, resuscitate_archived: true)

    post toggle_resuscitate_archived_trigger_path(@trigger)

    @trigger.reload
    assert_not @trigger.resuscitate_archived
    assert_redirected_to trigger_path(@trigger)
  end

  test "should not toggle resuscitate_archived when reuse_session is disabled" do
    @trigger.update!(reuse_session: false, resuscitate_archived: false)

    post toggle_resuscitate_archived_trigger_path(@trigger)

    @trigger.reload
    assert_not @trigger.resuscitate_archived
    assert_redirected_to trigger_path(@trigger)
    assert_equal "Resuscitate archived can only be enabled when re-use session is enabled.", flash[:alert]
  end

  test "toggle_resuscitate_archived returns turbo stream when requested" do
    @trigger.update!(reuse_session: true, resuscitate_archived: false)

    post toggle_resuscitate_archived_trigger_path(@trigger), headers: {
      "Accept" => "text/vnd.turbo-stream.html"
    }

    assert_response :success
    assert_match "turbo-stream", response.content_type
  end

  # Catalog skills tests
  test "should create trigger with catalog_skills" do
    SkillsConfig.stubs(:exists?).returns(true)

    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "Trigger With Skills",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Do the thing: {{link}}",
          mcp_servers: [],
          catalog_skills: [ "commit", "review-pr" ],
          trigger_conditions_attributes: [
            {
              condition_type: "slack",
              configuration: {
                channel_id: "C123456",
                channel_name: "test-channel",
                event_type: "new_message"
              }
            }
          ]
        }
      }
    end

    trigger = Trigger.last
    assert_redirected_to trigger_path(trigger)
    assert_equal [ "commit", "review-pr" ], trigger.catalog_skills
  end

  test "should create trigger with empty catalog_skills" do
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "Trigger Without Skills",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Do the thing: {{link}}",
          mcp_servers: [],
          catalog_skills: [],
          trigger_conditions_attributes: [
            {
              condition_type: "slack",
              configuration: {
                channel_id: "C123456",
                channel_name: "test-channel",
                event_type: "new_message"
              }
            }
          ]
        }
      }
    end

    trigger = Trigger.last
    assert_equal [], trigger.catalog_skills
  end

  test "show page displays catalog skills" do
    SkillsConfig.stubs(:exists?).returns(true)
    @trigger.update!(catalog_skills: [ "commit", "review-pr" ])

    get trigger_path(@trigger)
    assert_response :success
    assert_select "dt", text: "Skills"
    assert_select "dd span.bg-green-100", count: 2
  end

  # Form-based creation with sub-checkboxes
  test "should create trigger with enqueue_messages and resuscitate_archived via form" do
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "Full Reuse Trigger",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Check at {{time}}",
          reuse_session: "1",
          enqueue_messages: "1",
          resuscitate_archived: "1",
          mcp_servers: [],
          trigger_conditions_attributes: [
            {
              condition_type: "schedule",
              configuration: {
                interval: "5",
                unit: "minutes"
              }
            }
          ]
        }
      }
    end

    trigger = Trigger.last
    assert trigger.reuse_session
    assert trigger.enqueue_messages
    assert trigger.resuscitate_archived
  end

  test "should clear enqueue_messages and resuscitate_archived when reuse_session is off via form" do
    assert_difference("Trigger.count") do
      post triggers_path, params: {
        trigger: {
          name: "No Reuse Trigger",
          status: "enabled",
          agent_root_name: "zimmer",
          prompt_template: "Check at {{time}}",
          reuse_session: "0",
          enqueue_messages: "1",
          resuscitate_archived: "1",
          mcp_servers: [],
          trigger_conditions_attributes: [
            {
              condition_type: "schedule",
              configuration: {
                interval: "5",
                unit: "minutes"
              }
            }
          ]
        }
      }
    end

    trigger = Trigger.last
    assert_not trigger.reuse_session
    assert_not trigger.enqueue_messages
    assert_not trigger.resuscitate_archived
  end

  # Manual invoke tests
  test "invoke creates session and redirects to it" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo",
      default_branch: "main",
      subdirectory: nil
    )
    AgentRootsConfig.stubs(:find!).with(@trigger.agent_root_name).returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    assert_difference("Session.count", 1) do
      post invoke_trigger_path(@trigger)
    end

    session = Session.last
    assert_redirected_to session_path(session)
    assert_equal "Trigger \"#{@trigger.name}\" fired manually. Session created.", flash[:notice]
  end

  test "invoke interpolates provided variables into prompt" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo",
      default_branch: "main",
      subdirectory: nil
    )
    AgentRootsConfig.stubs(:find!).with(@trigger.agent_root_name).returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    post invoke_trigger_path(@trigger), params: {
      link: "https://example.com/msg/1",
      channel: "eng-alerts"
    }

    session = Session.last
    assert_includes session.prompt, "https://example.com/msg/1"
    assert_includes session.prompt, "#eng-alerts"
  end

  test "invoke passes the Slack identifiers through from the Run Now form" do
    AgentRootsConfig.stubs(:find!).returns(
      OpenStruct.new(url: "https://github.com/test/repo", default_branch: "main", subdirectory: nil)
    )
    AgentSessionJob.stubs(:enqueue_new_session)
    @trigger.update!(prompt_template: "Reply in {{channel_id}} under {{thread_ts}}")

    post invoke_trigger_path(@trigger), params: { channel_id: "C0A6BF8T45R", thread_ts: "1704067000.000100" }

    assert_equal "Reply in C0A6BF8T45R under 1704067000.000100", Session.last.prompt
  end

  test "invoke works without any variable params" do
    # Use the schedule trigger which has {{date}} and {{time}} (auto-populated)
    trigger = triggers(:enabled_schedule_trigger)
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo",
      default_branch: "main",
      subdirectory: nil
    )
    AgentRootsConfig.stubs(:find!).with(trigger.agent_root_name).returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    assert_difference("Session.count", 1) do
      post invoke_trigger_path(trigger)
    end

    assert_redirected_to session_path(Session.last)
  end

  test "invoke alerts when the re-used session took nothing, and the trigger's pages show the drop" do
    @trigger.update!(reuse_session: true, enqueue_messages: false, last_session_id: sessions(:running).id)

    post invoke_trigger_path(@trigger)

    assert_nil flash[:notice]
    assert_match(/dropped this fire/, flash[:alert])

    get trigger_path(@trigger)
    assert_select "dt", text: "Last Dropped Event"
    assert_match(/Enqueue messages is off/, response.body)
    get triggers_path
    assert_match(/Dropped an event/, response.body)
  end

  test "invoke redirects back to trigger on failure" do
    AgentRootsConfig.stubs(:find!).raises(AgentRootsConfig::AgentRootNotFoundError.new("Not found"))

    post invoke_trigger_path(@trigger)

    assert_redirected_to trigger_path(@trigger)
    assert_match "Failed to invoke trigger", flash[:alert]
  end

  test "show page renders Run Now button" do
    get trigger_path(@trigger)
    assert_response :success
    assert_select "button", text: /Run Now/
  end

  test "show page renders invoke panel with variable fields for slack trigger" do
    get trigger_path(@trigger)
    assert_response :success
    # The slack trigger fixture uses {{link}} and {{channel}} variables
    assert_select "[data-trigger-invoke-target='panel']"
    assert_select "label", text: "{{link}}"
    assert_select "label", text: "{{channel}}"
  end

  test "show page renders invoke panel without variable fields for schedule trigger" do
    trigger = triggers(:enabled_schedule_trigger)
    get trigger_path(trigger)
    assert_response :success
    assert_select "[data-trigger-invoke-target='panel']"
    # Schedule trigger uses {{date}} and {{time}} which are auto-populated
    assert_select "label", text: "{{link}}", count: 0
  end

  test "the form's scheduling class is permitted, and blank means derive" do
    trigger = triggers(:enabled_schedule_trigger)

    patch trigger_path(trigger), params: { trigger: { name: trigger.name, scheduling_class: "priority" } }
    assert_equal SessionGenesis::PRIORITY, trigger.reload.scheduling_class

    patch trigger_path(trigger), params: { trigger: { name: trigger.name, scheduling_class: "" } }
    assert_nil trigger.reload.scheduling_class, "the \"Default\" option submits blank, not a class named empty"
  end

  test "changing the class on the form moves the trigger's waiting sessions and says how many" do
    trigger = triggers(:enabled_schedule_trigger)
    trigger.update!(scheduling_class: SessionGenesis::SPOT)
    session = sessions(:waiting)
    # A trigger-spawned session carries the trigger's condition genesis; the sweep
    # keys on it to leave a hand-fired Invoke's web_ui session alone.
    session.update!(scheduling_class: SessionGenesis::SPOT,
      genesis: SessionGenesis::SCHEDULE,
      metadata: { "trigger_id" => trigger.id })

    patch trigger_path(trigger), params: { trigger: { name: trigger.name, scheduling_class: "priority" } }

    assert_equal SessionGenesis::PRIORITY, session.reload.scheduling_class
    assert_equal "Trigger updated successfully. 1 already-spawned waiting session moved to priority.",
      flash[:notice]
  end

  test "an edit that leaves the class alone says nothing about sessions" do
    trigger = triggers(:enabled_schedule_trigger)

    patch trigger_path(trigger), params: { trigger: { name: "Renamed" } }

    assert_equal "Trigger updated successfully.", flash[:notice]
  end

  test "the form's precedence is permitted, and blank predefines nothing" do
    trigger = triggers(:enabled_schedule_trigger)

    patch trigger_path(trigger), params: { trigger: { name: trigger.name, precedence: "750" } }
    assert_equal 750, trigger.reload.precedence

    patch trigger_path(trigger), params: { trigger: { name: trigger.name, precedence: "" } }
    assert_nil trigger.reload.precedence, "an empty field predefines nothing, rather than a rank of zero"
  end

  test "the trigger page shows a predefined precedence" do
    trigger = triggers(:enabled_schedule_trigger)

    get trigger_path(trigger)
    assert_response :success
    assert_select "#trigger-precedence", text: /none predefined/

    trigger.update!(precedence: 4242)
    get trigger_path(trigger)
    assert_select "#trigger-precedence", text: /4242/
  end

  test "the form sets and clears the model and effort, and the page shows them" do
    trigger = triggers(:enabled_schedule_trigger)

    get trigger_path(trigger)
    assert_select "#trigger-model", text: /agent root's default/
    assert_select "#trigger-effort", text: /model's default/

    patch trigger_path(trigger), params: { trigger: { name: trigger.name, model: "fable", effort: "low" } }
    assert_redirected_to trigger_path(trigger)
    assert_equal [ "fable", "low" ], trigger.reload.values_at(:model, :effort)

    get trigger_path(trigger)
    assert_select "#trigger-model", text: /fable/
    assert_select "#trigger-effort", text: /low/
    get triggers_path
    assert_select "span", text: "fable · low effort"
    get edit_trigger_path(trigger)
    assert_select "select[name='trigger[model]'] option[selected]", text: "fable"
    assert_select "select[name='trigger[effort]'] option[selected]", text: "low"

    patch trigger_path(trigger), params: { trigger: { name: trigger.name, model: "", effort: "" } }
    assert_equal [ nil, nil ], trigger.reload.values_at(:model, :effort)
  end

  test "a refused model re-renders the form with the error and the value that was refused" do
    trigger = triggers(:enabled_schedule_trigger)

    patch trigger_path(trigger), params: { trigger: { name: trigger.name, model: "terra", effort: "" } }

    assert_response :unprocessable_entity
    assert_select "li", text: /Model "terra" is not valid for the claude_code runtime/
    assert_select "select[name='trigger[model]'] option[selected]", text: "terra (not available)"
    assert_nil trigger.reload.model
  end

  test "the effort field is hidden for a model that takes none" do
    trigger = triggers(:enabled_schedule_trigger)
    trigger.update!(model: "haiku")

    get edit_trigger_path(trigger)
    assert_select "[data-trigger-session-model-target='effortField'].hidden"
  end

  test "the trigger page shows the effective class and where it came from" do
    trigger = triggers(:enabled_schedule_trigger)

    get trigger_path(trigger)
    assert_response :success
    assert_select "#trigger-scheduling-class", text: /spot/
    assert_match(/default for its conditions/, response.body)

    trigger.update!(scheduling_class: SessionGenesis::PRIORITY)
    get trigger_path(trigger)
    assert_select "#trigger-scheduling-class", text: /priority/
    assert_match(/set on this trigger/, response.body)
  end

  # --- the picker's availability flag ----------------------------------------
  #
  # #538: the trigger form drives the same Stimulus picker the session form
  # does, and a trigger that names a server which cannot start fails every
  # session it fires — so it needs the same warning at pick time.
  test "the trigger form's picker payload carries each server's availability" do
    with_mixed_availability_catalog { get new_trigger_path }
    assert_response :success

    value = css_select("[data-catalog-field='mcp_servers']").first["data-catalog-multiselect-items-value"]
    servers = JSON.parse(value)

    assert_equal %w[context7 zimmer-self-session strad-secrets-staging-rw strad-secrets-oauth],
      servers.map { |s| s["key"] }, "flagged, not hidden"

    unseeded = servers.find { |s| s["key"] == "strad-secrets-staging-rw" }
    assert_equal true, unseeded["unavailable"]
    assert_equal "STRAD_STAGING_API_KEY unresolved", unseeded["unavailable_reason"]
    assert_equal false, servers.find { |s| s["key"] == "context7" }["unavailable"]
  end

  # zimmer#853's other half. The heal keeps a name the catalog stopped
  # resolving, and the form is where an operator meets it — so the form's
  # control posts it back (see `preserve_unknown` on the catalog multi-select) and
  # the server has to accept that round-trip. If it did not, an edit to some
  # other field would silently delete the very name the alert told them to remap.
  test "an unresolvable MCP server survives an edit that posts it back unchanged" do
    ServersConfig.stubs(:exists?).returns(true)
    ServersConfig.stubs(:exists?).with("slack-workspace").returns(false)
    @trigger.update_column(:mcp_servers, [ "keeper", "slack-workspace" ])

    patch trigger_path(@trigger), params: {
      trigger: { name: "Renamed by the operator", mcp_servers: [ "keeper", "slack-workspace" ] }
    }

    @trigger.reload
    assert_equal "Renamed by the operator", @trigger.name
    assert_equal [ "keeper", "slack-workspace" ], @trigger.mcp_servers
  end

  # ...and taking it off is still how a DELETION is repaired. The operator's
  # judgement is the whole point: the heal cannot tell a rename from a removal,
  # so it defers, and this is the deferral being exercised.
  test "an unresolvable MCP server is removed when the operator omits it" do
    ServersConfig.stubs(:exists?).returns(true)
    ServersConfig.stubs(:exists?).with("slack-workspace").returns(false)
    @trigger.update_column(:mcp_servers, [ "keeper", "slack-workspace" ])

    patch trigger_path(@trigger), params: { trigger: { mcp_servers: [ "keeper" ] } }

    assert_equal [ "keeper" ], @trigger.reload.mcp_servers
  end

  # --- GitHub rate limit banner ----------------------------------------------

  def spent_search_reading
    GithubRateLimitReport::Reading.new(
      credential: "GH_TOKEN", login: "tadasant", resource: "search", remaining: 0, limit: 30,
      reset_at: 40.seconds.from_now, spent: true, polling: :paused, backoff: false
    )
  end

  test "a GitHub trigger's page and the list show a spent GitHub budget, its reset and whether polling continues" do
    GithubRateLimitReport.stubs(:spent).returns([ spent_search_reading ])

    get trigger_path(triggers(:github_label_trigger))
    assert_response :success
    assert_select "[data-testid=github-rate-limit]" do
      assert_select "h4", "GitHub rate limit spent"
      assert_select "li", /GH_TOKEN \(tadasant\)'s search budget is spent: 0\/30 left, resets .* UTC \(in under a minute\)\. GitHub trigger polling is paused until then\./
    end

    get triggers_path
    assert_select "[data-testid=github-rate-limit]", 1
  end

  test "a trigger with no GitHub condition shows no GitHub banner, and nothing spent shows none" do
    GithubRateLimitReport.stubs(:spent).returns([ spent_search_reading ])
    get trigger_path(triggers(:enabled_slack_trigger))
    assert_select "[data-testid=github-rate-limit]", 0

    GithubRateLimitReport.stubs(:spent).returns([])
    get trigger_path(triggers(:github_label_trigger))
    assert_select "[data-testid=github-rate-limit]", 0
  end
  # --- Script triggers ------------------------------------------------------

  SCRIPT = { "params" => [ { "name" => "guest_name", "required" => true } ],
      "steps" => [ { "server" => "zimmer", "tool" => "post", "arguments" => { "text" => "Hi {{guest_name|slack}}" } } ] }.freeze

  test "the new script trigger form starts from the TypeScript example, with no condition yet" do
    get new_trigger_path(type: "script")

    assert_response :success
    assert_select "input[name='trigger[runs]'][value='script']"
    assert_select "textarea[name='trigger[script]']", text: /slack-zimmer__slack_post_message/
    assert_select "textarea[name='trigger[script_code]']", text: /export default/
    assert_select "input[name='trigger[script_kind]'][value='code'][checked]"
    assert_select "[data-trigger-form-target='conditionsContainer']", count: 1
    assert_select "[data-trigger-form-target='conditionCard']", count: 0
  end

  test "the script form saves TypeScript and a schedule, and fills both back in to edit" do
    fields = { runs: "script", name: "Check", agent_root_name: "zimmer", script_kind: "code",
               script_code: "export default async () => {\r\n  return 1;\r\n}", script_tools: "zimmer/get_session\r\n\r\n",
               script_params: "note*: what to say\r\nextra", script_timeout_seconds: "30", script: "{ ignored",
               trigger_conditions_attributes: { "0" => { condition_type: "schedule", configuration: { interval: "5", unit: "minutes", timezone: "UTC" } } } }
    post triggers_path, params: { trigger: fields.merge(script_params: "note: what to say\r\nextra") }
    trigger = Trigger.order(:id).last
    assert_redirected_to trigger_path(trigger)

    assert_equal "export default async () => {\n  return 1;\n}", trigger.script["code"]
    assert_equal %w[zimmer/get_session], trigger.script["tools"]
    assert_equal 30, trigger.script["timeout_seconds"]
    assert_equal [ { "name" => "note", "required" => false, "description" => "what to say" }, { "name" => "extra", "required" => false } ], trigger.script["params"]
    assert_equal %w[schedule], trigger.condition_types

    get trigger_path(trigger)
    assert_response :success
    assert_select "pre", text: /return 1/
    get edit_trigger_path(trigger)
    assert_select "textarea[name='trigger[script_params]']", text: /note: what to say/
    assert_select "[data-trigger-form-target='conditionCard']", count: 1

    # A schedule supplies no variables, so a required one could never be filled.
    post triggers_path, params: { trigger: fields }
    assert_response :unprocessable_entity
    assert_includes response.body, "requires note"
    assert_select "textarea[name='trigger[script_code]']", text: /return 1/
  end

  test "creating a script trigger from the form, and a blank script re-renders the script form" do
    assert_difference("Trigger.count", 1) do
      post triggers_path, params: { trigger: { runs: "script", name: "RSVP", agent_root_name: "zimmer", script: SCRIPT.to_json } }
    end
    trigger = Trigger.order(:id).last
    assert_redirected_to trigger_path(trigger)
    assert trigger.script_backed?

    assert_no_difference("Trigger.count") do
      post triggers_path, params: { trigger: { runs: "script", name: "RSVP", agent_root_name: "zimmer", script: "" } }
    end
    assert_response :unprocessable_entity
    assert_select "input[name='trigger[runs]'][value='script']"
    assert_includes response.body, "Script can&#39;t be blank"
  end

  test "editing a script trigger shows its script, and an invalid one is refused" do
    trigger = Trigger.create!(name: "RSVP", agent_root_name: "zimmer", script: SCRIPT)

    get edit_trigger_path(trigger)
    assert_response :success
    assert_select "textarea[name='trigger[script]']", text: /Hi \{\{guest_name\|slack\}\}/

    patch trigger_path(trigger), params: { trigger: { runs: "script", name: "RSVP", agent_root_name: "zimmer", script: "{ nope" } }
    assert_response :unprocessable_entity
    assert_includes response.body, "not valid JSON"
  end

  test "the show page lists the script and its runs, and Run queues one with the params" do
    trigger = Trigger.create!(name: "RSVP", agent_root_name: "zimmer", script: SCRIPT)

    assert_difference("ScriptRun.count", 1) do
      post invoke_trigger_path(trigger), params: { script_var_guest_name: "Guest1", text: "ignored" }
    end
    run = ScriptRun.order(:id).last
    assert_redirected_to trigger_path(trigger, anchor: "script-run-#{run.id}")
    assert_equal({ "guest_name" => "Guest1" }, run.variables)

    get trigger_path(trigger)
    assert_response :success
    assert_select "input[name='script_var_guest_name']"
    assert_select "#script-run-#{run.id}"
    assert_includes response.body, "Recent Script Runs"

    post invoke_trigger_path(trigger), params: {}
    assert_redirected_to trigger_path(trigger)
    assert_match(/Missing required variable/, flash[:alert])
  end
end
