# frozen_string_literal: true

require "net/http"
require "openssl"

# The GitHub App endpoints GithubAppSessionTokens needs, spoken as the App.
#
#   GET    /repos/{owner}/{repo}/installation           (App JWT)   -> { id, permissions, ... }
#   GET    /orgs/{org}/installation, /users/{user}/installation      -> { id, permissions, ... }
#   POST   /app/installations/{id}/access_tokens        (App JWT)   -> { token, expires_at, ... }
#          body { repositories: [name], permissions: { ... } }
#   DELETE /installation/token                          (the installation token itself)
#
# The App JWT is RS256, signed here with the App's private key, and lives at most
# ten minutes (GitHub's ceiling); it is backdated a minute for clock drift, as
# GitHub's own documentation recommends.
#
# The private key never leaves this object: it is not in `inspect`, not in an error
# message, and not in a log line. Minted tokens are handed back inside Minted, whose
# `inspect` redacts the token. No error carries a request header or a response body;
# GitHub's own `message` field is the most an error says.
class GithubAppClient
  DEFAULT_BASE_URL = "https://api.github.com"
  # A dedicated name, so a generic API-base variable a tool or a test sets can never
  # receive the App's JWT.
  BASE_URL_VARIABLE = "ZIMMER_GITHUB_APP_API_BASE_URL"

  OPEN_TIMEOUT_SECONDS = 5
  READ_TIMEOUT_SECONDS = 15
  JWT_LIFETIME = 9.minutes
  JWT_BACKDATE = 60.seconds

  class Error < StandardError
    attr_reader :status

    def initialize(message, status: nil)
      super(message)
      @status = status
    end

    def not_found? = status == 404
  end

  # The App's installation on an owner. `permissions` is what the owner has accepted,
  # e.g. { "contents" => "write" }: a permission added to the App since is absent until
  # the owner accepts it.
  Installation = Data.define(:id, :permissions)

  # A minted installation token. A plain class rather than a Struct, so nothing
  # (`to_h`, `to_a`, `pp`) prints the token.
  class Minted
    attr_reader :token, :expires_at, :installation_id

    def initialize(token:, expires_at:, installation_id:)
      @token = token
      @expires_at = expires_at
      @installation_id = installation_id
    end

    def inspect = "#<GithubAppClient::Minted installation_id=#{installation_id.inspect} " \
                  "expires_at=#{expires_at.inspect} token=[REDACTED]>"
    alias_method :to_s, :inspect
    alias_method :pretty_inspect, :inspect
  end

  def self.base_url = ENV.fetch(BASE_URL_VARIABLE, "").presence || DEFAULT_BASE_URL

  # @param app_id [String, Integer] the App's numeric id (not its client id)
  # @param private_key_pem [String] the App's PEM private key
  # @raise [Error] when the key is not a parseable RSA key — naming nothing about it
  def initialize(app_id:, private_key_pem:, base_url: self.class.base_url,
                 open_timeout: OPEN_TIMEOUT_SECONDS, read_timeout: READ_TIMEOUT_SECONDS)
    raise ArgumentError, "GitHub App id is blank" if app_id.to_s.strip.empty?
    raise ArgumentError, "GitHub App private key is blank" if private_key_pem.to_s.strip.empty?

    @app_id = app_id.to_s.strip
    @private_key = begin
      OpenSSL::PKey::RSA.new(private_key_pem)
    rescue OpenSSL::PKey::PKeyError, ArgumentError
      raise Error, "the GitHub App private key is not a readable RSA PEM key"
    end
    @base_url = base_url.chomp("/")
    @open_timeout = open_timeout
    @read_timeout = read_timeout
  end

  def inspect = "#<GithubAppClient app_id=#{@app_id.inspect} base_url=#{@base_url.inspect}>"
  alias_method :to_s, :inspect
  alias_method :pretty_inspect, :inspect

  # @return [Installation] the App's installation that covers owner/repo
  # @raise [Error] (not_found?) when the App is not installed there
  def installation_for(repository)
    owner, repo = split_repository(repository)
    installation(request(Net::HTTP::Get, "/repos/#{encode(owner)}/#{encode(repo)}/installation", auth: app_jwt), repository)
  end

  # The App's installation on an owner, for a token that covers every repository the
  # installation does. An owner is an organization or a user, and GitHub answers each
  # on its own path, so the organization is asked first and a 404 asks the user.
  #
  # @return [Installation]
  # @raise [Error] (not_found?) when the App is not installed on the owner
  def installation_for_owner(owner)
    raise ArgumentError, "not a GitHub owner" unless owner.to_s.match?(/\A[A-Za-z0-9][A-Za-z0-9-]{0,38}\z/)

    parsed = begin
      request(Net::HTTP::Get, "/orgs/#{encode(owner)}/installation", auth: app_jwt)
    rescue Error => e
      raise unless e.not_found?

      request(Net::HTTP::Get, "/users/#{encode(owner)}/installation", auth: app_jwt)
    end
    installation(parsed, owner)
  end

  # Mint an installation token.
  #
  # @param installation_id [Integer]
  # @param repositories [Array<String>, nil] repository NAMES (no owner) to narrow the
  #   token to; nil for every repository the installation covers
  # @param permissions [Hash{String => String}] e.g. { "contents" => "write" }; must be
  #   a subset of what the App was granted, or GitHub refuses the whole request
  # @return [Minted]
  def create_installation_token(installation_id:, repositories:, permissions:)
    body = { permissions: permissions }
    body[:repositories] = repositories if repositories
    parsed = request(Net::HTTP::Post, "/app/installations/#{Integer(installation_id)}/access_tokens", auth: app_jwt, body: body)
    token = parsed["token"]
    expires_at = parse_time(parsed["expires_at"])
    raise Error, "GitHub minted an installation token but returned no token or expiry" if token.blank? || expires_at.nil?

    Minted.new(token: token, expires_at: expires_at, installation_id: Integer(installation_id))
  end

  # Revoke an installation token, authenticating as that token. A token GitHub no
  # longer accepts (expired, already revoked) answers 401, which counts as revoked.
  # @return [true]
  def revoke_installation_token(token)
    request(Net::HTTP::Delete, "/installation/token", auth: token)
    true
  rescue Error => e
    return true if e.status == 401

    raise
  end

  private

  def installation(parsed, subject)
    id = parsed["id"]
    raise Error, "GitHub returned no installation id for #{subject}" unless id.is_a?(Integer)

    permissions = parsed["permissions"]
    Installation.new(id: id, permissions: permissions.is_a?(Hash) ? permissions : {})
  end

  def app_jwt(now: Time.now.to_i)
    JWT.encode({ iat: now - JWT_BACKDATE.to_i, exp: now + JWT_LIFETIME.to_i, iss: @app_id }, @private_key, "RS256")
  end

  def split_repository(repository)
    owner, repo = repository.to_s.split("/", 2)
    raise ArgumentError, "not an owner/repo slug" if owner.blank? || repo.blank?

    [ owner, repo ]
  end

  def encode(segment) = URI.encode_www_form_component(segment.to_s)

  def parse_time(value)
    Time.iso8601(value.to_s)
  rescue ArgumentError
    nil
  end

  def request(klass, path, auth:, body: nil)
    uri = URI("#{@base_url}#{path}")
    req = klass.new(uri)
    req["Authorization"] = "Bearer #{auth}"
    req["Accept"] = "application/vnd.github+json"
    req["X-GitHub-Api-Version"] = "2022-11-28"
    req["User-Agent"] = "zimmer-github-app-session-tokens"
    if body
      req["Content-Type"] = "application/json"
      req.body = JSON.generate(body)
    end

    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
      open_timeout: @open_timeout, read_timeout: @read_timeout) { |http| http.request(req) }

    parsed = parse(response.body)
    return parsed if response.is_a?(Net::HTTPSuccess)

    raise Error.new("GitHub answered #{response.code} to #{klass::METHOD} #{redacted_path(path)}: " \
                    "#{error_message(parsed, response)}", status: response.code.to_i)
  rescue Net::OpenTimeout, Net::ReadTimeout => e
    raise Error, "GitHub did not answer in time (#{e.class.name.demodulize})"
  rescue SocketError, SystemCallError, OpenSSL::SSL::SSLError, IOError => e
    raise Error, "Could not reach GitHub: #{e.class.name}"
  rescue Error, ArgumentError
    raise
  rescue StandardError => e
    raise Error, "GitHub request failed: #{e.class.name}"
  end

  # Paths carry no secret, but keep the error short and uniform.
  def redacted_path(path) = path.sub(%r{/installations/\d+/}, "/installations/{id}/")

  def parse(body)
    return {} if body.to_s.empty?

    parsed = JSON.parse(body.to_s)
    parsed.is_a?(Hash) ? parsed : {}
  rescue JSON::ParserError
    {}
  end

  # GitHub's `message` only, never the body: a mint that failed half-way could in
  # principle still carry a `token`.
  def error_message(parsed, response)
    (parsed["message"].presence || response.message.to_s).to_s.truncate(300)
  end
end
