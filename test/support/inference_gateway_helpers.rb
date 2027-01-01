# frozen_string_literal: true

require "socket"

# The operator's inference gateway, as tests need it: its settings, its stored
# model list, and a local server that answers as it does.
module InferenceGatewayHelpers
  GATEWAY_KEY = "gateway-test-key"

  # @param models [Array<Hash>] rows as InferenceGatewayModelsClient#models gives them
  def store_gateway_list(*models)
    list = InferenceGatewayModelList.find_or_initialize_by(id: InferenceGatewayModelList::ROW_ID)
    list.update!(models: models, status: "ok", attempted_at: Time.current, fetched_at: Time.current)
    list
  end

  def gateway_model(id, context: 200_000, output: 32_000, images: false)
    { "id" => id, "context" => context, "output" => output, "images" => images }
  end

  def with_gateway_settings(base_url: "https://gateway.example.com/v1", key: GATEWAY_KEY, &block)
    values = { "INFERENCE_GATEWAY_BASE_URL" => base_url, "INFERENCE_GATEWAY_API_KEY" => key }
    chain = Object.new
    chain.define_singleton_method(:get) { |name| values[name] }
    SecretProviders.stub(:chain, chain, &block)
  end

  # Serves each connection with the block, which gets the socket and the request's
  # raw head and writes whatever it likes.
  #
  # @yieldparam base_url [String]
  def with_gateway(answer)
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      loop do
        socket = server.accept
        head = +""
        while (line = socket.gets) && line != "\r\n"
          head << line
        end
        answer.call(socket, head)
      rescue Errno::EPIPE, Errno::ECONNRESET
        nil # the client gave up, which is what some tests are about
      ensure
        socket&.close
      end
    end
    thread.report_on_exception = false
    yield "http://127.0.0.1:#{server.addr[1]}/v1"
  ensure
    thread&.kill
    thread&.join
    server&.close
  end

  def http_answer(body, status: "200 OK", headers: {})
    lines = [ "HTTP/1.1 #{status}", "Content-Type: application/json", "Content-Length: #{body.bytesize}", "Connection: close" ]
    lines.concat(headers.map { |name, value| "#{name}: #{value}" })
    "#{lines.join("\r\n")}\r\n\r\n#{body}"
  end
end
