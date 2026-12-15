# frozen_string_literal: true

module SecretProviders
  # The process environment, as far as an agent's config may draw on it: without the app's
  # own secrets, the ones CliSpawnEnv clears from every session's environment.
  class AgentEnv < Env
    # Scrubbed from a spawn environment, but a catalog MCP server declares it: the session
    # that was given that server gets the value, in that server's config.
    DECLARED_BY_CATALOG = %w[SLACK_BOT_TOKEN].freeze

    # Whether a `${VAR}` in an agent's config must not be filled from the app's environment.
    def self.withheld?(name)
      CliSpawnEnv.scrubbed_secret_name?(name) && !DECLARED_BY_CATALOG.include?(name.to_s)
    end

    def get(variable)
      self.class.withheld?(variable) ? nil : super
    end

    def names = super.reject { |name| self.class.withheld?(name) }
  end
end
