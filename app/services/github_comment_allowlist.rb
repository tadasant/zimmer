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
# trusted as context and not for waking: only Zimmer's own sessions hold tokens for
# it. "Trusted as context" means "written by a Zimmer session", not "written by a
# trusted principal" — a session that read a stranger's text can repeat it as the
# bot, and it is then quoted into another session's prompt. That is no wider than
# with the switch off, when sessions post as a human who may also wake sessions.
#
# The bots come from GithubAppSessionTokens.bot_logins: the default App's
# (ZIMMER_GITHUB_APP_SLUG) and every per-owner App's (ZIMMER_GITHUB_APP_SLUG__<OWNER>),
# each matched exactly as "slug[bot]". A deployment with no slug configured trusts
# exactly HUMANS for both questions.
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

  # Whether +author+ is this deployment's GitHub App bot, as REST and webhooks spell
  # it: "slug[bot]". Every author Zimmer stores comes from one of those.
  #
  # GraphQL (and so `gh pr view --json comments`) spells the same account "slug",
  # without the suffix. That spelling is deliberately not matched: on a REST record a
  # bare "slug" is a different account, a user whose login merely equals the slug,
  # which the App's owner does not control.
  #
  # @param author [String, nil] a GitHub login
  def app_bot?(author, env: ENV)
    login = author.to_s.downcase
    !login.empty? && GithubAppSessionTokens.bot_logins(env: env).include?(login)
  end
end
