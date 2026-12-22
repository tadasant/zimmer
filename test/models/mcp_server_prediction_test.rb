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

  test "the summary counts servers added later that the model had named, and the extras it named" do
    turn_on
    prediction = McpServerPrediction.record!(@session)
    stub_answers("notion" => 0.1, "gmail-ro" => 0.9, "grafana" => 0.6)
    prediction.predict!(servers: SERVERS)
    assert_equal [ 0, 0, 2.0 ], McpServerPrediction.summary[:models].sole.values_at(:added, :caught, :extras_per_session)

    # Added later, then removed: still a server somebody had to add. One the catalog did not offer at the
    # start is not a miss the model could have avoided.
    before = @session.user_selected_mcp_servers
    @session.update_columns(mcp_servers: %w[notion gmail-ro brand-new])
    McpServerPrediction.note_change!(@session, before: before)
    @session.update_columns(mcp_servers: %w[notion])
    McpServerPrediction.note_change!(@session, before: %w[notion gmail-ro brand-new])
    summary = McpServerPrediction.summary
    assert_equal [ 1, 1 ], summary.values_at(:sessions, :sessions_changed)
    assert_equal [ 1, 1, 1.0 ], summary[:models].sole.values_at(:added, :caught, :extras_per_session)
  end
end
