# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class McpServerPredictionTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  Server = Struct.new(:name, :title, :description)
  SERVERS = [ Server.new("notion", "Notion", "Pages and databases"), Server.new("gmail-ro", "Gmail", "Read mail"),
              Server.new("grafana", "Grafana", "Logs and metrics") ].freeze

  setup do
    @parent = sessions(:running)
    @session = sessions(:needs_input)
    @session.update_columns(parent_session_id: @parent.id, prompt: "Summarise the unread mail", mcp_servers: [ "notion", "zimmer-self-session" ])
    OpenaiClient.stubs(:api_key).returns("sk-test")
  end

  def turn_on = AppSetting.editable.update!(mcp_server_prediction_enabled: true)

  def stub_answers(answers)
    requests = []
    OpenaiClient.any_instance.stubs(:chat_completion).with { |body| requests << body }
      .returns("choices" => [ { "message" => { "content" => JSON.generate(answers) } } ])
    requests
  end

  test "off, or for a session nothing started, it records nothing" do
    assert_nil McpServerPrediction.record!(@session)
    turn_on
    @session.update_columns(parent_session_id: nil)
    assert_nil McpServerPrediction.record!(@session)
    assert_empty McpServerPrediction.all
  end

  test "it asks about every attachable server after the spawn, and changes nothing on the session" do
    turn_on
    prediction = nil
    assert_enqueued_with(job: McpServerPredictionJob, queue: "inference", priority: DecisionModels::BACKGROUND_PRIORITY) { prediction = McpServerPrediction.record!(@session) }
    assert_equal %w[notion zimmer-self-session], prediction.given_servers.sort

    requests = stub_answers("notion" => 0.1, "gmail-ro" => 0.9, "grafana" => 0.6)
    McpServerPrediction.stubs(:attachable_servers).returns(SERVERS)
    2.times { McpServerPredictionJob.perform_now(prediction.id, McpServerPrediction.digest("Summarise the unread mail")) }

    assert_includes requests.sole[:messages].last[:content], "Summarise the unread mail"
    assert_equal %w[notion gmail-ro grafana], requests.sole.dig(:response_format, :json_schema, :schema, :required)
    assert_equal [ "notion", "zimmer-self-session" ], @session.reload.mcp_servers
    assert_not_includes DecisionModelCall.sole.attributes.to_json, "Summarise the unread mail"
  end

  test "with Jev as challenger, both models are asked about the same prompt" do
    DecisionModels::Providers::Typesafe.stubs(:api_key).returns("ts-test")
    DecisionModelSetting.apply!(feature: "mcp_server_prediction", updated_by: "test", challenger_provider: "typesafe", challenger_model: "jev-1.16.0")
    turn_on
    prediction = McpServerPrediction.record!(@session)
    stub_answers("notion" => 0.1, "gmail-ro" => 0.9, "grafana" => 0.1)
    prediction.predict!(servers: SERVERS)

    asked = nil
    DecisionModels::Providers::Typesafe.any_instance.stubs(:ask).with { |**args| asked = args }
      .returns(answers: { "gmail-ro" => { "noul" => 0.8 } }, model: "jev-1.16.0", input_tokens: 10)
    DecisionModelChallengerJob.perform_now(DecisionModelCall.primary.sole.id)

    assert_includes asked[:state], "Summarise the unread mail"
    assert_equal %w[notion gmail-ro grafana], asked[:questions].map(&:key)
    assert_equal [ "openai/gpt-6-luna", "typesafe/jev-1.16.0" ], McpServerPrediction.summary[:models].pluck(:model)
  end

  test "a model chosen after a comparison ended is scored on its own" do
    turn_on
    compared = McpServerPrediction.record!(@session)
    call = ->(subject, role, provider, **rest) do
      DecisionModelCall.create!(feature: "mcp_server_prediction", subject: subject, role: role, provider: provider, model: "m",
        questions: { "gmail-ro" => {} }, answers: { "gmail-ro" => { "noul" => 0.9 } }, **rest)
    end
    failed = call.(compared, "primary", "openai", error: "no credits")
    call.(compared, "challenger", "typesafe", primary_call: failed)
    later = McpServerPrediction.create!(session: sessions(:waiting), given_servers: [])
    call.(later, "primary", "typesafe")

    extras = McpServerPrediction.summary[:models].to_h { |row| [ row.values_at(:role, :model), row[:extras_per_session] ] }
    assert_equal 1.0, extras[[ "primary", "typesafe/m" ]]
    assert_nil extras[[ "challenger", "typesafe/m" ]], "nothing to compare it with"
  end

  test "the health report says why a model failed" do
    turn_on
    prediction = McpServerPrediction.record!(@session)
    OpenaiClient.any_instance.stubs(:chat_completion).raises(OpenaiClient::Error.new("OpenAI answered 400: no such thing"))
    prediction.predict!(servers: SERVERS)

    assert_equal "OpenAI answered 400: no such thing", McpServerPrediction.summary[:models].sole[:last_error]
    assert_match(/1 errors in 1 calls \(last: OpenAI answered 400: no such thing\)/,
      Mcp::Tools::GetSystemHealth.new(context: Mcp::Context.new(base_url: "http://test.host")).call({}))
  end

  test "a session given another prompt before the job ran is not asked about" do
    turn_on
    prediction = McpServerPrediction.record!(@session)
    requests = stub_answers("notion" => 0.1)
    @session.update_columns(prompt: "Something else entirely")

    McpServerPredictionJob.perform_now(prediction.id, McpServerPrediction.digest("Summarise the unread mail"))

    assert_empty requests
  end

  test "a server that came with a plugin is held, so naming it is not an extra" do
    turn_on
    Session.any_instance.stubs(:plugin_mcp_servers).returns([ "grafana" ])
    prediction = McpServerPrediction.record!(@session)
    stub_answers("notion" => 0.1, "gmail-ro" => 0.1, "grafana" => 0.9)
    prediction.predict!(servers: SERVERS)

    assert_equal 0.0, McpServerPrediction.summary[:models].sole[:extras_per_session]
  end

  test "changing a session's servers is noted on its prediction" do
    turn_on
    name = ServersConfig.all.map(&:name).without("notion", *McpServerPrediction::IGNORED_SERVERS).first
    prediction = McpServerPrediction.record!(@session)

    result = Sessions::UpdateCatalogSelection.call(session: @session, attribute: :mcp_servers, values: [ name ], actor: :mcp)

    assert result.ok?, result.error
    assert_equal [ name ], prediction.reload.added_servers
  end

  test "a failure to record never reaches the spawn" do
    turn_on
    McpServerPrediction.stubs(:create!).raises(ActiveRecord::ConnectionNotEstablished)
    assert_nil McpServerPrediction.record!(@session)
  end

  test "the score is against the servers given at the start, and a server added later changes nothing" do
    turn_on
    root = Struct.new(:default_mcp_servers, :default_plugins).new([ "notion" ], [])
    Session.any_instance.stubs(:resolved_agent_root).returns(root)
    @session.update_columns(mcp_servers: %w[notion grafana not-attachable zimmer-self-session])
    prediction = McpServerPrediction.record!(@session)
    stub_answers("notion" => 0.1, "gmail-ro" => 0.9, "grafana" => 0.9)
    prediction.predict!(servers: SERVERS)

    keys = %i[scored given named beyond_defaults beyond_defaults_named exact extras extras_per_session top_missed top_extra]
    expected = [ 1, 2, 1, 1, 1, 0, 1, 1.0, { "notion" => 1 }, { "gmail-ro" => 1 } ]
    assert_equal expected, McpServerPrediction.summary[:models].sole.values_at(*keys)

    before = @session.user_selected_mcp_servers
    @session.update_columns(mcp_servers: before + [ "gmail-ro" ])
    McpServerPrediction.note_change!(@session, before: before)
    assert_equal [ "gmail-ro" ], prediction.reload.added_servers
    assert_equal expected, McpServerPrediction.summary[:models].sole.values_at(*keys)

    text = Mcp::Tools::GetSystemHealth.new(context: Mcp::Context.new(base_url: "http://test.host")).call({})
    assert_includes text, "named 1 of 2 servers given at the start (1 of 1 beyond the agent root's defaults), " \
      "1 it was not given (1.0 per session), exactly right for 0 of 1 sessions"
    assert_includes text, "most missed: `notion` 1; most often extra: `gmail-ro` 1"

    card = ApplicationController.render(partial: "health/mcp_server_prediction",
      locals: { health_report: { mcp_server_prediction_health: McpServerPrediction.summary } })
    cells = Nokogiri::HTML(card).css("tbody td").map { |cell| cell.text.squish }
    assert_equal [ "openai/gpt-6-luna primary", "1 of 2", "1 of 1", "1.0", "0 of 1", "0 of 1" ], cells.first(6)
    assert_includes card.squish, "notion (1)"
  end

  test "naming every server given and no other is exactly right" do
    turn_on
    prediction = McpServerPrediction.record!(@session)
    stub_answers("notion" => 0.9, "gmail-ro" => 0.1, "grafana" => 0.1)
    prediction.predict!(servers: SERVERS)

    assert_equal [ 1, 1, 1, 0 ], McpServerPrediction.summary[:models].sole.values_at(:scored, :exact, :named, :extras)
  end

  test "a server that comes with one of the agent root's default plugins is one of its defaults" do
    turn_on
    root = Struct.new(:default_mcp_servers, :default_plugins).new([], [ "bundle" ])
    Session.any_instance.stubs(:resolved_agent_root).returns(root)
    PluginsConfig.stubs(:find).with("bundle").returns(Struct.new(:mcp_servers).new([ "notion" ]))
    prediction = McpServerPrediction.record!(@session)
    stub_answers("notion" => 0.9, "gmail-ro" => 0.1, "grafana" => 0.1)
    prediction.predict!(servers: SERVERS)

    assert_equal [ 1, 0 ], McpServerPrediction.summary[:models].sole.values_at(:given, :beyond_defaults)
  end

  test "with no agent root to compare with, no given server is called beyond its defaults" do
    turn_on
    Session.any_instance.stubs(:resolved_agent_root).returns(nil)
    prediction = McpServerPrediction.record!(@session)
    stub_answers("notion" => 0.9, "gmail-ro" => 0.1, "grafana" => 0.1)
    prediction.predict!(servers: SERVERS)

    assert_equal [ 1, 1, 0 ], McpServerPrediction.summary[:models].sole.values_at(:given, :named, :beyond_defaults)
  end

  test "a given server the model gave no usable answer on is not a miss" do
    turn_on
    prediction = McpServerPrediction.record!(@session)
    DecisionModelCall.create!(feature: "mcp_server_prediction", subject: prediction, role: "primary", provider: "typesafe", model: "m",
      questions: { "notion" => {}, "gmail-ro" => {} }, answers: { "gmail-ro" => { "noul" => 0.1 } })

    assert_equal [ 1, 0, {} ], McpServerPrediction.summary[:models].sole.values_at(:scored, :given, :top_missed)
  end

  test "a challenger is scored against the same given servers" do
    turn_on
    prediction = McpServerPrediction.record!(@session)
    answered = ->(role, score, **rest) do
      DecisionModelCall.create!(feature: "mcp_server_prediction", subject: prediction, role: role, provider: "typesafe", model: role,
        questions: { "notion" => {} }, answers: { "notion" => { "noul" => score } }, **rest)
    end
    primary = answered.("primary", 0.1)
    answered.("challenger", 0.9, primary_call: primary)

    assert_equal [ [ 1, 0, 0 ], [ 1, 1, 1 ] ], McpServerPrediction.summary[:models].map { |row| row.values_at(:given, :named, :exact) }
  end
end
