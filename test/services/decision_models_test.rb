# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class DecisionModelsTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  QUESTIONS = [
    DecisionModels::Question.choice(:route, "Which session?", { "s_1" => "worker 1", "s_2" => "worker 2", "none" => "neither" }),
    DecisionModels::Question.noul(:needs_slack, "Does it need Slack?")
  ].freeze

  # TypeSafe's network, for the length of the test: records each request and answers with the next
  # [status, body] (the last one repeats).
  def stub_http(responses)
    requests = []
    queue = responses.dup
    DecisionModels::Providers::Typesafe.transport = lambda do |request|
      requests << request
      status, body = queue.length > 1 ? queue.shift : queue.first
      response = Net::HTTPResponse::CODE_TO_OBJ.fetch(status.to_s, Net::HTTPUnknownResponse).new("1.1", status.to_s, "msg")
      response.instance_variable_set(:@read, true)
      response.instance_variable_set(:@body, JSON.generate(body))
      response
    end
    requests
  end

  teardown do
    DecisionModels::Providers::Typesafe.transport = nil
  end

  setup do
    DecisionModels::Providers::Typesafe.stubs(:api_key).returns("ts-test")
    OpenaiClient.stubs(:api_key).returns("sk-test")
  end

  test "Jev: questions map one-to-one, a choice's options are its criteria, and answers are checked against the menu" do
    requests = stub_http([ [ 200, {
      "model" => "jev-1.14.0",
      "answers" => {
        "route" => { "type" => "choice", "choice" => "s_2", "confidence" => 0.89, "probabilities" => { "s_1" => 0.05, "s_2" => 0.93, "s_9" => 0.02 } },
        "needs_slack" => { "type" => "noul", "noul" => 0.12 }
      },
      "usage" => { "input_tokens" => 812, "output_tokens" => 0 }
    } ] ])

    response = DecisionModels.call_provider("typesafe", "jev-latest", state: "state text", questions: QUESTIONS, timeout: 5)

    assert response.ok?
    assert_equal [ "jev-latest", "jev-1.14.0" ], [ response.model, response.resolved_model ], "floors are keyed by the name in the setting"
    assert_equal 812, response.input_tokens
    assert_equal [ "s_2", 0.93 ], response.answer(:route).to_h.values_at("choice", "confidence")
    assert_equal({ "s_1" => 0.05, "s_2" => 0.93 }, response.answer(:route).probabilities, "an option nobody offered is dropped")
    assert_in_delta 0.12, response.answer(:needs_slack).noul

    body = JSON.parse(requests.sole.body)
    assert_equal "/v1/systemone", requests.sole.path
    assert_equal "Bearer ts-test", requests.sole["Authorization"]
    assert_equal "state text", body["state"]
    assert_equal({ "type" => "choice", "instructions" => "Which session?", "criteria" => { "s_1" => "worker 1", "s_2" => "worker 2", "none" => "neither" } }, body.dig("questions", "route"))
    assert_equal({ "type" => "noul", "instructions" => "Does it need Slack?" }, body.dig("questions", "needs_slack"))
  end

  test "Jev: an option not offered, or a probability out of range, is no answer" do
    stub_http([ [ 200, { "answers" => { "route" => { "choice" => "s_99", "confidence" => 0.99 }, "needs_slack" => { "noul" => 1.4 } } } ] ])

    response = DecisionModels.call_provider("typesafe", "jev-latest", state: "s", questions: QUESTIONS, timeout: 5)

    assert_equal "the model gave no usable answer", response.error
    assert_empty response.answers
  end

  test "Jev: an error status is an error response, never a raise, and a 529 is retried once" do
    stub_http([ [ 422, { "detail" => [ { "loc" => %w[body state], "msg" => "bad", "type" => "too_long", "input" => "words someone wrote" } ] } ] ])
    response = DecisionModels.call_provider("typesafe", "jev-latest", state: "s", questions: QUESTIONS, timeout: 5)
    assert_equal "TypeSafe answered 422: body.state: too_long", response.error, "the rejected input is message text, and is not kept"

    requests = stub_http([ [ 529, { "detail" => "overloaded" } ], [ 200, { "answers" => { "needs_slack" => { "noul" => 0.7 } } } ] ])
    DecisionModels::Providers::Typesafe.any_instance.stubs(:sleep)
    response = DecisionModels.call_provider("typesafe", "jev-latest", state: "s", questions: QUESTIONS, timeout: 5)
    assert response.ok?, response.error
    assert_equal 2, requests.size
    assert_in_delta 0.7, response.answer(:needs_slack).noul
  end

  test "a provider with no key answers nothing and says why" do
    DecisionModels::Providers::Typesafe.stubs(:api_key).returns(nil)
    Rails.logger.expects(:warn).with("[DecisionModels] typesafe/jev-latest did not answer: TYPESAFE_API_KEY is not set").once

    response = DecisionModels.call_provider("typesafe", "jev-latest", state: "s", questions: QUESTIONS, timeout: 5)

    assert_equal "TYPESAFE_API_KEY is not set", response.error
    assert_empty response.answers
  end

  test "OpenAI: a strict schema built from the menu, read back into the same answers" do
    requests = []
    OpenaiClient.any_instance.stubs(:chat_completion).with { |body| requests << body }.returns(
      "model" => "gpt-6-luna", "usage" => { "prompt_tokens" => 300 },
      "choices" => [ { "message" => { "content" => JSON.generate(route: "s_1", route_confidence: 0.85, needs_slack: 0.2) } } ]
    )

    response = DecisionModels.call_provider("openai", "gpt-6-luna", state: "state text", questions: QUESTIONS, timeout: 5)

    assert_equal [ "s_1", 0.85 ], [ response.answer(:route).choice, response.answer(:route).confidence ]
    assert_in_delta 0.2, response.answer(:needs_slack).noul
    schema = requests.sole.dig(:response_format, :json_schema, :schema)
    assert_equal %w[s_1 s_2 none], schema.dig(:properties, "route", :enum)
    assert_equal %w[route route_confidence needs_slack], schema[:required]
    assert_includes requests.sole[:messages].last[:content], "state text"
  end

  test "ask records the primary call and queues the challenger with the state, which the challenger then drops" do
    DecisionModelSetting.create!(feature: "slack_fast_route", provider: "openai", model: "gpt-6-luna",
      challenger_provider: "typesafe", challenger_model: "jev-latest")
    OpenaiClient.any_instance.stubs(:chat_completion).returns(
      "choices" => [ { "message" => { "content" => JSON.generate(route: "s_1", route_confidence: 0.9, needs_slack: 0.1) } } ]
    )

    response = nil
    assert_enqueued_with(job: DecisionModelChallengerJob) do
      response = DecisionModels.ask(feature: "slack_fast_route", state: "the thread", questions: QUESTIONS)
    end
    primary = response.call
    assert_equal [ "primary", "openai", "gpt-6-luna" ], primary.values_at(:role, :provider, :model)
    assert_equal "the thread", primary.replay["state"]
    assert_equal({ "type" => "choice", "options" => %w[s_1 s_2 none] }, primary.questions["route"], "option wording, which can hold a session title, is only in the replay")

    # The input was prepared for this challenger, so it goes there whatever the setting says by then.
    DecisionModelSetting.sole.update!(challenger_provider: "openai", challenger_model: "gpt-6-sol")
    stub_http([ [ 200, { "model" => "jev-1.14.0", "answers" => { "route" => { "choice" => "s_2", "confidence" => 0.8 } } } ] ])
    DecisionModelChallengerJob.perform_now(primary.id)

    challenger = primary.reload.challenger_calls.sole
    assert_equal [ "challenger", "typesafe", "jev-latest", "jev-1.14.0", "s_2" ],
      [ challenger.role, challenger.provider, challenger.model, challenger.resolved_model, challenger.choice(:route) ]
    assert_nil primary.replay, "the message text is not kept once the comparison has it"

    DecisionModelChallengerJob.perform_now(primary.id)
    assert_equal 1, primary.challenger_calls.count, "idempotent"
  end

  test "a challenger that cannot be queued does not cost the feature its answer" do
    DecisionModelSetting.create!(feature: "slack_fast_route", challenger_provider: "typesafe", challenger_model: "jev-1.16.0")
    OpenaiClient.any_instance.stubs(:chat_completion).returns(
      "choices" => [ { "message" => { "content" => JSON.generate(route: "s_1", route_confidence: 0.9, needs_slack: 0.1) } } ]
    )
    DecisionModelChallengerJob.stubs(:perform_later).raises(ActiveRecord::ConnectionNotEstablished)

    assert_equal "s_1", DecisionModels.ask(feature: "slack_fast_route", state: "t", questions: QUESTIONS).answer(:route).choice
  end

  test "with no challenger nothing is queued and no state is kept" do
    OpenaiClient.any_instance.stubs(:chat_completion).returns("choices" => [ { "message" => { "content" => "{}" } } ])

    response = nil
    assert_no_enqueued_jobs(only: DecisionModelChallengerJob) do
      response = DecisionModels.ask(feature: "slack_fast_route", state: "the thread", questions: QUESTIONS)
    end

    assert_nil response.call.replay
  end

  test "settings: a feature runs on its default until set, refuses a provider with no key, and keeps floors per model" do
    default = DecisionModelSetting.for("slack_fast_route")
    assert_not default.persisted?
    assert_equal "openai", default.provider
    assert_in_delta 0.8, default.floor_for

    DecisionModels::Providers::Typesafe.stubs(:api_key).returns(nil)
    error = assert_raises(ActiveRecord::RecordInvalid) do
      DecisionModelSetting.apply!(feature: "slack_fast_route", updated_by: "test", challenger_provider: "typesafe", challenger_model: "jev-latest")
    end
    assert_match(/TYPESAFE_API_KEY is not set/, error.message)

    DecisionModels::Providers::Typesafe.stubs(:api_key).returns("ts-test")
    setting, changes = DecisionModelSetting.apply!(feature: "slack_fast_route", updated_by: "test", provider: "typesafe", model: "jev-latest", floor: 0.9)
    assert_equal %w[provider model floors].sort, changes.keys.sort
    assert_in_delta 0.9, setting.floor_for
    assert_in_delta 0.8, setting.floor_for("openai", "gpt-6-luna"), 0.001, "a floor set for Jev is not GPT's"

    _, changes = DecisionModelSetting.apply!(feature: "slack_fast_route", updated_by: "test", challenger_provider: "", challenger_model: "")
    assert_empty changes
  end

  test "settings: a challenger or a floor alone leaves the model following its default" do
    DecisionModelSetting.apply!(feature: "slack_fast_route", updated_by: "test", challenger_provider: "typesafe", challenger_model: "jev-1.16.0", floor: 0.7)
    LiveSetting.any_instance.stubs(:effective).with(:text_model).returns("gpt-6-sol")

    setting = DecisionModelSetting.for("slack_fast_route")
    assert setting.persisted?
    assert_equal "openai/gpt-6-sol", setting.label
  end

  test "settings: saving the default unchanged does not write a row that pins it" do
    default = DecisionModelSetting.for("slack_fast_route")

    _, changes = DecisionModelSetting.apply!(feature: "slack_fast_route", updated_by: "test", provider: default.provider, model: default.model)

    assert_empty changes
    assert_empty DecisionModelSetting.all
  end

  test "message text a challenger never came back for is dropped after a day" do
    attributes = { feature: "slack_fast_route", role: "primary", provider: "openai", model: "m", replay: { "state" => "words" } }
    old = DecisionModelCall.create!(**attributes, created_at: 2.days.ago)
    recent = DecisionModelCall.create!(**attributes)

    DecisionModelCall.drop_stale_replays

    assert_nil old.reload.replay
    assert_not_nil recent.reload.replay
  end
end
