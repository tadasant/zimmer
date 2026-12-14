# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class TriggersMcpEventControllerTest < ActionDispatch::IntegrationTest
  include McpEventCatalogHelper

  setup do
    @server = FakeEventsMcpServer.start
    stub_events_catalog_server(@server.url)
    AgentRootsConfig.stubs(:names).returns(%w[zimmer])
    @api_key = "test_api_key_12345"
    ENV["API_KEYS"] = @api_key
  end

  teardown do
    @server.stop
    Mocha::Mockery.instance.teardown
  end

  test "the new-trigger form offers MCP Event and renders its fields" do
    get new_trigger_path(type: "mcp_event")

    assert_response :success
    assert_select "option[value=mcp_event][selected]"
    assert_select "[data-trigger-form-target=mcpEventConfig]:not(.hidden)"
    assert_select "input[name=?]:not([disabled])", "trigger[trigger_conditions_attributes][0][configuration][server]"
    assert_select "textarea[name=?]:not([disabled])", "trigger[trigger_conditions_attributes][0][configuration][arguments]"
    assert_select "input[name=?]:not([disabled])", "trigger[trigger_conditions_attributes][0][configuration][coalesce_key]"
  end

  test "another condition type renders the MCP event fields hidden and disabled" do
    get new_trigger_path(type: "slack")

    assert_select "[data-trigger-form-target=mcpEventConfig].hidden"
    assert_select "input[name=?][disabled]", "trigger[trigger_conditions_attributes][0][configuration][server]"
  end

  test "the form creates an mcp_event condition from the JSON text it submits" do
    post triggers_path, params: { trigger: {
      name: "Slack via events",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "{{event_id}} {{event.text|untrusted}}",
      trigger_conditions_attributes: {
        "0" => { condition_type: "mcp_event", configuration: {
          server: "slack-zimmer", event_name: FakeEventsMcpServer::EVENT_NAME,
          arguments: '{"addressed_to_bot": true}', payload_filters: '{"user_id": ["U1"]}', coalesce_key: "channel_id"
        } }
      }
    } }

    trigger = Trigger.last
    assert_redirected_to trigger_path(trigger)
    condition = trigger.trigger_conditions.sole
    assert_equal({ "addressed_to_bot" => true }, condition.mcp_event_arguments)
    assert_equal({ "user_id" => [ "U1" ] }, condition.mcp_event_payload_filters)
    assert_equal "channel_id", condition.mcp_event_coalesce_key

    get edit_trigger_path(trigger)
    assert_response :success
    assert_select "input[name=?][value=channel_id]", "trigger[trigger_conditions_attributes][0][configuration][coalesce_key]"
    assert_includes response.body, "{&quot;addressed_to_bot&quot;:true}"
  end

  test "the form refuses a template that writes a payload field bare" do
    assert_no_difference -> { Trigger.count } do
      post triggers_path, params: { trigger: {
        name: "Slack via events", status: "enabled", agent_root_name: "zimmer", prompt_template: "Do: {{event.text}}",
        trigger_conditions_attributes: { "0" => { condition_type: "mcp_event",
                                                  configuration: { server: "slack-zimmer", event_name: FakeEventsMcpServer::EVENT_NAME } } }
      } }
    end
    assert_includes response.body, "{{event.text|untrusted}}"
  end

  test "the form refuses every Slack message as a session per message, and takes it as a passive-listening feed" do
    params = ->(serves) do
      { trigger: {
        name: "Slack passive feed", status: "enabled", agent_root_name: "zimmer", prompt_template: "{{event_id}}",
        trigger_conditions_attributes: { "0" => { condition_type: "mcp_event", configuration: {
          server: "slack-zimmer", event_name: FakeEventsMcpServer::EVENT_NAME,
          arguments: '{"addressed_to_bot": false}', serves: serves
        } } }
      } }
    end

    # The form's "Fire a session per event" choice submits an empty serves.
    assert_no_difference -> { Trigger.count } do
      post triggers_path, params: params.call("")
    end
    assert_includes response.body, "addressed_to_bot: false subscribes to every Slack message"

    post triggers_path, params: params.call("slack_passive")
    trigger = Trigger.last
    assert_redirected_to trigger_path(trigger)
    assert_predicate trigger.trigger_conditions.sole, :serves_slack_passive?

    get edit_trigger_path(trigger)
    assert_select "select[name=?] option[value=slack_passive][selected]", "trigger[trigger_conditions_attributes][0][configuration][serves]"
  end

  test "the API creates an mcp_event trigger with object arguments" do
    post api_v1_triggers_path, headers: { "X-API-Key" => @api_key }, params: {
      name: "Slack via events (API)",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "{{event_id}}",
      trigger_conditions_attributes: [ { condition_type: "mcp_event", configuration: {
        server: "slack-zimmer", event_name: FakeEventsMcpServer::EVENT_NAME,
        arguments: { addressed_to_bot: true, channel_ids: [ "C1", "C2" ] }, payload_filters: { user_id: [ "U1" ] },
        coalesce_key: "channel_id"
      } } ]
    }, as: :json

    assert_response :created
    condition = Trigger.find_by!(name: "Slack via events (API)").trigger_conditions.sole
    assert_equal({ "addressed_to_bot" => true, "channel_ids" => [ "C1", "C2" ] }, condition.mcp_event_arguments)
    assert_equal "channel_id", condition.mcp_event_coalesce_key
    assert_equal "channel_id", response.parsed_body.dig("trigger", "conditions", 0, "configuration", "coalesce_key")
  end

  test "action_trigger sets coalesce_key, and refuses an update that would silently drop it" do
    tool = Mcp::Tools::ActionTrigger.new(context: Mcp::Context.new(tool_groups: "triggers"))
    config = { "server" => "slack-zimmer", "event_name" => FakeEventsMcpServer::EVENT_NAME, "coalesce_key" => "channel_id" }
    tool.call("action" => "create", "name" => "Coalesced via MCP", "trigger_type" => "mcp_event", "agent_root_name" => "zimmer",
              "prompt_template" => "{{event_id}}", "configuration" => config)
    trigger = Trigger.find_by!(name: "Coalesced via MCP")
    assert_equal "channel_id", trigger.trigger_conditions.sole.mcp_event_coalesce_key

    error = assert_raises(Mcp::ToolError) do
      tool.call("action" => "update", "id" => trigger.id, "configuration" => config.except("coalesce_key"))
    end
    assert_includes error.message, "omits \"coalesce_key\""

    tool.call("action" => "update", "id" => trigger.id, "configuration" => config.merge("coalesce_key" => nil))
    assert_nil trigger.reload.trigger_conditions.sole.mcp_event_coalesce_key
  end

  test "both surfaces answer which servers publish events" do
    @server.descriptor_title = "Slack message posted"
    get mcp_event_sources_triggers_path(server: "slack-zimmer"), as: :json
    assert_response :success
    assert_equal [ FakeEventsMcpServer::EVENT_NAME ], response.parsed_body["sources"].sole["events"].map { |event| event["name"] }
    assert_equal "Slack message posted", response.parsed_body["sources"].sole["events"].sole["title"]

    get mcp_event_sources_api_v1_triggers_path(server: "slack-zimmer"), headers: { "X-API-Key" => @api_key }, as: :json
    assert_response :success
    assert response.parsed_body["publishes_events"]
    assert_equal "Slack message posted", response.parsed_body["sources"].sole["events"].sole["title"]

    get mcp_event_sources_api_v1_triggers_path(server: "no-such-server"), headers: { "X-API-Key" => @api_key }, as: :json
    assert_response :service_unavailable
  end

  test "the trigger page, the API and search_triggers all report how the condition's events arrive" do
    trigger = Trigger.create!(
      name: "Delivery state", status: "enabled", agent_root_name: "zimmer", prompt_template: "{{event_id}}",
      trigger_conditions_attributes: [ { condition_type: "mcp_event",
                                         configuration: { "server" => "slack-zimmer", "event_name" => FakeEventsMcpServer::EVENT_NAME } } ]
    )
    condition = trigger.trigger_conditions.sole
    search = Mcp::Tools::SearchTriggers.new(context: Mcp::Context.new(tool_groups: "triggers"))

    get trigger_path(trigger)
    assert_select "[data-testid=mcp-event-delivery]", text: /push: poll-only/
    get api_v1_trigger_path(trigger), headers: { "X-API-Key" => @api_key }, as: :json
    assert_equal({ "state" => "poll-only" }, response.parsed_body.dig("trigger", "conditions", 0, "mcp_event_delivery"))
    assert_includes search.call("id" => trigger.id), "*Delivery:* `poll-only`"

    McpEventWebhookSubscription.build_for(condition, base_url: "https://zimmer.test")
      .tap { |row| row.assign_attributes(state: "verified", verified_at: Time.current, subscribed_at: Time.current, refresh_before: 6.hours.from_now) }
      .save!

    get trigger_path(trigger)
    assert_select "[data-testid=mcp-event-delivery]", text: /push: verified/
    get api_v1_trigger_path(trigger), headers: { "X-API-Key" => @api_key }, as: :json
    delivery = response.parsed_body.dig("trigger", "conditions", 0, "mcp_event_delivery")
    assert_equal "verified", delivery["state"]
    assert delivery["refresh_before"].present?
    assert_includes search.call("id" => trigger.id), "*Delivery:* `verified`"
  end
end
