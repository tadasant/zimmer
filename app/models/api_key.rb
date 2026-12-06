# frozen_string_literal: true

require "digest"

# A credential for the REST API and the native MCP endpoint (tadasant/zimmer#46).
#
# Zimmer is a single circle of trust, so an `api` key grants the whole API — there
# are no per-resource scopes. What a row adds is identity: a **name** the request
# log can print, a **`last_used_at`** that says whether anything still holds it,
# and a **`revoked_at`** that turns it off on the very next request, no restart.
#
# The one exception to "the whole API" is `grant` (tadasant/zimmer#175). An `api`
# key opens everything; a `quick_router` key opens exactly one endpoint,
# `POST /api/v1/quick_router`, which creates a Quick Router session and returns
# its id and URL. That is the credential the browser extension holds, and it is
# narrow because of where it lives: a browser profile on a machine that browses
# the open web. The narrowing is enforced here, in `authenticate`, by requiring
# the caller to name the grant it will honour — so a `quick_router` key presented
# to `/api/v1/sessions` or `/mcp` is refused the same way a revoked key is.
#
# The third grant is `external_app` — a Zimmer plugin's key. It opens
# `POST /mcp/external_app` and `/api/v1/external_app/...`, which reach only the
# triggers on its app's allowlist; see ExternalApp. Such a key always belongs to
# an ExternalApp (`external_app_id`), and only such a key does — the model and a
# check constraint both say so. It is minted from the app's settings page or
# `action_external_app`, never from the API keys form, which has no app to give it.
#
# The fourth is `browser_interactive` — the browser extension's interactive mode.
# It opens the Quick Router ingest too, and `/api/v1/browser_sessions`, where it
# reaches only the sessions it started there (BrowserLink#api_key): it can read
# their conversation, send them follow-ups, and relay their page-tool calls. It
# is a separate grant, and not a wider `quick_router`, so that a key minted to
# be write-only stays write-only.
#
# Every read of that column goes through `effective_grant`, which answers `api`
# when the table does not have the column at all. Code that hard-requires a column its own
# deploy adds is code that breaks whenever the migration has not run yet, and on
# 2026-09-11 that took down every authenticated request in production: a
# duplicate migration version stopped `db:migrate` from applying anything, the
# containers served the new code regardless, and reading `api_key.grant` raised
# on a table that had no such column (#1156, #1163). A row with no `grant`
# predates the column, so it predates the only grant that is not `api` —
# answering `api` for it is not a fallback, it is what that row has always meant.
#
# Keys come from two places, recorded in `source`:
#
# - **`env`** — an entry in `ENV["API_KEYS"]`. Every client that exists today holds
#   one of these, including every agent session (the self-session MCP server is
#   handed the first entry), so they keep working exactly as before. The first
#   time an entry authenticates it gets a row, named after its fingerprint, and
#   from then on it can be named in the logs and revoked like any other key. An
#   `env` row authenticates only while its key is still in `API_KEYS`: taking a
#   key out of the variable and redeploying retires it, the way it always did.
# - **`minted`** — created on the API keys settings page. The key exists only in
#   the response that created it; this table holds its SHA-256 digest.
#
# **No key is ever stored or logged.** A row holds the digest, and the one thing
# derived from it that is ever displayed is an 8-character fingerprint of that
# digest — enough to tell keys apart, and the same prefix
# `printf %s "$KEY" | sha256sum` prints, so an operator can match a key they hold
# to its row.
#
# Nothing here is cached beyond the row itself: every request re-reads
# `API_KEYS` and re-finds the row, which is what makes a revoke take effect
# immediately in every Puma worker.
class ApiKey < ApplicationRecord
  ENV_VAR = "API_KEYS"

  ENV_SOURCE = "env"
  MINTED_SOURCE = "minted"
  SOURCES = [ ENV_SOURCE, MINTED_SOURCE ].freeze

  # Names beginning with this are the ones `env` rows are registered under, so an
  # operator cannot mint a key that reads like one of them in a log line.
  ENV_NAME_PREFIX = "API_KEYS "

  # Minted keys are recognisably Zimmer's in a secret scanner or a pasted log.
  MINTED_PREFIX = "zmr_"

  # What a key opens. `api` is the whole REST API and the MCP endpoint — every
  # `API_KEYS` entry is this, and so is a minted key unless the operator chose
  # otherwise. `quick_router` is `POST /api/v1/quick_router` and nothing else.
  # `external_app` is a Zimmer plugin's allowlisted-trigger surface (ExternalApp).
  API_GRANT = "api"
  QUICK_ROUTER_GRANT = "quick_router"
  EXTERNAL_APP_GRANT = "external_app"
  # The browser extension's interactive mode: the Quick Router ingest, plus
  # /api/v1/browser_sessions for the sessions this key started there.
  BROWSER_INTERACTIVE_GRANT = "browser_interactive"
  GRANTS = [ API_GRANT, QUICK_ROUTER_GRANT, EXTERNAL_APP_GRANT, BROWSER_INTERACTIVE_GRANT ].freeze
  # The grants the API keys form offers. A plugin key needs an app to belong to,
  # so it is minted from that app instead.
  FORM_GRANTS = [ API_GRANT, QUICK_ROUTER_GRANT, BROWSER_INTERACTIVE_GRANT ].freeze

  FINGERPRINT_LENGTH = 8

  # `last_used_at` is written at most once per key per this interval. A busy
  # session calls /mcp several times a minute, and a write per call would be
  # write amplification for a field whose question is "days or minutes?".
  LAST_USED_RESOLUTION = 1.minute

  # Why a request was refused, for the log line — never shown to the caller, who
  # gets the same 401 for all of them.
  #   missing      no key on the request
  #   unknown      a key no row and no API_KEYS entry matches
  #   revoked      a row that has been revoked
  #   retired      an `env` row whose key is no longer in API_KEYS
  #   wrong_grant  a valid key presented to a surface its grant does not open
  Authentication = Data.define(:api_key, :refusal) do
    def authenticated? = refusal.nil?
  end

  validates :name, presence: true, length: { maximum: 100 },
    uniqueness: { case_sensitive: false },
    # The name goes into log lines and a confirm dialog: no newlines, no bidi
    # overrides, nothing that renders as something other than what it is.
    format: { without: /[\p{Cc}\p{Cf}]/, message: "can't contain control or formatting characters" }
  belongs_to :external_app, optional: true

  validates :token_digest, presence: true, uniqueness: true
  validates :source, inclusion: { in: SOURCES }
  validates :grant, inclusion: { in: GRANTS }, if: :grant_column?
  # An `API_KEYS` entry is in every agent session's environment, so it can never
  # be the browser extension's credential; only a minted key can be narrowed.
  validates :grant, inclusion: { in: [ API_GRANT ], message: "must be #{API_GRANT} for an #{ENV_VAR} entry" },
    if: -> { grant_column? && env? }
  validate :name_not_reserved, if: :minted?
  validate :external_app_matches_grant, if: -> { grant_column? && external_app_column? }

  scope :listed, -> { order(Arel.sql("revoked_at IS NOT NULL"), created_at: :desc) }

  class << self
    # The whole authentication decision for one presented key.
    #
    # `grant` is the surface doing the asking, and it is an exact match: an `api`
    # key does not open the Quick Router endpoint and a `quick_router` key does
    # not open the API. The default is the whole API, so the REST and MCP
    # controllers name nothing and refuse the narrow key without knowing it exists.
    # A surface that honours more than one grant names each of them: the Quick
    # Router ingest takes a `quick_router` key and a `browser_interactive` one.
    #
    # @param presented [String, nil] the key off the request
    # @param grant [String, Array<String>] the grant, or grants, this surface honours
    # @return [Authentication]
    def authenticate(presented, grant: API_GRANT)
      return refuse(:missing) if presented.blank?

      in_env = env_keys.any? { |key| ActiveSupport::SecurityUtils.secure_compare(key, presented) }
      digest = digest(presented)

      api_key = find_by(token_digest: digest)
      api_key ||= register_env_key(digest) if in_env

      return refuse(:unknown) if api_key.nil?
      return refuse(:revoked, api_key) if api_key.revoked?
      return refuse(:retired, api_key) if api_key.env? && !in_env
      return refuse(:wrong_grant, api_key) unless Array(grant).include?(api_key.effective_grant)

      api_key.record_use!
      Authentication.new(api_key: api_key, refusal: nil)
    end

    # Create a key and return it with the only copy of its secret there will ever be.
    #
    # @return [Array(ApiKey, String)]
    def mint!(name:, grant: API_GRANT, external_app: nil)
      token = "#{MINTED_PREFIX}#{SecureRandom.hex(32)}"
      attributes = { name: name.to_s.strip, source: MINTED_SOURCE, token_digest: digest(token) }
      if external_app
        # Same reasoning as the grant below: no column, nowhere to record whose key it is.
        raise ActiveRecord::ActiveRecordError, "api_keys.external_app_id does not exist yet, so a plugin key cannot be minted" unless column_names.include?("external_app_id")

        attributes[:external_app] = external_app
      end

      # A database that has the column records the choice. One that does not can
      # still mint the key every key was before the column existed; a narrow one
      # has nowhere to be stored, and saying so is better than handing back a key
      # that silently opens everything.
      if column_names.include?("grant")
        attributes[:grant] = grant
      elsif grant != API_GRANT
        raise ActiveRecord::ActiveRecordError, "api_keys.grant does not exist yet, so a #{grant} key cannot be minted"
      end

      [ create!(**attributes), token ]
    end

    # Give every `API_KEYS` entry a row, so the settings page lists keys that have
    # not authenticated since this table existed. Idempotent; the auth path does the
    # same thing lazily, one key at a time.
    def register_env_keys
      env_keys.each do |key|
        digest = digest(key)
        register_env_key(digest) unless exists?(token_digest: digest)
      end
    end

    # Read on every call, never memoized: a process-lifetime copy is how a key
    # outlives its removal.
    def env_keys
      ENV.fetch(ENV_VAR, "").split(",").map(&:strip).reject(&:empty?)
    end

    def digest(key)
      Digest::SHA256.hexdigest(key.to_s)
    end

    private

    def refuse(reason, api_key = nil)
      Authentication.new(api_key: api_key, refusal: reason)
    end

    # The row for an `API_KEYS` entry that has none yet.
    #
    # This must never be the reason a key that authenticated yesterday is refused
    # today. Several workers registering one key at once is the normal case on the
    # first deploy — every session calls /mcp — and the loser's `create!` fails its
    # uniqueness validation or the unique index, so it re-reads the winner's row. A
    # name some other row already holds (only another entry sharing the 8-character
    # fingerprint can) gets the full digest instead. Anything else authenticates the
    # key as an unsaved row with the same name, which is exactly what `API_KEYS` did
    # before this table existed.
    def register_env_key(digest)
      name = "#{ENV_NAME_PREFIX}#{digest[0, FINGERPRINT_LENGTH]}"
      [ name, "#{ENV_NAME_PREFIX}#{digest}" ].each do |candidate|
        return transaction(requires_new: true) { create!(name: candidate, source: ENV_SOURCE, token_digest: digest) }
      rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
        existing = find_by(token_digest: digest)
        return existing if existing
      end
      raise ActiveRecord::RecordNotSaved, "no free name for API_KEYS entry #{name}"
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn(
        "[api_key] could not record a row for API_KEYS entry #{name}; authenticating it without one: " \
        "#{e.class}: #{e.message.truncate(200)}"
      )
      new(name: name, source: ENV_SOURCE, token_digest: digest)
    end
  end

  def env? = source == ENV_SOURCE
  def minted? = source == MINTED_SOURCE
  def revoked? = revoked_at.present?
  def quick_router? = effective_grant == QUICK_ROUTER_GRANT
  def external_app? = effective_grant == EXTERNAL_APP_GRANT
  def browser_interactive? = effective_grant == BROWSER_INTERACTIVE_GRANT

  # What this key opens — `api` on a database whose `grant` column has not been
  # added yet. Every read of the attribute goes through here, the dashboard's
  # included; see the class comment.
  def effective_grant
    grant_column? ? self[:grant] : API_GRANT
  end

  # The Zimmer plugin this key belongs to, or nil — including on a database whose
  # `external_app_id` column has not been added yet. The dashboard reads this.
  def effective_external_app_id
    external_app_column? ? self[:external_app_id] : nil
  end

  # The first characters of the key's SHA-256 — what the settings page shows.
  def fingerprint
    token_digest.to_s[0, FINGERPRINT_LENGTH]
  end

  # An `env` row whose key has been taken out of `API_KEYS`. It authenticates
  # nothing, and stays listed so the logs' name for it still resolves.
  def retired?
    env? && self.class.env_keys.none? { |key| ActiveSupport::SecurityUtils.secure_compare(self.class.digest(key), token_digest) }
  end

  # The key this deployment hands its own agent sessions for their Zimmer MCP
  # servers. Revoking it disconnects every session from Zimmer at once, so the
  # settings page says so before it lets anyone try.
  def self_session_key?(self_session_digest)
    self_session_digest.present? && ActiveSupport::SecurityUtils.secure_compare(self_session_digest, token_digest)
  end

  def revoke!
    update!(revoked_at: Time.current) unless revoked?
  end

  def restore!
    update!(revoked_at: nil) if revoked?
  end

  # Stamp `last_used_at`, at most once per LAST_USED_RESOLUTION.
  #
  # One conditional UPDATE, so concurrent requests on one key never queue on a row
  # lock and `updated_at` keeps meaning "an operator changed this row". A failure
  # is logged and swallowed: bookkeeping must not fail the request it describes.
  def record_use!(now: Time.current)
    return if new_record?
    return if last_used_at && last_used_at > now - LAST_USED_RESOLUTION

    stamped = self.class.where(id: id)
      .where("last_used_at IS NULL OR last_used_at <= ?", now - LAST_USED_RESOLUTION)
      .update_all(last_used_at: now)
    self.last_used_at = now if stamped.positive?
  rescue ActiveRecord::ActiveRecordError => e
    Rails.logger.warn("[api_key] could not stamp last_used_at on #{name.inspect} (id=#{id}): #{e.class}: #{e.message.truncate(200)}")
  end

  private

  # Whether the table has the column at all — the class-level shape, which is
  # what `mint!` asks too. Deliberately not `has_attribute?`: that is also false
  # for a row loaded through a projection that left `grant` out, and answering
  # `api` for a narrow key someone selected without that column would widen it
  # to the whole API. Nothing selects partially from this table today, and this
  # keeps that from becoming a way in.
  def grant_column? = self.class.column_names.include?("grant")

  def external_app_column? = self.class.column_names.include?("external_app_id")

  # A plugin key belongs to exactly one app, and only a plugin key belongs to one.
  # The check constraint `api_keys_external_app_grant_has_app` says the same thing
  # to the database. Only reached when both columns exist: registering an
  # `API_KEYS` entry runs these validations on every first authentication, and
  # reading a column the table does not have would refuse a valid key.
  def external_app_matches_grant
    if external_app?
      errors.add(:external_app, "must be set for an #{EXTERNAL_APP_GRANT} key") if external_app_id.nil? && external_app.nil?
    elsif external_app_id.present? || external_app.present?
      errors.add(:external_app, "can only be set on an #{EXTERNAL_APP_GRANT} key")
    end
  end

  # Case-insensitive, like the unique index on `lower(name)`.
  def name_not_reserved
    return unless name.to_s.downcase.start_with?(ENV_NAME_PREFIX.strip.downcase)

    errors.add(:name, "can't start with \"#{ENV_NAME_PREFIX.strip}\" — that prefix names keys registered from the API_KEYS variable")
  end
end
