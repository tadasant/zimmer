# frozen_string_literal: true

# Resolves an MCP config's secrets to placeholders instead of values, for
# SecretsOutsideClone. It collects the values (#values, name → value) for the
# runtime's process environment, and the config written into the clone holds only
# `${ZIMMER_MCP_*}` names.
#
# Two passes, both run by RuntimeConfigPostProcessor:
#
# 1. **#resolve_entry! / #resolve_hash_values!**, in place of SecretsInterpolator's.
#    Every `${VAR}` / `${VAR:-default}` the catalog wrote is resolved from the same
#    sources a prepare with the switch off draws on, in the same order:
#    SecretsLoader (what `air prepare`'s secrets transform reads), then the
#    agent-surface interpolator chain. A value found becomes
#    `${ZIMMER_MCP_<VAR>}`. A default is written as it is, since defaults are not
#    secrets. A variable nobody holds raises the interpolator's own
#    MissingVariableError, so the session fails exactly as it would with the switch off.
# 2. **The runtime's externalize step**, just before the config is written. It
#    catches what Zimmer itself injected as a literal: the self-session API key, a
#    browser-link token, a brokered bearer token, anything that lands in a header
#    or an obviously secret env variable. #placeholder_for and #hide_known_values
#    are its tools.
#
# Placeholders get a namespace of their own because Claude Code reads some names
# as empty in a remote server's `url` and `headers` (its own API keys,
# `NPM_TOKEN`, `HTTPS_PROXY`, and more), whatever the environment holds.
class McpSecretPlaceholders
  PREFIX = "ZIMMER_MCP_"
  TOKEN_PATTERN = SecretsInterpolator::ENV_VAR_PATTERN
  OWN_PLACEHOLDER_PATTERN = /\$\{(#{PREFIX}[A-Z0-9_]+)\}/

  # A known value shorter than this is not searched for inside other strings: a
  # short value would match by accident, and short values are not credentials.
  MIN_MATCH_LENGTH = 8

  # Headers Zimmer writes that carry no credential, left literal.
  NON_SECRET_HEADERS = [ RuntimeConfigPostProcessor::ELICITATION_URL_HEADER ].map(&:downcase).freeze

  # An env variable whose name says it holds a credential is externalized even
  # when its value matches nothing Zimmer knows.
  SECRET_ENV_NAME_PATTERN = /TOKEN|SECRET|PASSWORD|PASSWD|API_?KEY|PRIVATE_?KEY|CREDENTIAL|AUTH/i

  # @return [Hash{String=>String}] placeholder name → value, for the process env
  attr_reader :values

  # @param interpolator [SecretsInterpolator] the agent-surface interpolator
  # @param previous [Hash{String=>String}] the values behind the placeholders
  #   already in the config, from an earlier prepare (and a fork's parent)
  # @param store [Hash{String=>String}] SecretsLoader.all
  # @param logger [#warn]
  def initialize(interpolator:, previous: {}, store: SecretsLoader.all, logger: Rails.logger)
    @interpolator = interpolator
    @previous = previous.to_h
    @store = store.to_h
    @logger = logger
    @values = {}
  end

  # ---------------------------------------------------------------------------
  # Pass 1: the SecretsInterpolator interface, writing placeholders.
  # ---------------------------------------------------------------------------

  def resolve_entry!(entry)
    resolve_hash_values!(entry.fetch("env", {}))
    resolve_hash_values!(entry.fetch("headers", {}))

    if entry["args"].is_a?(Array)
      entry["args"] = entry["args"].map { |arg| arg.is_a?(String) ? resolve(arg) : arg }
    end

    entry["url"] = resolve(entry["url"]) if entry["url"].is_a?(String)
  end

  # Same contract as SecretsInterpolator#resolve_hash_values!, including dropping
  # a key whose value resolves to blank.
  def resolve_hash_values!(hash)
    hash.each do |key, value|
      next unless value.is_a?(String)

      resolved = resolve(value)
      if resolved.present? || value == ""
        hash[key] = resolved
      else
        hash.delete(key)
      end
    end
  end

  # @param str [String]
  # @return [String] the string with each resolvable `${VAR}` as a placeholder
  def resolve(str)
    return str unless str.is_a?(String) && str.match?(TOKEN_PATTERN)

    str.gsub(TOKEN_PATTERN) do
      var_name = Regexp.last_match(1)
      default_value = Regexp.last_match(2)
      placeholder_for_variable(var_name, default_value, Regexp.last_match(0))
    end
  end

  # ---------------------------------------------------------------------------
  # Pass 2: tools for a runtime's externalize step.
  # ---------------------------------------------------------------------------

  # A placeholder for a literal value. One value gets one name however many
  # entries carry it.
  #
  # @param value [String]
  # @param name_parts [Array<String>] what the name is derived from
  # @return [String] `${ZIMMER_MCP_…}`
  def placeholder_for(value, *name_parts)
    "${#{register(value, *name_parts)}}"
  end

  # Register a value under a name derived from the given parts and return the
  # name: the one it already has, a fresh one, or a suffixed one when the
  # derived name holds a different value.
  def register(value, *name_parts)
    existing = @values.find { |name, held| held == value && name.start_with?(PREFIX) }&.first
    return existing if existing

    base = "#{PREFIX}#{sanitize(name_parts.join('_'))}"
    claim(base, value)
  end

  # Register a value under exactly this name, for a runtime that can only forward
  # a variable under the name its server reads (Codex `env_vars`).
  #
  # @return [Boolean] false when the name already holds a different value
  def register_exact(name, value)
    return false if @values.key?(name) && @values[name] != value

    @values[name] = value
    true
  end

  # Replace every known secret value inside a string with its placeholder.
  # Known means a value this run has placed, or a value SecretsLoader holds.
  def hide_known_values(str)
    return str unless str.is_a?(String) && str.length >= MIN_MATCH_LENGTH

    known_values.reduce(str) do |out, (value, name_parts)|
      out.include?(value) ? out.gsub(value) { placeholder_for(value, *name_parts) } : out
    end
  end

  # Substitute this run's placeholders back to values, for a field the runtime
  # cannot expand.
  def reveal(str)
    return str unless str.is_a?(String)

    str.gsub(OWN_PLACEHOLDER_PATTERN) { @values.fetch(Regexp.last_match(1), Regexp.last_match(0)) }
  end

  def placeholder?(str)
    str.is_a?(String) && str.match?(OWN_PLACEHOLDER_PATTERN)
  end

  def secret_header?(header)
    !NON_SECRET_HEADERS.include?(header.to_s.downcase)
  end

  def secret_env_name?(name)
    name.to_s.match?(SECRET_ENV_NAME_PATTERN)
  end

  # True when a string carries a secret: a placeholder already, or a known value.
  def carries_secret?(str)
    return false unless str.is_a?(String)

    placeholder?(str) || known_values.any? { |value, _| str.include?(value) }
  end

  private

  def placeholder_for_variable(var_name, default_value, token)
    if var_name.start_with?(PREFIX)
      if @previous.key?(var_name)
        claim_exact(var_name, @previous[var_name])
      else
        @logger.warn "[McpSecretPlaceholders] No value on record for #{token}; leaving it for the runtime to read as unset"
      end
      return token
    end

    value = @store[var_name].presence || @interpolator.get_env_value(var_name).presence
    return placeholder_for(value, var_name) if value
    return default_value if default_value

    # Raises the interpolator's own MissingVariableError, message included.
    @interpolator.resolve(token)
  end

  # A placeholder left by an earlier prepare whose value this run no longer has is
  # left as it is, and the runtime reads it as unset. Logged, never raised: it
  # can only be on an entry nothing selected or injected this time.
  def claim_exact(name, value)
    return if register_exact(name, value)

    @logger.warn "[McpSecretPlaceholders] #{name} already holds a different value; keeping this run's"
  end

  def claim(base, value)
    name = base
    suffix = 1
    while @values.key?(name) && @values[name] != value
      suffix += 1
      name = "#{base}_#{suffix}"
    end
    @values[name] = value
    name
  end

  def known_values
    placed = @values.map { |name, value| [ value, [ name.delete_prefix(PREFIX) ] ] }
    stored = @store.filter_map { |name, value| [ value, [ name ] ] if value.is_a?(String) }
    (placed + stored)
      .select { |value, _| value.length >= MIN_MATCH_LENGTH }
      .uniq(&:first)
      .sort_by { |value, _| -value.length }
  end

  def sanitize(raw)
    raw.to_s.upcase.gsub(/[^A-Z0-9]+/, "_").gsub(/\A_+|_+\z/, "").presence || "VALUE"
  end
end
