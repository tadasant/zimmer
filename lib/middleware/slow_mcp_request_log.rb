# frozen_string_literal: true

# One WARN line for each /mcp request slower than THRESHOLD_MS, split by where the time went.
#
# An agent makes many of these calls for every message a person is waiting on, and a stall
# outside a query leaves no other trace: config/initializers/database_instrumentation.rb sees
# only statements, and opening a database connection is not one.
#
#   before_controller  middleware and routing
#   connection         getting a live database connection (McpController)
#   db                 time inside queries
#   body_wait          reading the request body from the client
class SlowMcpRequestLog
  THRESHOLD_MS = 1000
  CONTROLLER_KEY = "zimmer.mcp.controller_started_at"
  CONNECTION_KEY = "zimmer.mcp.connection_ms"

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond)

  def initialize(app)
    @app = app
  end

  def call(env)
    return @app.call(env) unless env["PATH_INFO"] == "/mcp"

    started = self.class.now
    db_ms = 0.0
    queries = 0
    thread = Thread.current
    count = lambda do |_name, start, finish, _id, _payload|
      next unless Thread.current.equal?(thread)

      db_ms += (finish - start) * 1000
      queries += 1
    end

    begin
      ActiveSupport::Notifications.subscribed(count, "sql.active_record") { @app.call(env) }
    ensure
      report(env, started, db_ms, queries)
    end
  end

  private

  def report(env, started, db_ms, queries)
    total = self.class.now - started
    return if total < THRESHOLD_MS

    params = env["action_dispatch.request.request_parameters"] || {}
    tool = params.dig("params", "name") if params["params"].is_a?(Hash)
    entered = env[CONTROLLER_KEY]
    Rails.logger.warn(
      "[SlowMcpRequest] #{total.round}ms method=#{params["method"].inspect} tool=#{tool.inspect} " \
      "before_controller=#{entered ? (entered - started).round : "n/a"}ms " \
      "connection=#{env[CONNECTION_KEY]&.round || "n/a"}ms db=#{db_ms.round}ms queries=#{queries} " \
      "body_wait=#{env["puma.request_body_wait"].to_i}ms"
    )
  rescue StandardError => e
    Rails.logger.warn("[SlowMcpRequest] could not describe a slow request: #{e.class}")
  end
end
