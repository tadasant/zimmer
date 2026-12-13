# The GitHub accounts whose PR comments Zimmer trusts, and for what.
#
# Two questions, two answers:
#
# * `may_wake?` — may this comment wake a session (Github::CommentEvaluator)? Only
#   the humans in HUMANS. Never the deployment's GitHub App bot: agent sessions post
#   as that bot once GithubAppSessionTokens is on, and a bot comment that woke a
#   session would let agents trigger each other, and themselves, in a loop.
# * `trusted_context?` — may this comment's body be quoted into a session's prompt
#   as thread context (GithubCommentPromptBuilder)? The same humans, plus the App
#   bot. Withholding the bot's bodies would hide a session's own earlier replies and
#   the merge gate's verdicts from it.
#
# Every account that may wake a session is also trusted as context, so an outsider
# who cannot trigger a session still cannot place chosen text in one by commenting
# on a PR that a trusted human later replies to. The App bot is the only account
# trusted as context and not for waking, and it is not an outsider: only Zimmer's
# own sessions hold tokens for it.
#
# The bot comes from GithubAppSessionTokens.bot_login (ZIMMER_GITHUB_APP_SLUG), so a
# deployment whose App has a different slug works, and a deployment with no slug
# configured trusts exactly HUMANS for both questions.
#
# GitHub usernames are case-insensitive, so comparisons downcase. A blank or missing
# author fails closed.
module GithubCommentAllowlist
  HUMANS = %w[tadasant macoughl].freeze

  module_function

  # @param author [String, nil] a GitHub login
  def may_wake?(author)
    HUMANS.include?(author.to_s.downcase)
  end

  # @param author [String, nil] a GitHub login, as REST spells it
  # @param env [Hash] where the App slug is read from
  def trusted_context?(author, env: ENV)
    may_wake?(author) || app_bot?(author, env: env)
  end

  # Whether +author+ is this deployment's GitHub App bot.
  #
  # REST and webhooks spell a bot "slug[bot]"; GraphQL spells it "slug". The bare
  # spelling is accepted only when the caller says its login came from GraphQL
  # (+graphql: true+), because on a REST record a bare "slug" is a different account:
  # a user whose login merely equals the slug, which is not something the App's owner
  # controls. Zimmer's stored comment authors all come from REST or webhooks.
  #
  # @param author [String, nil] a GitHub login
  # @param graphql [Boolean] the login came from GitHub's GraphQL API
  def app_bot?(author, env: ENV, graphql: false)
    bot = GithubAppSessionTokens.bot_login(env: env)
    return false if bot.nil?

    login = author.to_s.downcase
    return true if login == bot

    graphql && login == bot.delete_suffix("[bot]")
  end
end
