# frozen_string_literal: true

# Post-processes the `.codex/config.toml` file that AIR writes when preparing an
# OpenAI Codex CLI session. Implements RuntimeConfigPostProcessor's format hooks
# against Codex's `[mcp_servers.*]` tables; the shared injection/retarget
# orchestration lives in the base class.
#
# Codex's MCP server schema (see @pulsemcp/air-adapter-codex):
#   stdio → { command, args, env, env_vars }
#   http  → { url, http_headers, env_http_headers }
#
# `env`/`http_headers` are literal tables; `env_vars` (array) and
# `env_http_headers` (table of Header => host-var-name) are Codex's native
# host-env forwarding — Codex injects the host process's matching variable at
# launch. AIR translates same-named whole-value refs (`env: { VAR: "${VAR}" }`)
# into that forwarding form during `air prepare`.
#
# The Codex-specific concern: Zimmer's secrets live in Rails encrypted credentials
# (SecretsLoader), NOT in the host process env the Codex CLI inherits. So a
# forwarded var that Zimmer resolves would never reach the server. This processor
# moves every SecretsLoader-backed var OUT of the forwarding fields and INTO the
# literal `env`/`http_headers` tables with the resolved value. Forwarded vars Zimmer
# can't resolve are left in place — those are genuine host-env vars Codex
# forwards at launch.
class CodexConfigTomlPostProcessor < RuntimeConfigPostProcessor
  CONFIG_RELATIVE_PATH = File.join(".codex", "config.toml")
  MCP_SERVERS_KEY = "mcp_servers"

  # Host env var naming the operator SSH key file, forwarded to every stdio server
  # (see forward_operator_ssh_key!). Not a secret — a path.
  OPERATOR_SSH_KEY_PATH_VAR = "SSH_PRIVATE_KEY_PATH"

  # Codex's own key for how long it waits on a server's `initialize`, in seconds
  # (see apply_startup_timeouts!). `startup_timeout_ms` is the deprecated alias
  # Codex folds into the same field; an entry carrying either one is left alone.
  STARTUP_TIMEOUT_KEY = "startup_timeout_sec"
  DEPRECATED_STARTUP_TIMEOUT_KEY = "startup_timeout_ms"

  private

  def config_path
    File.join(working_directory, CONFIG_RELATIVE_PATH)
  end

  def parse_config(raw)
    TomlRB.parse(raw)
  end

  def empty_config
    { MCP_SERVERS_KEY => {} }
  end

  def servers_map(config)
    config[MCP_SERVERS_KEY] ||= {}
  end

  def serialize_config(config)
    TomlRB.dump(config)
  end

  def http_headers_key
    "http_headers"
  end

  # Codex infers the transport from the presence of `url` (vs `command`), so no
  # type discriminator is written.
  def build_http_entry(url:, headers:)
    { "url" => url, http_headers_key => headers.dup }
  end

  # AIR converts a whole-value ${VAR} header ref into an env_http_headers
  # forwarding rule, which inline_forwarded_env_http_headers! later resolves into
  # http_headers. For a retargeted Zimmer entry that rule still names the
  # catalog's (production) key, so it must go or it would clobber the retargeted
  # value. The same goes for a catalog `X-Elicitation-Url` rule, which would
  # replace the session's own approval URL. Header names are case-insensitive,
  # so the match is too.
  def drop_forwarded_credential_header!(entry, header)
    forwarded = entry["env_http_headers"]
    return unless forwarded.is_a?(Hash)

    forwarded.delete_if { |name, _| name.to_s.casecmp?(header) }
    entry.delete("env_http_headers") if forwarded.empty?
  end

  # A name Zimmer just wrote a literal value for under `env` must not also sit in
  # `env_vars`: Codex would then have two sources for one variable and Zimmer no
  # say in which wins. The literal is the one Zimmer computed (and the one a
  # clone's `.env` can override), so the forwarding rule goes.
  #
  # Called from #inject_elicitation_env! before inline_forwarded_secrets!, so if
  # the dropped name also happened to be a SecretsLoader secret it is no longer
  # inlined from there. That is the same value either way: AgentSessionJob writes
  # SecretsLoader.all into the clone's `.env`, which #elicitation_env already
  # prefers. (#pin_npx_caches_to_clone! calls it after that inlining instead,
  # which is harmless: it skips any entry whose `env` already carries the name.)
  def drop_forwarded_env_var!(entry, name)
    forwarded = entry["env_vars"]
    return unless forwarded.is_a?(Array)

    forwarded.delete(name)
    entry.delete("env_vars") if forwarded.empty?
  end

  def resolve_secrets!(servers)
    servers.each_value do |entry|
      next unless entry.is_a?(Hash)

      forward_operator_ssh_key!(entry)
      # With SecretsOutsideClone on, a forwarded secret stays forwarded and its
      # value goes to the `codex` process environment instead of into the file.
      secrets_outside_clone? ? supply_forwarded_secrets!(entry) : inline_forwarded_secrets!(entry)
      # resolve_entry! handles the literal `env` table, `args`, and `url`. Codex
      # keeps literal HTTP headers under `http_headers` (not `headers`), so
      # resolve those explicitly for any renamed/partial refs AIR left literal.
      secrets_resolver.resolve_entry!(entry)
      secrets_resolver.resolve_hash_values!(entry["http_headers"]) if entry["http_headers"].is_a?(Hash)
    end
  end

  # Every name an entry forwards from the `codex` process environment
  # (`env_vars`, `env_http_headers`, `bearer_token_env_var`) is supplied to that
  # environment under its own name, since that is the name Codex reads: from
  # SecretsLoader, or else from the record of an earlier prepare, for a name this
  # runtime forwarded itself in an entry that prepare wrote and this one kept.
  def supply_forwarded_secrets!(entry)
    forwarded_env_vars = entry["env_vars"].is_a?(Array) ? entry["env_vars"] : []
    forwarded_headers = entry["env_http_headers"].is_a?(Hash) ? entry["env_http_headers"].values : []
    names = (forwarded_env_vars + forwarded_headers + [ entry["bearer_token_env_var"] ]).grep(String)

    names.uniq.each do |var|
      value = SecretsLoader.get(var) || placeholder_values_on_record[var]
      secret_placeholders.register_exact(var, value) unless value.nil?
    end
  end

  # Codex expands no placeholder anywhere, so it gets names instead of values:
  #
  # - every header moves from `http_headers` to `env_http_headers`, under a
  #   `ZIMMER_MCP_*` variable holding the whole value;
  # - an env variable that carries a credential moves from `env` to `env_vars`,
  #   forwarded under its own name, which is the name the server reads. A name the
  #   session's own environment sets or clears, or one two servers read with
  #   different values, keeps its value in the file, logged;
  # - a credential anywhere else (`args`, `url`) cannot be forwarded at all.
  #   #inline_unexpandable! writes it as a value, and logs it. The exception is
  #   AIR's `sh -c` shim, whose script the shell expands (#inline_unexpandable!).
  def externalize_entry_secrets!(name, entry)
    placeholders = secret_placeholders

    headers = entry["http_headers"]
    if headers.is_a?(Hash)
      headers.keys.each do |header|
        value = headers[header]
        next unless value.is_a?(String) && value.present?

        forwarded = (entry["env_http_headers"] ||= {})
        forwarded[header] = placeholders.register(placeholders.reveal(value), name, header)
        headers.delete(header)
      end
      entry.delete("http_headers") if headers.empty?
    end

    env = entry["env"]
    if env.is_a?(Hash)
      env.keys.each do |key|
        value = env[key]
        next unless value.is_a?(String) && value.present?
        next unless placeholders.carries_secret?(value) || placeholders.secret_env_name?(key)

        revealed = placeholders.reveal(value)
        if process_supplied?(key, revealed)
          forward_env_var!(entry, key)
          env.delete(key)
        elsif reserved_process_name?(key)
          env[key] = revealed
          warn_inlined(name, "env.#{key}", "#{key} is a name the session's own environment sets or clears")
        elsif placeholders.register_exact(key, revealed)
          forward_env_var!(entry, key)
          env.delete(key)
        else
          env[key] = revealed
          warn_inlined(name, "env.#{key}", "another server reads #{key} with a different value")
        end
      end
      entry.delete("env") if env.empty?
    end
  end

  # Codex expands nothing; every remaining field gets its value back.
  def expandable_fields
    []
  end

  # AIR's Codex adapter rebinds a renamed or partial stdio variable
  # (`OP_SERVICE_ACCOUNT_TOKEN = "${OP_TOKEN_RO}"`) inside a `sh -c` shim:
  #
  #   command = "sh"
  #   args = ["-c", "OP_SERVICE_ACCOUNT_TOKEN=\"${...}\" exec 'server' '--flag'"]
  #
  # Codex does not expand that script, but the shell it launches expands the
  # double-quoted rebindings before `exec`, from the server's environment. So a
  # placeholder there stays a placeholder, and Codex forwards its value under that
  # name through `env_vars`, the same way it forwards every other value. What
  # follows `exec` is single-quoted, which the shell does not expand, so it gets its
  # value back like any other field. A `sh -c` script AIR did not write in this
  # shape is left to the general rule.
  AIR_SHIM_SCRIPT = /\A((?:[A-Za-z_][A-Za-z0-9_]*="(?:[^"\\$`]|\\.|\$\{[A-Za-z_][A-Za-z0-9_]*\})*" )+)(exec .*)\z/m

  def inline_unexpandable!(name, entry)
    match = air_shim_script(entry)
    return super unless match

    rebindings, launch = match[1], match[2]
    rebindings.scan(McpSecretPlaceholders::OWN_PLACEHOLDER_PATTERN).flatten.uniq.each do |placeholder|
      forward_env_var!(entry, placeholder)
    end
    entry["args"] = [ "-c", launch ]
    super
    entry["args"] = [ "-c", "#{rebindings}#{entry['args'][1]}" ]
  end

  def air_shim_script(entry)
    return nil unless entry["command"] == "sh" && entry["args"].is_a?(Array) && entry["args"].size == 2
    return nil unless entry["args"][0] == "-c" && entry["args"][1].is_a?(String)

    entry["args"][1].match(AIR_SHIM_SCRIPT)
  end

  # Names a forwarded variable must never take: Codex would export the server's
  # value to the whole `codex` process, where it would replace what the spawn
  # environment sets (a GitHub token, the elicitation address) or survive what it
  # clears (DATABASE_*, Zimmer's own secrets).
  RESERVED_PROCESS_NAME = /\A(?:PATH|HOME|SHELL|USER|LOGNAME|LANG|PWD|TMPDIR|CODEX_HOME|PARALLEL_WORKERS|
    (?:OPENAI|GH|GITHUB|SSH|AO|DATABASE|RAILS|GEM|NODE|LD|NPM_CONFIG|ANTHROPIC|CLAUDE)_[A-Z0-9_]*|BUNDLE[A-Z0-9_]*|RUBY[A-Z0-9_]*)\z/x

  def reserved_process_name?(name)
    name.to_s.match?(RESERVED_PROCESS_NAME) || CliSpawnEnv::SCRUBBED_SECRET_ENV_VARS.key?(name.to_s)
  end

  # The elicitation variables: CliSpawnEnv#apply_elicitation_env gives the `codex`
  # process the same values (both read ElicitationEndpoint.spawn_env, and both let
  # the clone's own env file override it), so forwarding them records nothing.
  def process_supplied?(name, value)
    elicitation_env[name] == value
  end

  def forward_env_var!(entry, name)
    entry["env_vars"] = (entry["env_vars"].is_a?(Array) ? entry["env_vars"] : []) | [ name ]
  end

  def warn_inlined(name, field, reason)
    Rails.logger.warn "[#{self.class.name}] Wrote a secret value into #{name}'s #{field} in config.toml: #{reason}"
  end

  # Turning SecretsOutsideClone off: besides the `${ZIMMER_MCP_*}` strings the
  # base class restores, a header this runtime moved to `env_http_headers` goes
  # back to `http_headers` with its value.
  def restore_placeholder_values!(config)
    super
    return if session&.id.blank?

    values = placeholder_values_on_record
    return if values.empty?

    servers_map(config).each_value do |entry|
      forwarded = entry.is_a?(Hash) ? entry["env_http_headers"] : nil
      next unless forwarded.is_a?(Hash)

      forwarded.keys.each do |header|
        name = forwarded[header].to_s
        # Only Zimmer's own names. A name the catalog forwards (`ZIMMER_PROD_API_KEY`)
        # is inlined fresh from SecretsLoader by the switched-off path.
        next unless name.start_with?(McpSecretPlaceholders::PREFIX)

        value = values[name]
        next if value.nil?

        (entry["http_headers"] ||= {})[header] = value
        forwarded.delete(header)
      end
      entry.delete("env_http_headers") if forwarded.empty?
    end
  end

  # Ask Codex to forward SSH_PRIVATE_KEY_PATH — the path of the operator SSH key
  # (OperatorSshKeyProvisioner) — to every stdio MCP server.
  #
  # Claude Code hands a stdio MCP server its own environment, so exporting the variable
  # in the spawn env (CliSpawnEnv#apply_operator_ssh_key) is enough there. Codex does
  # NOT: it builds each server's environment from a fixed whitelist (HOME, PATH, LANG,
  # …) plus exactly the variables the entry names in `env_vars`. SSH_PRIVATE_KEY_PATH is
  # in neither, so without this an `ssh-*` server under a Codex session sees no key and
  # fails its health check — the very bug the provisioner exists to fix, half-fixed.
  #
  # Only stdio servers have an environment at all (an HTTP entry has `url`, not
  # `command`), and only when a key was actually provisioned — a deployment with no
  # operator key configured gets no forwarding line pointing at a file that isn't there.
  # The value is a path, never key material.
  def forward_operator_ssh_key!(entry)
    return if entry["command"].blank?
    return unless operator_ssh_key?

    forwarded = entry["env_vars"]
    forwarded = [] unless forwarded.is_a?(Array)
    entry["env_vars"] = forwarded | [ OPERATOR_SSH_KEY_PATH_VAR ]
  end

  # Give every stdio server its MCP startup budget: what its catalog entry
  # declares, or McpStartupTimeout's default when it declares nothing.
  #
  # Claude gets it from `MCP_TIMEOUT` on the agent process, which reaches every
  # server Claude spawns. Codex has no such variable: it reads a per-server
  # `startup_timeout_sec` out of the `[mcp_servers.*]` table and otherwise
  # applies its own default. Measured against the pinned
  # `@openai/codex@0.146.0`, that default is 30 seconds — a hanging stdio server
  # delays the first model request by 29.9s over the no-server baseline, and
  # writing `startup_timeout_sec = 5` moves the same measurement to 5.1s.
  #
  # Thirty seconds is not obviously too little, which is exactly why it is worth
  # closing before it bites: #pin_npx_caches_to_clone! guarantees that a fresh
  # clone's first launch downloads every npx server from the registry, and the
  # nine in `mcp.json` installing at once cost 18s for the slowest on an idle
  # production droplet. The margin is under 2x, on the runtime where running out
  # of it means the server is dropped rather than merely slow.
  #
  # Codex is the one runtime where a SHORTER declared budget does what a catalog
  # author means by it. `startup_timeout_sec` is scoped to the startup and the
  # tool budget is a separate `tool_timeout_sec` (both are fields of
  # `RawMcpServerConfig` in the pinned 0.146.0 binary), so a fast server
  # declaring 15 fails fast here without capping its own tool calls — which is
  # exactly what the same 15 would do on Pi, and why Pi only lengthens. Claude
  # cannot shorten one server's at all
  # ([#113](https://github.com/tadasant/zimmer/issues/113)).
  #
  # The DEFAULT is written to stdio entries only. An HTTP entry is a request to a
  # server that is already running — for the auto-injected Zimmer entries, this
  # very process — so it has no cold start to absorb, and widening the budget
  # there would only lengthen the wait before a genuinely unreachable URL is
  # reported. A DECLARED value is honored on an HTTP entry too: the argument
  # above is about what Zimmer should assume, and a catalog that names a number
  # has stopped leaving it to Zimmer. A remote server whose OAuth leg is slow is
  # the case the issue names.
  #
  # An entry that already names a timeout keeps it, under either spelling — a
  # value a repo wrote into its own checked-in `.codex/config.toml`, which AIR
  # merges around rather than replaces. That is a different source from the
  # catalog field, and the local file wins, matching every other local-wins
  # precedence in this pipeline. It is also why a clone prepared before a catalog
  # declared a budget keeps the one it was prepared with: Zimmer's own earlier
  # write is indistinguishable from a repo's.
  def apply_startup_timeouts!(servers)
    # One catalog read for the whole config: this runs on the prepare path, and a
    # lookup per entry would rebuild every catalog Server object per entry.
    declared_seconds = McpStartupTimeout.declared_seconds_map(servers.keys)

    timed = servers.filter_map do |name, entry|
      next unless entry.is_a?(Hash)
      next if entry[STARTUP_TIMEOUT_KEY].present? || entry[DEPRECATED_STARTUP_TIMEOUT_KEY].present?

      declared = declared_seconds[name]
      # No cold start to absorb, and nothing declared: leave it to Codex.
      next if declared.nil? && entry["command"].blank?

      entry[STARTUP_TIMEOUT_KEY] = declared || McpStartupTimeout::SECONDS
      "#{name}=#{entry[STARTUP_TIMEOUT_KEY]}s#{' (catalog)' if declared}"
    end

    return if timed.empty?

    Rails.logger.info "[#{self.class.name}] Set #{STARTUP_TIMEOUT_KEY} on #{timed.size} " \
      "MCP server(s): #{timed.join(', ')}."
  end

  # Memoized across the entries of one post_process! run (the provisioner is idempotent
  # but touches the filesystem, and a session can attach many servers).
  def operator_ssh_key?
    return @operator_ssh_key if defined?(@operator_ssh_key)

    @operator_ssh_key = OperatorSshKeyProvisioner.ensure!.present?
  end

  # Move every SecretsLoader-resolvable var out of Codex's host-env forwarding
  # fields and into the literal tables with the resolved value, since the Codex
  # process's host env does not carry Zimmer's encrypted-credential secrets.
  def inline_forwarded_secrets!(entry)
    inline_forwarded_env_vars!(entry)
    inline_forwarded_env_http_headers!(entry)
  end

  # env_vars = ["VAR", ...] → env = { "VAR" => resolved } for SecretsLoader vars.
  def inline_forwarded_env_vars!(entry)
    forwarded = entry["env_vars"]
    return unless forwarded.is_a?(Array)

    remaining = forwarded.reject do |var|
      next false unless var.is_a?(String) && SecretsLoader.exists?(var)
      (entry["env"] ||= {})[var] = SecretsLoader.get(var)
      true
    end

    if remaining.empty?
      entry.delete("env_vars")
    else
      entry["env_vars"] = remaining
    end
  end

  # env_http_headers = { Header => "VAR" } → http_headers = { Header => resolved }
  # for SecretsLoader vars.
  def inline_forwarded_env_http_headers!(entry)
    forwarded = entry["env_http_headers"]
    return unless forwarded.is_a?(Hash)

    remaining = {}
    forwarded.each do |header, var|
      if var.is_a?(String) && SecretsLoader.exists?(var)
        (entry["http_headers"] ||= {})[header] = SecretsLoader.get(var)
      else
        remaining[header] = var
      end
    end

    if remaining.empty?
      entry.delete("env_http_headers")
    else
      entry["env_http_headers"] = remaining
    end
  end
end
