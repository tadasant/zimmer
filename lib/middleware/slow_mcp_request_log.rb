# frozen_string_literal: true

# One WARN line for each /mcp request slower than THRESHOLD_MS, split by where the time went.
#
# An agent makes many of these calls for every message a person is waiting on, and a stall
# outside a query leaves no other trace: config/initializers/database_instrumentation.rb sees
# only statements, and opening a database connection is not one.
#
#   body_wait          reading the request body, which Puma does before calling the app
#   before_controller  middleware and routing
#   connection         getting a live database connection (McpController)
#   db                 time inside queries, including the few that set up a new connection
#
# The total includes body_wait. Nothing here sees the time a request spent queued for one of
# Puma's threads, so a client that waited much longer than the total was waiting for a thread.
# `sync=true` marks a call that holds the line open on purpose.
class SlowMcpRequestLog
  THRESHOLD_MS = 1000
  MAX_NAME_CHARS = 80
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
    body_wait = env["puma.request_body_wait"].to_f
    total = self.class.now - started + body_wait
    return if total < THRESHOLD_MS

    params = env["action_dispatch.request.request_parameters"] || {}
    call = params["params"].is_a?(Hash) ? params["params"] : {}
    sync = call["arguments"].is_a?(Hash) && call["arguments"]["sync"].to_s == "true"
    entered = env[CONTROLLER_KEY]
    Rails.logger.warn(
      "[SlowMcpRequest] #{total.round}ms method=#{name(params["method"])} tool=#{name(call["name"])} sync=#{sync} " \
      "before_controller=#{ms(entered && entered - started)} " \
      "connection=#{ms(env[CONNECTION_KEY])} db=#{db_ms.round}ms queries=#{queries} " \
      "body_wait=#{body_wait.round}ms request_id=#{env["action_dispatch.request_id"]}"
    )
  rescue StandardError => e
    Rails.logger.warn("[SlowMcpRequest] could not describe a slow request: #{e.class}")
  end

  def ms(value) = value ? "#{value.round}ms" : "n/a"

  # From the request body, so bounded, and quoted so it cannot forge a field or a line.
  def name(value) = value.to_s.truncate(MAX_NAME_CHARS).inspect
end
