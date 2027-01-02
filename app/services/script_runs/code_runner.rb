# frozen_string_literal: true

module ScriptRuns
  # Runs a script trigger's TypeScript in a Sandbox and makes the tool calls it asks
  # for. The process on the other end of the pipe is not trusted with anything: it
  # never sees a credential or a server's URL, and every line it sends is checked here.
  #
  # Calls are made one at a time, in the order they arrive, whatever the script awaits.
  class CodeRunner
    MAX_TOOL_CALLS = 50
    MAX_LOG_BYTES = 64_000
    MAX_RESULT_BYTES = 16_000
    # One line from the script: a tool call's arguments, a log line or its result.
    MAX_LINE_BYTES = 1_000_000
    MAX_OUTPUT_BYTES = 8_000_000
    # What a tool call's arguments may take up in the run's record.
    MAX_RECORDED_ARGUMENT_BYTES = 10_000
    STDERR_KEPT_BYTES = 4_000
    REAP_SECONDS = 1

    # The script did something that ends its run. The message is the run's error.
    class Stopped < StandardError; end

    Outcome = Data.define(:steps, :logs, :result, :error)

    # @param script [TriggerScript] a `code?` one
    # @param previous [Hash, nil] see ScriptRun#previous
    # @param on_step [Proc] called with the steps so far after each tool call
    def initialize(script:, variables:, event:, run_id:, previous: nil, on_step: nil)
      @script = script
      @variables = variables
      @event = event
      @previous = previous
      @run_id = run_id
      @on_step = on_step
      @steps = []
      @logs = +""
      @stderr = +""
      @inbox = +"".b
      @outbox = +"".b
      @received = 0
      @finished = false
    end

    # @return [Outcome] never raises for anything the script or a tool did
    def call
      @deadline = now + @script.timeout_seconds
      @stdin, @stdout, @stderr_io, @process = Sandbox.spawn(timeout: @script.timeout_seconds, run_id: @run_id)
      write("source" => @script.code, "params" => @variables, "event" => @event, "previous" => @previous)
      converse
      outcome(nil)
    rescue Stopped, Sandbox::Unavailable => e
      outcome(e.message)
    ensure
      stop_process
    end

    private

    # Reads and writes the pipes until the script finishes. Never blocks past the
    # deadline on either: a script stuck in a loop does not read its answers.
    def converse
      open = [ @stdout, @stderr_io ]
      until @finished
        remaining = @deadline - now
        raise Stopped, "timed out after #{@script.timeout_seconds}s" unless remaining.positive?

        readable, writable = IO.select(open, (@outbox.empty? ? nil : [ @stdin ]), nil, remaining)
        next if readable.nil?

        flush if writable.any?
        if readable.include?(@stderr_io)
          chunk = read(@stderr_io)
          chunk ? @stderr = (@stderr + chunk).last(STDERR_KEPT_BYTES) : open.delete(@stderr_io)
        end
        if readable.include?(@stdout)
          chunk = read(@stdout)
          raise Stopped, died if chunk.nil?

          receive(chunk)
        end
      end
    end

    def read(io)
      io.read_nonblock(65_536)
    rescue IO::WaitReadable
      ""
    rescue EOFError, SystemCallError
      nil
    end

    def flush
      @outbox = @outbox.byteslice(@stdin.write_nonblock(@outbox)..)
    rescue IO::WaitWritable
      nil
    rescue SystemCallError
      # It has exited. Its closed stdout says so next.
      @outbox = +"".b
    end

    def write(message)
      @outbox << JSON.generate(message).b << "\n"
    end

    def receive(chunk)
      @received += chunk.bytesize
      raise Stopped, "sent more than #{MAX_OUTPUT_BYTES} bytes of output" if @received > MAX_OUTPUT_BYTES

      @inbox << chunk
      while !@finished && (line = @inbox.slice!(/\A[^\n]*\n/n))
        handle(line)
      end
      raise Stopped, "sent a single message larger than #{MAX_LINE_BYTES} bytes" if @inbox.bytesize > MAX_LINE_BYTES
    end

    def handle(line)
      message = parse(line)
      case message["type"]
      when "log" then log(message)
      when "call" then answer(message)
      when "done"
        accept_result(message["result"])
      when "error" then raise Stopped, tidy(message["error"].to_s)
      else raise Stopped, "sent a line Zimmer could not read as one of its messages: #{line.scrub.strip.truncate(200)}"
      end
    end

    def accept_result(value)
      raise Stopped, "returned a result larger than #{MAX_RESULT_BYTES} bytes" if JSON.generate(value).bytesize > MAX_RESULT_BYTES

      @result = value
      @finished = true
    rescue JSON::GeneratorError, JSON::NestingError
      raise Stopped, "returned a result that cannot be kept as JSON"
    end

    def parse(line)
      message = JSON.parse(line.force_encoding(Encoding::UTF_8).scrub)
      message.is_a?(Hash) ? ScriptRun.storable(message) : {}
    rescue JSON::ParserError
      {}
    end

    def log(message)
      return if @logs.bytesize >= MAX_LOG_BYTES

      level = message["level"].to_s
      @logs << "[#{level}] " if %w[warn error].include?(level)
      @logs << message["text"].to_s << "\n"
      return if @logs.bytesize < MAX_LOG_BYTES

      @logs = @logs.byteslice(0, MAX_LOG_BYTES).scrub("") + "\n… (log cut at #{MAX_LOG_BYTES} bytes)\n"
    end

    def answer(message)
      ref = message["tool"].to_s
      arguments = message["arguments"]
      tool = @script.declared_tool(ref)

      return refuse(message, ref, "the script does not declare the tool #{ref.truncate(200).inspect} in \"tools\"") if tool.nil?
      return refuse(message, ref, "arguments must be an object") unless arguments.is_a?(Hash)
      # Ends the run rather than one call: a script that catches errors in a loop
      # would otherwise carry on.
      raise Stopped, "made more than #{MAX_TOOL_CALLS} tool calls" if @steps.count { |step| step["status"] != "refused" } >= MAX_TOOL_CALLS

      remaining = @deadline - now
      raise Stopped, "timed out after #{@script.timeout_seconds}s" unless remaining.positive?

      result = ToolCall.perform(server: tool.server, tool: tool.tool, arguments: arguments,
                                timeout: [ remaining.ceil, ToolCall::TIMEOUT_SECONDS ].min)
      record(ScriptRun.storable(result.record))
      reply(message["id"], result)
    end

    def reply(id, result)
      write(result.succeeded? ? { "id" => id, "text" => result.text, "data" => result.data } : { "id" => id, "error" => result.error })
      # Before the next call, so answers to many asked at once do not pile up here.
      flush
    rescue JSON::GeneratorError, JSON::NestingError
      # The text parsed as JSON into something that cannot be written back as it.
      write("id" => id, "text" => result.text, "data" => nil)
    end

    # A call Zimmer did not make. It is on the record, and the script gets it as an error.
    def refuse(message, ref, reason)
      raise Stopped, "asked for more than #{MAX_TOOL_CALLS} tool calls Zimmer had to refuse" if @steps.count { |step| step["status"] == "refused" } >= MAX_TOOL_CALLS

      server, tool = ref.truncate(200).split("/", 2)
      record("server" => server.to_s, "tool" => tool.to_s, "status" => "refused", "error" => reason)
      write("id" => message["id"], "error" => reason)
    end

    def record(step)
      if step["arguments"].to_json.bytesize > MAX_RECORDED_ARGUMENT_BYTES
        step = step.merge("arguments" => { "(cut)" => step["arguments"].to_json.truncate(MAX_RECORDED_ARGUMENT_BYTES) })
      end
      @steps << step
      @on_step&.call(@steps)
    end

    # Why a process that sent no result is gone.
    def died
      @process.join(REAP_SECONDS)
      status = @process.value unless @process.alive?
      if @stderr.match?(/out of memory|allocation failed/i)
        return "ran out of memory (the limit is #{Sandbox::HEAP_LIMIT_MB} MB of objects, #{Sandbox::MEMORY_LIMIT_BYTES / 1.megabyte} MB in all)"
      end
      return "ran out of CPU time" if status&.termsig == Signal.list["XCPU"]

      "stopped without finishing#{" (#{status.signaled? ? "signal #{status.termsig}" : "exit #{status.exitstatus}"})" if status}" \
        "#{": #{tidy(@stderr.scrub.strip)}" if @stderr.present?}"
    end

    # A stack trace that names the script and leaves out the harness around it.
    def tidy(text)
      text.gsub(/\e\[[\d;]*m/, "")
        .gsub(%r{blob:null/[0-9a-f-]{36}}, "script.ts")
        .lines.reject { |line| line.include?("data:application/javascript") }.join.strip
    end

    def outcome(error)
      Outcome.new(steps: @steps, logs: @logs.presence, result: @result, error: error)
    end

    # The whole group, whatever state it is in: a script that has answered has nothing
    # left to do.
    def stop_process
      return if @process.nil?

      BoundedSubprocess.terminate_process_group(@process.pid)
      [ @stdin, @stdout, @stderr_io ].each(&:close)
      return if @process.join(REAP_SECONDS)

      Rails.logger.error("[ScriptRuns::CodeRunner] pid #{@process.pid} of script run #{@run_id} is still running after SIGKILL")
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
