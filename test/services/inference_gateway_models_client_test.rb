# frozen_string_literal: true

require "test_helper"

class InferenceGatewayModelsClientTest < ActiveSupport::TestCase
  Client = InferenceGatewayModelsClient

  test "asks for /models with the key and reads each model's limits" do
    head = nil
    data = [
      { id: "acme/big", context_length: 1_000_000, max_input_tokens: 900_000, max_output_tokens: 64_000, input_modalities: %w[text image] },
      { id: "acme/seeing", context_length: 128_000, capabilities: { vision: true } },
      { id: "acme/text", context_length: 8192, input_modalities: %w[text], capabilities: { vision: true } },
      { id: "acme/plain", object: "model" }
    ]
    models = with_gateway(->(socket, request) { head = request; socket.write(http_answer({ object: "list", data: data }.to_json)) }) do |url|
      client(url).models
    end

    assert_match %r{\AGET /v1/models HTTP/1.1\r\n}, head
    assert_match(/^Authorization: Bearer #{GATEWAY_KEY}\r$/i, head)
    assert_equal [
      { "id" => "acme/big", "context" => 900_000, "output" => 64_000, "images" => true },
      { "id" => "acme/seeing", "context" => 128_000, "output" => nil, "images" => true },
      { "id" => "acme/text", "context" => 8192, "output" => nil, "images" => false },
      { "id" => "acme/plain", "context" => nil, "output" => nil, "images" => nil }
    ], models
  end

  test "drops repeats and entries with no usable id, and ignores limits of the wrong type" do
    data = [ { id: "acme/a", context_length: "1M", max_output_tokens: 0, capabilities: [] }, { id: "acme/a" }, { id: 7 }, { id: "" }, "x", nil ]
    models = models_from({ data: data }.to_json)

    assert_equal [ { "id" => "acme/a", "context" => nil, "output" => nil, "images" => nil } ], models
  end

  test "an answer that is not a list of models is an error" do
    {
      "<html>" => /is not JSON/,
      "[]" => /is not a model list/,
      '{"data": {}}' => /is not a model list/,
      '{"data": []}' => /listed no models/,
      "{\"data\": [], \"x\": \"\xFF\"}" => /listed no models/
    }.each do |body, message|
      assert_match message, assert_raises(Client::Error, body) { models_from(body) }.message
    end
  end

  test "an error status or a redirect is an error, and a redirect is not followed" do
    requests = 0
    { "401 Unauthorized" => 401, "500 Oops" => 500, "302 Found" => 302 }.each do |status, code|
      error = assert_raises(Client::Error) do
        with_gateway(->(socket, _) { requests += 1; socket.write(http_answer("secret body", status: status, headers: { "Location" => "/v1/elsewhere" })) }) do |url|
          client(url).models
        end
      end
      assert_equal "The gateway answered #{code} to GET /models", error.message
    end
    assert_equal 3, requests
  end

  test "a gateway that hangs, or trickles its answer, is given up on at the deadline" do
    hang = ->(_socket, _) { sleep 5 }
    trickle = lambda do |socket, _|
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\n")
      100.times { socket.write(" "); sleep 0.05 }
    end

    [ hang, trickle ].each do |answer|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = assert_raises(Client::Error) { with_gateway(answer) { |url| client(url, deadline: 0.4).models } }
      assert_equal "The gateway did not answer in time", error.message
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 3
    end
  end

  test "an answer over the size cap is an error" do
    error = assert_raises(Client::Error) { models_from("x" * 1.2.megabytes.to_i, max_body_bytes: 1.megabyte) }

    assert_match(/larger than 1 MB/, error.message)
  end

  test "an unreachable gateway is an error that names neither the address nor the key" do
    port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }

    error = assert_raises(Client::Error) { client("http://127.0.0.1:#{port}/v1").models }

    assert_equal "Could not reach the gateway (Errno::ECONNREFUSED)", error.message
    refute_includes client("http://127.0.0.1:#{port}/v1").inspect, GATEWAY_KEY
  end

  private

  def client(url, **) = Client.new(base_url: url, api_key: GATEWAY_KEY, **)

  def models_from(body, **options)
    with_gateway(->(socket, _) { socket.write(http_answer(body)) }) { |url| client(url, **options).models }
  end
end
