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
  # @param extra_permissions [Hash{Integer => Hash}] installation id => permissions its
  #   owner accepted beyond the ones every session token needs
  def initialize(installations: { "tadasant" => 42 }, ttl: 3600, user_owners: [], extra_permissions: {})
    @extra_permissions = extra_permissions
    @installations = installations
    @user_owners = user_owners.map(&:downcase)
    @ttl = ttl
    @key = OpenSSL::PKey::RSA.new(2048)
    @private_key_pem = @key.to_pem
    # app id => [public key, installations], for every App this stand-in answers as.
    @apps = { APP_ID => [ @key.public_key, @installations ] }
    @calls = []
    @minted = {} # token => { installation_id:, body:, app_id: }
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

  # Register a second App with its own key and its own installations, served from
  # the same base URL (GitHub's API is one host for every App).
  #
  # @return [String] the new App's private key PEM
  def add_app(app_id:, installations:)
    key = OpenSSL::PKey::RSA.new(2048)
    @mutex.synchronize { @apps[app_id.to_s] = [ key.public_key, installations ] }
    key.to_pem
  end

  def client_for(app_id, pem)
    GithubAppClient.new(app_id: app_id, private_key_pem: pem, base_url: base_url, open_timeout: 2, read_timeout: 5)
  end

  # Answer the next request whose method is `method` with `status`.
  def fail_next(method, status, message: "nope", body_extra: {})
    @mutex.synchronize { @failures[method] = [ status, message, body_extra ] }
  end

  # Change what an installation's owner has accepted, as accepting a request on GitHub does.
  def grant(installation_id, permissions)
    @mutex.synchronize { @extra_permissions = @extra_permissions.merge(installation_id => permissions) }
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

  def granted(installation_id)
    GithubAppSessionTokens::SESSION_PERMISSIONS.merge(@extra_permissions.fetch(installation_id, {}))
  end

  def installation_answer(id)
    id ? [ 200, { "id" => id, "permissions" => granted(id) } ] : [ 404, { "message" => "Not Found" } ]
  end

  # GitHub refuses a whole token request that names a permission, or a level of one, the
  # installation does not hold.
  def ungranted?(installation_id, requested)
    held = granted(installation_id)
    requested.to_h.any? { |name, level| held[name] != level && held[name] != "write" }
  end

  def route(method, path, body, auth)
    case [ method, path ]
    in [ "GET", %r{\A/repos/([^/]+)/([^/]+)/installation\z} ]
      app = jwt_app(auth)
      return [ 401, { "message" => "Bad credentials" } ] unless app

      installation_answer(@apps[app][1][Regexp.last_match(1).downcase])
    in [ "GET", %r{\A/(orgs|users)/([^/]+)/installation\z} ]
      app = jwt_app(auth)
      return [ 401, { "message" => "Bad credentials" } ] unless app

      owner = Regexp.last_match(2).downcase
      kind = @user_owners.include?(owner) ? "users" : "orgs"
      id = @apps[app][1][owner] if Regexp.last_match(1) == kind
      installation_answer(id)
    in [ "POST", %r{\A/app/installations/(\d+)/access_tokens\z} ]
      app = jwt_app(auth)
      return [ 401, { "message" => "Bad credentials" } ] unless app

      installation_id = Regexp.last_match(1).to_i
      # An App can mint only for its own installations.
      return [ 404, { "message" => "Not Found" } ] unless @apps[app][1].value?(installation_id)

      parsed = JSON.parse(body)
      if ungranted?(installation_id, parsed["permissions"])
        return [ 422, { "message" => "The permissions requested are not granted to this installation." } ]
      end

      token = "ghs_#{SecureRandom.alphanumeric(36)}"
      @minted[token] = { installation_id: installation_id, body: parsed, app_id: app }
      [ 201, { "token" => token, "expires_at" => (Time.now.utc + @ttl).iso8601 } ]
    in [ "DELETE", "/installation/token" ]
      return [ 401, { "message" => "Bad credentials" } ] unless @minted.key?(auth) && !@revoked.include?(auth)

      @revoked << auth
      [ 204, nil ]
    else
      [ 404, { "message" => "Not Found" } ]
    end
  end

  # The App a JWT was signed by, verified against that App's own key; nil when none.
  def jwt_app(token)
    unverified, = JWT.decode(token, nil, false)
    app = unverified["iss"].to_s
    public_key = @apps.dig(app, 0)
    return nil if public_key.nil?

    payload, header = JWT.decode(token, public_key, true, algorithm: "RS256")
    header["alg"] == "RS256" && payload["exp"] - payload["iat"] <= 600 ? app : nil
  rescue JWT::DecodeError
    nil
  end
end
