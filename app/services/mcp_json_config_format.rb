# frozen_string_literal: true

# The `.mcp.json` file format, as RuntimeConfigPostProcessor's format hooks.
#
# `.mcp.json` — a JSON object with an `mcpServers` map — is not Claude Code's
# private format. It is the de-facto cross-vendor convention, and the Pi MCP
# adapter reads exactly the same file from exactly the same place (its own README
# calls `.mcp.json` the "preferred project config"). Two runtimes needing byte-
# identical parse/serialize behavior is what this module is for: the hooks live
# here once, and each processor supplies only what is genuinely its own.
#
# What is NOT here is the interesting part of either processor — Claude's is the
# whole of its behavior, while Pi additionally has to SEED the file, because
# `air prepare pi` writes no MCP config at all (see PiMcpConfigPostProcessor).
module McpJsonConfigFormat
  MCP_CONFIG_FILENAME = ".mcp.json"
  SERVERS_KEY = "mcpServers"

  private

  def config_path
    File.join(working_directory, MCP_CONFIG_FILENAME)
  end

  def parse_config(raw)
    JSON.parse(raw)
  end

  def empty_config
    { SERVERS_KEY => {} }
  end

  def servers_map(config)
    config[SERVERS_KEY] ||= {}
  end

  def serialize_config(config)
    JSON.pretty_generate(config)
  end

  def http_headers_key
    "headers"
  end

  # Both runtimes key off the explicit `type` to pick a transport; an entry with
  # a url but no type is treated as stdio and fails on the missing command.
  def build_http_entry(url:, headers:)
    { "type" => "http", "url" => url, http_headers_key => headers.dup }
  end

  # JSON has no host-env forwarding tables (that is a Codex TOML concern), so
  # every `${VAR}` is resolved in place on the entry itself: to its value, or with
  # SecretsOutsideClone on, to a `${ZIMMER_MCP_*}` placeholder.
  def resolve_secrets!(servers)
    servers.each_value do |entry|
      secrets_resolver.resolve_entry!(entry)
    end
  end

  # Claude Code and Pi both expand `${VAR}` in `headers`, `env`, `args` and `url`
  # from their own process environment, so a literal secret becomes a placeholder
  # where it stands:
  #
  # - a header Zimmer wrote as a literal (the self-session API key, a brokered
  #   bearer token, the signed elicitation address) is replaced whole;
  # - an env variable whose value is a known secret, or whose name says it is one,
  #   is replaced whole;
  # - a known secret value inside any other string is replaced where it appears.
  def externalize_entry_secrets!(name, entry)
    placeholders = secret_placeholders

    headers = entry[http_headers_key]
    if headers.is_a?(Hash)
      headers.each do |header, value|
        next unless value.is_a?(String) && value.present?

        hidden = placeholders.hide_known_values(value)
        headers[header] = placeholders.placeholder?(hidden) ? hidden : placeholders.placeholder_for(value, name, header)
      end
    end

    env = entry["env"]
    if env.is_a?(Hash)
      env.each do |key, value|
        next unless value.is_a?(String) && value.present?

        hidden = placeholders.hide_known_values(value)
        env[key] = if placeholders.placeholder?(hidden) || !placeholders.secret_env_name?(key)
          hidden
        else
          placeholders.placeholder_for(value, name, key)
        end
      end
    end

    entry["args"] = entry["args"].map { |arg| placeholders.hide_known_values(arg) } if entry["args"].is_a?(Array)
    (%w[url command] & expandable_fields).each do |field|
      entry[field] = placeholders.hide_known_values(entry[field]) if entry[field].is_a?(String)
    end
  end

  # Claude Code expands `${VAR}` in these fields of a server entry.
  def expandable_fields
    %w[command args env url headers]
  end
end
