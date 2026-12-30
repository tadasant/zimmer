# frozen_string_literal: true

require "socket"

# The slice of Slack's Web API that reading a message back and sending the operator a DM use, over
# HTTP, answering from a list of messages.
class FakeSlackApi
  attr_reader :messages, :calls
  attr_accessor :down

  def initialize
    @messages = {}
    @calls = []
    @withheld = {}
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new { loop { serve(@server.accept) } rescue IOError }
  end

  def url = "http://127.0.0.1:#{@server.addr[1]}/api/"

  def stop
    @server.close
    @thread.join(2)
  end

  def post(channel, ts, **fields)
    (@messages[channel] ||= []) << { "type" => "message", "ts" => ts }.merge(fields.stringify_keys)
  end

  # Do not return the message +ts+ the next +times+ it is asked for; answer +error+ instead, if given.
  def withhold(ts, times:, error: nil)
    @withheld[ts] = [ times, error ]
  end

  private

  def withheld?(ts)
    left, error = @withheld[ts]
    return false if left.to_i.zero?

    @withheld[ts] = [ left - 1, error ]
    true
  end

  def serve(socket)
    request = socket.gets.to_s
    length = 0
    while (line = socket.gets) && line != "\r\n"
      length = line.split(":", 2).last.to_i if line.downcase.start_with?("content-length:")
    end
    params = URI.decode_www_form(socket.read(length).to_s).to_h
    method = request[%r{/api/([\w.]+)}, 1]
    @calls << [ method, params ]
    body = JSON.generate(answer(method, params))
    socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
  ensure
    socket.close
  end

  def answer(method, params)
    return { ok: false, error: "channel_not_found" } if down

    in_channel = @messages.fetch(params["channel"], [])
    asked = params["latest"]
    if method.start_with?("conversations.") && withheld?(asked)
      error = @withheld[asked].last
      return { ok: false, error: error } if error

      in_channel = in_channel.reject { |m| m["ts"] == asked }
    end
    case method
    when "auth.test" then { ok: true, user_id: "UBOT", bot_id: "BBOT" }
    when "conversations.history"
      top = in_channel.select { |m| m["thread_ts"].nil? || m["thread_ts"] == m["ts"] }
      { ok: true, messages: top.select { |m| m["ts"].between?(params["oldest"], params["latest"]) }.first(params["limit"].to_i) }
    when "conversations.replies"
      thread = in_channel.select { |m| m["ts"] == params["ts"] || m["thread_ts"] == params["ts"] }
      { ok: true, messages: thread.select { |m| m["ts"] == params["ts"] || m["ts"].between?(params["oldest"], params["latest"]) } }
    when "conversations.open" then { ok: true, channel: { id: "D0DM" } }
    when "chat.postMessage"
      ts = format("1792990000.%06d", @calls.size)
      # Slack makes a block of plain text itself, and names it.
      blocks = [ { "type" => "rich_text", "block_id" => "sent", "elements" => [ { "type" => "text", "text" => params["text"] } ] } ]
      post(params["channel"], ts, user: "UBOT", bot_id: "BBOT", text: params["text"], blocks: blocks, **params.slice("thread_ts").symbolize_keys)
      { ok: true, channel: params["channel"], ts: ts, message: @messages[params["channel"]].last }
    when "reactions.add" then { ok: true }
    when "chat.getPermalink" then { ok: true, permalink: "https://example.slack.com/real/#{params['message_ts']}" }
    when "conversations.info" then { ok: true, channel: { id: params["channel"], name: "general" } }
    else { ok: false, error: "unknown_method" }
    end
  end
end
