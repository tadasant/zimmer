# frozen_string_literal: true

# The switch that keeps resolved secret values out of a session's clone.
#
# Off (the default), a prepare writes what it always has: `.mcp.json` (Claude
# Code, Pi) or `.codex/config.toml` (Codex) with every credential resolved to its
# value, and a `.env` holding the session's scoped secrets, both inside the
# working folder. Anything that searches the working folder reads them: a
# `grep -r` run from a subdirectory never sees the repository's `.gitignore`, and
# reads hidden files.
#
# On, nothing under the working folder holds a resolved secret:
#
# - **Claude Code and Pi** get a `.mcp.json` whose credentials are `${ZIMMER_MCP_*}`
#   placeholders. Both runtimes expand `${VAR}` in `headers`, `env`, `args` and
#   `url` from their own process environment, which is where the values go.
# - **Codex** cannot expand placeholders, so its `.codex/config.toml` names
#   environment variables instead: `env_http_headers` for a header,
#   `env_vars` for a stdio server's variable, `bearer_token_env_var` as the AIR
#   adapter already writes it. The values go in the `codex` process environment.
# - **The session's scoped secrets**, which `.env` carried, move to
#   SessionSecretsDirectory, outside the clone, and reach the runtime the same way.
#
# `air prepare` runs without its `@pulsemcp/air-secrets-env` transform, so it
# never writes a value into the clone either; Zimmer resolves every `${VAR}`
# itself (McpSecretPlaceholders). The values stay in the agent process's
# environment, where `env` and `printenv` still show them: this closes the
# working-folder leak, not that one.
module SecretsOutsideClone
  MODE_VARIABLE = "ZIMMER_SECRETS_OUTSIDE_CLONE"

  TRUTHY = %w[1 true on yes].freeze

  module_function

  # @return [Boolean]
  def enabled?(env: ENV)
    TRUTHY.include?(env[MODE_VARIABLE].to_s.strip.downcase)
  end
end
