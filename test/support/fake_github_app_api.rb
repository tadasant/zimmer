# frozen_string_literal: true

require "socket"
require "json"
require "securerandom"
require "openssl"

# A local stand-in for the GitHub App endpoints GithubAppClient speaks, for tests
# that drive the real client over HTTP. It verifies the App JWT against the public half
# of a key it generates, the way GitHub does.
#
#   api = FakeGithubAppApi.start(installations: { "tadasant" => 42 })
#   client = api.client
#   ...
#   api.stop
class FakeGithubAppApi
  APP_ID = "123456"

  attr_reader :calls, :minted, :revoked, :private_key_pem

  def self.start(**kwargs)
    new(**kwargs).tap(&:start)
  end

  # @param user_owners [Array<String>] owners that are users rather than organizations:
  #   GitHub answers their installation under /users/ only
  def initialize(installations: { "tadasant" => 42 }, ttl: 3600, user_owners: [])
    @installations = installations
    @user_owners = user_owners.map(&:downcase)
    @ttl = ttl
    @key = OpenSSL::PKey::RSA.new(2048)
    @private_key_pem = @key.to_pem
    @calls = []
    @minted = {} # token => { installation_id:, body: }
    @revoked = []
    @failures = {}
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

  def base_url = "http://127.0.0.1:#{@server.addr[1]}"

  def client
    GithubAppClient.new(app_id: APP_ID, private_key_pem: @private_key_pem, base_url: base_url,
                        open_timeout: 2, read_timeout: 5)
  end

  # Answer the next request whose method is `method` with `status`.
  def fail_next(method, status, message: "nope", body_extra: {})
    @mutex.synchronize { @failures[method] = [ status, message, body_extra ] }
  end

  def live_tokens = @mutex.synchronize { @minted.keys - @revoked }

  private

  def serve(socket)
    request_line = socket.gets.to_s
    headers = {}
    while (line = socket.gets) && line != "\r\n"
      name, value = line.split(":", 2)
      headers[name.downcase] = value.to_s.strip
    end
    body = socket.read(headers["content-length"].to_i).to_s
    method, path = request_line.split
    auth = headers["authorization"].to_s.delete_prefix("Bearer ")

    status, payload = @mutex.synchronize do
      @calls << [ method, path, body ]
      failure = @failures.delete(method)
      if failure
        [ failure[0], { "message" => failure[1] }.merge(failure[2]) ]
      else
        route(method, path, body, auth)
      end
    end

    text = payload.nil? ? "" : JSON.generate(payload)
    socket.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{text.bytesize}\r\n" \
                 "Connection: close\r\n\r\n#{text}")
  ensure
    socket.close
  end

  def route(method, path, body, auth)
    case [ method, path ]
    in [ "GET", %r{\A/repos/([^/]+)/([^/]+)/installation\z} ]
      return [ 401, { "message" => "Bad credentials" } ] unless valid_jwt?(auth)

      id = @installations[Regexp.last_match(1).downcase]
      id ? [ 200, { "id" => id } ] : [ 404, { "message" => "Not Found" } ]
    in [ "GET", %r{\A/(orgs|users)/([^/]+)/installation\z} ]
      return [ 401, { "message" => "Bad credentials" } ] unless valid_jwt?(auth)

      owner = Regexp.last_match(2).downcase
      kind = @user_owners.include?(owner) ? "users" : "orgs"
      id = @installations[owner] if Regexp.last_match(1) == kind
      id ? [ 200, { "id" => id } ] : [ 404, { "message" => "Not Found" } ]
    in [ "POST", %r{\A/app/installations/(\d+)/access_tokens\z} ]
      return [ 401, { "message" => "Bad credentials" } ] unless valid_jwt?(auth)

      token = "ghs_#{SecureRandom.alphanumeric(36)}"
      @minted[token] = { installation_id: Regexp.last_match(1).to_i, body: JSON.parse(body) }
      [ 201, { "token" => token, "expires_at" => (Time.now.utc + @ttl).iso8601 } ]
    in [ "DELETE", "/installation/token" ]
      return [ 401, { "message" => "Bad credentials" } ] unless @minted.key?(auth) && !@revoked.include?(auth)

      @revoked << auth
      [ 204, nil ]
    else
      [ 404, { "message" => "Not Found" } ]
    end
  end

  def valid_jwt?(token)
    payload, header = JWT.decode(token, @key.public_key, true, algorithm: "RS256")
    header["alg"] == "RS256" && payload["iss"] == APP_ID && payload["exp"] - payload["iat"] <= 600
  rescue JWT::DecodeError
    false
  end
end
