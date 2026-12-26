# frozen_string_literal: true

module ScriptRuns
  # One MCP tool call a script run makes, from Zimmer's backend, and the record it
  # leaves in ScriptRun#steps.
  #
  # It goes out the way every other backend call to a catalog server does
  # (ScheduleReachabilityGate, MCP Apps): McpServerEndpoint for the URL and
  # credentials, McpApps::Client for the transport. Remote servers only. The
  # catalog's own `type` decides, checked here as well as at save because the
  # catalog can change in between.
  class ToolCall
    OPEN_TIMEOUT_SECONDS = 5
    # For the whole call, connecting and a streamed answer included. Longer than the
    # reachability probe's: this waits for a tool to do its work.
    TIMEOUT_SECONDS = 30

    # What a script's code gets back is the whole answer; the record keeps a cut copy.
    #
    # @!attribute record [Hash] status, arguments, result or error, and duration
    # @!attribute text [String, nil] the tool's text content, whole
    # @!attribute data [Object, nil] its structured content, or its text parsed as JSON
    Outcome = Data.define(:record, :text, :data) do
      def succeeded? = record["status"] == "succeeded"
      def error = record["error"]
    end

    # Never raises for anything the server did.
    #
    # @return [Outcome]
    def self.perform(server:, tool:, arguments:, timeout: TIMEOUT_SECONDS)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      outcome = attempt(server, tool, arguments, timeout)
      elapsed = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
      outcome.with(record: outcome.record.merge("duration_ms" => elapsed))
    end

    def self.attempt(server_name, tool, arguments, timeout)
      record = { "server" => server_name, "tool" => tool, "arguments" => arguments }

      server = ServersConfig.find(server_name)
      problem = unusable_reason(server)
      return failure(record, problem) if problem

      endpoint = McpServerEndpoint.new(server)
      client = McpApps::Client.new(
        url: endpoint.url, headers: endpoint.headers,
        open_timeout: OPEN_TIMEOUT_SECONDS, read_timeout: timeout, total_timeout: timeout
      )
      result = client.call_tool(tool, arguments)
      text = result_text(result)
      return failure(record, text.presence || "the tool reported an error") if result["isError"] == true

      Outcome.new(record: record.merge("status" => "succeeded", "result" => text.truncate(ScriptRun::RESULT_LIMIT)),
                  text: text, data: result_data(result, text))
    rescue McpApps::Client::Error, McpServerEndpoint::UnresolvableError, SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError => e
      failure(record, "#{e.class.name.demodulize}: #{e.message}")
    rescue JSON::GeneratorError, JSON::NestingError => e
      # A number JSON has no way to write, or nesting past its limit, in what the script sent.
      failure(record, "the arguments cannot be sent as JSON: #{e.message}")
    end
    private_class_method :attempt

    def self.failure(record, error)
      Outcome.new(record: record.merge("status" => "failed", "error" => error.truncate(ScriptRun::ERROR_LIMIT)), text: nil, data: nil)
    end
    private_class_method :failure

    def self.unusable_reason(server)
      return "not in the MCP server catalog" if server.nil?
      return "a #{server.type} server cannot be called by a script — only remote servers can" unless server.remote?
      return "the catalog marks it unavailable: #{server.unavailable_reason}" if server.declared_unavailable?

      nil
    end
    private_class_method :unusable_reason

    # A tool result's text content, joined; its structured content as JSON when it
    # has no text.
    def self.result_text(result)
      text = Array(result["content"]).filter_map { |item| item["text"].to_s if item.is_a?(Hash) && item["type"] == "text" }.join("\n")
      return text if text.present?

      result["structuredContent"].present? ? result["structuredContent"].to_json : ""
    end
    private_class_method :result_text

    def self.result_data(result, text)
      return result["structuredContent"] unless result["structuredContent"].nil?

      JSON.parse(text)
    rescue JSON::ParserError
      nil
    end
    private_class_method :result_data
  end
end
