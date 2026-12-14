# frozen_string_literal: true

require "socket"

# An MCP server that publishes events through the MCP Events extension's poll mode (SEP-3415), for
# tests, reached over real HTTP through McpEvents::Client.
#
# It answers the way strad's gateway answers for its Slack mount: the extension declared under
# `capabilities.extensions` in `initialize`, one event type `slack-zimmer__message_posted` under the
# gateway's slug prefix, `eventId`s of the form `slack:<channel>:<ts>`, and an opaque cursor over a
# buffer. A null cursor means "from now": no events, and the cursor at the buffer's end.
#
#   server = FakeEventsMcpServer.start
#   server.publish(channel_id: "C0123", ts: "1793000000.000100", text: "<@UBOT> hi", mentions_bot: true)
#   server.url  # => http://127.0.0.1:<port>/mcp?servers=slack-zimmer
#   server.stop
class FakeEventsMcpServer
  SLUG = "slack-zimmer"
  EVENT_NAME = "#{SLUG}__message_posted".freeze

  Call = Data.define(:method, :params, :headers)

  attr_reader :calls
  # A JSON-RPC error to answer every events/* call with, e.g. [-32024, "Forbidden"].
  attr_accessor :refuse
  # Whether `initialize` declares the extension.
  attr_accessor :declares_events
  # nextPollMs on every poll answer.
  attr_accessor :next_poll_ms
  # The oldest seq still held; a cursor before it is answered with truncated: true.
  attr_accessor :retention_floor
  # The most events one poll answer carries, whatever maxEvents asks for — so a test can make
  # the poller follow hasMore.
  attr_accessor :page_size
  # The delivery modes `events/list` advertises; add "webhook" to exercise webhook mode.
  attr_accessor :delivery
  # The optional `title` on the event type `events/list` describes; nil sends none, as a server
  # built before the spec added it does.
  attr_accessor :descriptor_title
  # A JSON-RPC error to answer events/subscribe with, e.g. [-32027, "CallbackEndpointError", {"reason" => "challenge_failed"}].
  attr_accessor :refuse_subscribe
  # deliveryStatus on every subscribe answer.
  attr_accessor :delivery_status
  # Called with the params of each events/subscribe before it is answered — where a test plays the
  # server's verification POST.
  attr_accessor :on_subscribe
  # Whether events/subscribe answers truncated: true.
  attr_accessor :subscribe_truncated
  # Live webhook subscriptions, url => params of the subscribe that made it.
  attr_reader :subscriptions

  def self.start
    new.tap(&:start)
  end

  def initialize
    @events = []
    @calls = []
    @refuse = nil
    @declares_events = true
    @next_poll_ms = nil
    @retention_floor = 0
    @delivery = [ "poll" ]
    @subscriptions = {}
    @mutex = Mutex.new
  end

  def start
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new { loop { serve(@server.accept) } rescue IOError }
    self
  end

  def stop
    @server&.close
    @thread&.join(2)
  end

  def url
    "http://127.0.0.1:#{@server.addr[1]}/mcp?servers=#{SLUG}"
  end

  def publish(channel_id:, ts:, text: "hello", user_id: "U0AAAAAAA", thread_ts: nil, is_dm: false, mentions_bot: false)
    @mutex.synchronize do
      @events << {
        "eventId" => "slack:#{channel_id}:#{ts}",
        "name" => EVENT_NAME,
        "timestamp" => Time.current.iso8601,
        "data" => {
          "channel_id" => channel_id, "channel_type" => is_dm ? "im" : "channel", "ts" => ts,
          "thread_ts" => thread_ts, "user_id" => user_id, "is_dm" => is_dm, "mentions_bot" => mentions_bot,
          "permalink" => "https://example.slack.com/archives/#{channel_id}/p#{ts.delete('.')}", "text" => text
        }.compact
      }
    end
  end

  def polls
    @mutex.synchronize { @calls.select { |call| call.method == "events/poll" } }
  end

  def calls_to(method)
    @mutex.synchronize { @calls.select { |call| call.method == method } }
  end

  # The most recently published event, as a webhook would POST it.
  def last_event
    @mutex.synchronize { @events.last.merge("cursor" => "seq:#{@events.size}") }
  end

  private

  def serve(socket)
    request_line = socket.gets.to_s
    headers = {}
    while (line = socket.gets) && line != "\r\n"
      name, value = line.split(":", 2)
      headers[name.downcase] = value.to_s.strip
    end
    body = socket.read(headers["content-length"].to_i)
    status, payload = request_line.start_with?("POST") ? dispatch(JSON.parse(body), headers) : [ 405, nil ]

    text = payload ? JSON.generate(payload) : ""
    reason = { 200 => "OK", 202 => "Accepted", 405 => "Method Not Allowed" }.fetch(status)
    socket.write("HTTP/1.1 #{status} #{reason}\r\nContent-Type: application/json\r\nContent-Length: #{text.bytesize}\r\nConnection: close\r\n\r\n#{text}")
  ensure
    socket.close
  end

  def dispatch(message, headers)
    return [ 202, nil ] unless message.key?("id")

    @mutex.synchronize { @calls << Call.new(method: message["method"], params: message["params"], headers: headers) }
    params = message["params"] || {}
    if refuse && message["method"].to_s.start_with?("events/")
      return [ 200, { "jsonrpc" => "2.0", "id" => message["id"], "error" => { "code" => refuse[0], "message" => refuse[1] } } ]
    end
    if refuse_subscribe && message["method"] == "events/subscribe"
      error = { "code" => refuse_subscribe[0], "message" => refuse_subscribe[1], "data" => refuse_subscribe[2] }.compact
      return [ 200, { "jsonrpc" => "2.0", "id" => message["id"], "error" => error } ]
    end

    result = case message["method"]
    when "initialize"
      capabilities = { "tools" => {} }
      capabilities["extensions"] = { McpEvents::EXTENSION_ID => {} } if declares_events
      { "protocolVersion" => "2025-06-18", "capabilities" => capabilities, "serverInfo" => { "name" => "fake-events", "version" => "0" } }
    when "events/list"
      { "events" => [ descriptor ] }
    when "events/poll"
      poll(params)
    when "events/subscribe"
      on_subscribe&.call(params)
      subscribe(params)
    when "events/unsubscribe"
      url = params.dig("delivery", "url")
      unless @mutex.synchronize { @subscriptions.delete(url) }
        return [ 200, { "jsonrpc" => "2.0", "id" => message["id"], "error" => { "code" => -32023, "message" => "NotFound" } } ]
      end

      {}
    end
    [ 200, { "jsonrpc" => "2.0", "id" => message["id"], "result" => result } ]
  end

  def descriptor
    {
      "name" => EVENT_NAME,
      "title" => descriptor_title,
      "description" => "A message was posted in a conversation the bot is in.",
      "delivery" => delivery,
      "inputSchema" => { "type" => "object", "properties" => { "addressed_to_bot" => { "type" => "boolean" } } },
      "payloadSchema" => { "type" => "object", "properties" => { "channel_id" => { "type" => "string" }, "text" => { "type" => "string" } } }
    }.compact
  end

  def subscribe(params)
    @mutex.synchronize do
      @subscriptions[params.dig("delivery", "url")] = params
      ttl = params["ttlMs"] || 3_600_000
      { "id" => "sub_#{Digest::SHA256.hexdigest(params.dig('delivery', 'url').to_s)[0, 16]}",
        "refreshBefore" => (Time.current + (ttl / 1000.0)).utc.iso8601, "cursor" => "seq:#{@events.size}",
        "truncated" => subscribe_truncated == true, "deliveryStatus" => delivery_status }.compact
    end
  end

  def poll(params)
    @mutex.synchronize do
      head = @events.size
      cursor = params["cursor"]
      return { "events" => [], "cursor" => "seq:#{head}", "truncated" => false, "hasMore" => false, "nextPollMs" => next_poll_ms }.compact if cursor.nil?

      from = cursor.to_s.delete_prefix("seq:").to_i
      truncated = from < retention_floor
      from = retention_floor if truncated
      max = [ (params["maxEvents"] || 50).to_i, page_size || 1_000 ].min
      window = @events[from, max] || []
      addressed = params.dig("arguments", "addressed_to_bot") == true
      matching = window.select { |event| !addressed || event["data"]["mentions_bot"] || event["data"]["is_dm"] }
      next_from = from + window.size
      { "events" => matching, "cursor" => "seq:#{next_from}", "truncated" => truncated,
        "hasMore" => next_from < head, "nextPollMs" => next_poll_ms }.compact
    end
  end
end
