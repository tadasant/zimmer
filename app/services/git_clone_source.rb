# frozen_string_literal: true

# Which repository addresses the app will hand to `git clone`.
#
# The clone runs as the app's user, before any session uid exists for it, and the address
# is the caller's. So it may only ever name a repository: never read as a git option, and
# never a transport that runs a program. Where sessions have unix users of their own
# (SessionUid), it may not be a local path either, because the app can read repositories
# the session that asked cannot.
#
# Session refuses a bad address when it is set, and GitCloneService checks again before
# cloning, for rows older than this rule.
module GitCloneSource
  # Transports git may use for a clone the app runs, beside `file` where that is allowed.
  REMOTE_PROTOCOLS = %w[https http ssh git].freeze
  REMOTE_URL = %r{\A(?:#{REMOTE_PROTOCOLS.join("|")})://[^/]}i
  # user@host:path. A leading dash is refused before this is tried.
  SCP_STYLE = %r{\A[A-Za-z0-9._-]+@[A-Za-z0-9][A-Za-z0-9.-]*:[^:]}

  module_function

  # @param address [String]
  # @return [String, nil] why this address is refused, or nil
  def refusal(address)
    address = address.to_s
    return "must not start with a dash" if address.start_with?("-")
    return "must not name a git remote helper" if address.match?(/\A[A-Za-z0-9+.-]+::/)
    return nil if remote?(address) || local_allowed?

    "must be an https or ssh URL, or user@host:path: this deployment isolates sessions, so it clones only remote repositories"
  end

  def remote?(address)
    address.match?(REMOTE_URL) || address.match?(SCP_STYLE)
  end

  # The environment a clone runs with: git itself refuses any other transport, whatever
  # the address or a redirect asks for.
  def env
    { "GIT_ALLOW_PROTOCOL" => [ *REMOTE_PROTOCOLS, *("file" if local_allowed?) ].join(":") }
  end

  def local_allowed? = !SessionUid.enabled?
end
