# frozen_string_literal: true

# The deployment settings an agent session inherits that the Zimmer it is developing must
# not act on.
#
# A session runs in the worker container, so its environment carries the switches that
# deployment runs with. A Zimmer started from the session's clone, or its test suite, reads
# the same names and would believe it is that deployment: with ZIMMER_SESSION_UID=1 it tries
# to give each session in scope a uid, holds none of the capabilities that takes, and refuses
# to start it.
#
# bin/agent-dev and test/test_helper.rb clear these before the app boots. Nothing under app/
# reads this file, and a deployed Zimmer never does. A test of one of these settings sets
# what it needs itself.
#
# Clearing them in CliSpawnEnv instead would not do: a deployment whose worker predates the
# change would still pass them on, and a session may want to see what it runs under.
#
# Not autoloaded: both callers run it before Rails boots.
module InheritedDeploymentEnv
  PATTERNS = [
    # The deployment's public address. OAuth callbacks are built from it, so a sign-in begun
    # in a dev app would come back to the deployment.
    /\AAPP_HOST\z/,
    # Per-session uids (SessionUid): the flag, _ROOTS, _DOCKER, _UNISOLATED_RUNTIMES, _MIN, _MAX.
    /\AZIMMER_SESSION_UID(?:_|\z)/,
    # Per-session GitHub App tokens (GithubAppSessionTokens): the mode and scopes, and each
    # App's id and slug. ZIMMER_GITHUB_APP_CREDENTIAL_* stays: that is the session's own
    # login, which git and gh use, not a setting.
    /\AZIMMER_GITHUB_APP_(?:SESSION_|(?:ID|SLUG)(?:__|\z))/,
    # The agent roots whose sessions get no shell, file or web tools (NoBuiltinTools).
    /\AZIMMER_NO_BUILTIN_TOOLS_ROOTS\z/,
    # Push notifications, off where the operator is reached another way (AppSetting). It hides
    # the feature from a dev app, and from every test of it.
    /\AZIMMER_PUSH_NOTIFICATIONS_ENABLED\z/,
    # The worker container's inner dockerd and the memory bounds sized for its droplet. The
    # tests of bin/docker-entrypoint and config/deploy.*.yml run them with the environment
    # they inherit, and check the defaults.
    /\AZIMMER_NESTED_DOCKER(?:_|\z)/,
    /\AZIMMER_SESSIONS?_MEMORY_MAX_MB\z/,
    # The commit identity the app writes into its own git config (GitIdentityProvisioner).
    /\AZIMMER_GIT_USER_(?:NAME|EMAIL)\z/,
    # CliSpawnEnv already clears these two from a session. Here so the list is whole.
    /\AZIMMER_TOKEN_BROKER_ENABLED\z/,
    /\AZIMMER_SECRETS_OUTSIDE_CLONE\z/
  ].freeze

  module_function

  # @return [Array<String>] the names set in `env` that are cleared
  def names(env = ENV)
    env.keys.grep(Regexp.union(PATTERNS)).sort
  end

  def clear!(env = ENV)
    names(env).each { |name| env.delete(name) }
  end
end
