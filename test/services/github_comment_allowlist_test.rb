# frozen_string_literal: true

require "test_helper"

# Two questions, answered differently only for the deployment's GitHub App bot: it
# never wakes a session (agents would trigger each other and themselves), and its
# bodies are always quoted as thread context (they are the sessions' own replies and
# the merge gate's verdicts). With no App slug configured, both questions have the
# one answer they had before the split.
class GithubCommentAllowlistTest < ActiveSupport::TestCase
  SLUG = "tadasant-zimmer-agent"
  REST_BOT = "tadasant-zimmer-agent[bot]"
  GRAPHQL_BOT = "tadasant-zimmer-agent"
  CONFIGURED = { "ZIMMER_GITHUB_APP_SLUG" => SLUG }.freeze
  UNCONFIGURED = {}.freeze

  test "the humans may wake a session and are trusted as context, case-insensitively" do
    [ CONFIGURED, UNCONFIGURED ].each do |env|
      %w[tadasant macoughl TadasAnt MACOUGHL].each do |login|
        assert GithubCommentAllowlist.may_wake?(login), login
        assert GithubCommentAllowlist.trusted_context?(login, env: env), login
      end
    end
  end

  test "with no App slug configured, the two questions give the same answer for every author" do
    [ "tadasant", "macoughl", REST_BOT, GRAPHQL_BOT, "dependabot[bot]", "a-stranger", "", nil ].each do |login|
      assert_equal GithubCommentAllowlist.may_wake?(login),
        GithubCommentAllowlist.trusted_context?(login, env: UNCONFIGURED),
        "#{login.inspect} must be answered as before the split"
    end
    refute GithubCommentAllowlist.trusted_context?(REST_BOT, env: UNCONFIGURED)
    refute GithubCommentAllowlist.app_bot?(REST_BOT, env: UNCONFIGURED)
  end

  test "the App bot never wakes a session, in either spelling" do
    [ REST_BOT, GRAPHQL_BOT, REST_BOT.upcase ].each do |login|
      refute GithubCommentAllowlist.may_wake?(login), login
    end
  end

  test "the App bot's REST spelling is trusted as context once its slug is configured" do
    assert GithubCommentAllowlist.trusted_context?(REST_BOT, env: CONFIGURED)
    assert GithubCommentAllowlist.trusted_context?("Tadasant-Zimmer-Agent[bot]", env: CONFIGURED)
    assert GithubCommentAllowlist.app_bot?(REST_BOT, env: CONFIGURED)
  end

  test "the bare (GraphQL) spelling is not the bot on a stored record" do
    # On a REST record, a bare login equal to the slug is a user account, not the App.
    refute GithubCommentAllowlist.app_bot?(GRAPHQL_BOT, env: CONFIGURED)
    refute GithubCommentAllowlist.trusted_context?(GRAPHQL_BOT, env: CONFIGURED)
  end

  test "only the configured App is trusted, not any bot" do
    [ "dependabot[bot]", "github-actions[bot]", "someone-elses-app[bot]", "tadasant-zimmer-agent-2[bot]", "a-stranger", "", nil ].each do |login|
      refute GithubCommentAllowlist.trusted_context?(login, env: CONFIGURED), login.inspect
    end
  end

  test "a deployment whose App has a different slug trusts its own bot and not this one" do
    other = { "ZIMMER_GITHUB_APP_SLUG" => "acme-agents" }

    assert GithubCommentAllowlist.trusted_context?("acme-agents[bot]", env: other)
    refute GithubCommentAllowlist.trusted_context?(REST_BOT, env: other)
  end

  test "a slug that is not shaped like one configures nothing" do
    [ "", "   ", "has space", "with[bot]", "-leading", "*" ].each do |slug|
      assert_nil GithubAppSessionTokens.bot_login(env: { "ZIMMER_GITHUB_APP_SLUG" => slug }), slug.inspect
    end
    assert_equal REST_BOT, GithubAppSessionTokens.bot_login(env: { "ZIMMER_GITHUB_APP_SLUG" => " Tadasant-Zimmer-Agent " })
  end

  test "the slug does not depend on the token switch" do
    # The bot's earlier comments stay readable as context after the switch goes back off.
    env = CONFIGURED.merge("ZIMMER_GITHUB_APP_SESSION_TOKENS" => "off")

    assert GithubCommentAllowlist.trusted_context?(REST_BOT, env: env)
  end

  test "every configured App's bot is trusted as context, exactly, and none may wake a session" do
    env = { "ZIMMER_GITHUB_APP_SLUG" => SLUG, "ZIMMER_GITHUB_APP_SLUG__SECOND_ORG" => "second-agent" }

    assert GithubCommentAllowlist.trusted_context?(REST_BOT, env: env)
    assert GithubCommentAllowlist.trusted_context?("Second-Agent[bot]", env: env)
    refute GithubCommentAllowlist.may_wake?("second-agent[bot]")
    refute GithubCommentAllowlist.app_bot?("second-agent", env: env), "the bare slug is a user, not the App"
    refute GithubCommentAllowlist.app_bot?("someone-else[bot]", env: env)
    refute GithubCommentAllowlist.app_bot?("", env: env)
  end
end
