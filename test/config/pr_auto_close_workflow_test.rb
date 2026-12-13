# frozen_string_literal: true

require "test_helper"
require "yaml"

# pr-auto-close.yml closes every PR whose author is not exempt, and its only logic is
# the job's `if:` expression. GitHub evaluates that, not Ruby, so this test parses the
# expression and evaluates it the way Actions does — a chain of `<path> != '<literal>'`
# clauses joined by `&&`, with Actions' case-insensitive string comparison — against
# the PR payloads that matter. An expression of any other shape fails the parse,
# rather than being evaluated wrongly.
#
# The exemption that matters most here is the agent App's bot: once
# GithubAppSessionTokens is on, every agent PR is authored by it, with an author
# association of NONE or CONTRIBUTOR, so losing the exemption closes every agent PR.
# Widening it to any bot would let anyone who installs an App of their own open a PR
# that stays open.
class PrAutoCloseWorkflowTest < ActiveSupport::TestCase
  WORKFLOW = Rails.root.join(".github/workflows/pr-auto-close.yml")
  AGENT_BOT = "tadasant-zimmer-agent[bot]"
  CLAUSE = /\A(github\.event\.pull_request\.[a-z_.]+) != '([^']*)'\z/

  def condition
    YAML.load_file(WORKFLOW).dig("jobs", "close", "if")
  end

  def clauses
    condition.split("&&").map(&:strip).map do |clause|
      match = CLAUSE.match(clause)
      raise "unexpected clause shape in pr-auto-close.yml: #{clause.inspect}" unless match

      [ match[1], match[2] ]
    end
  end

  # @return [Boolean] whether the workflow closes a PR with this author
  def closes?(login:, association:)
    payload = { "github" => { "event" => { "pull_request" => {
      "user" => { "login" => login }, "author_association" => association
    } } } }

    clauses.all? do |path, literal|
      payload.dig(*path.split(".")).to_s.casecmp(literal) != 0
    end
  end

  test "the agent App's bot is not closed, whatever its author association" do
    %w[NONE CONTRIBUTOR FIRST_TIME_CONTRIBUTOR].each do |association|
      refute closes?(login: AGENT_BOT, association: association), "closed #{AGENT_BOT} (#{association})"
    end
  end

  test "the exemption is exactly two logins: Dependabot and the agent App's bot" do
    exempt = clauses.select { |path, _| path == "github.event.pull_request.user.login" }.map(&:last)

    assert_equal [ "dependabot[bot]", AGENT_BOT ].sort, exempt.sort
    refute_match(/endsWith|contains|startsWith|\.type\b/, condition,
      "the exemption must name logins, not match a class of account")
  end

  test "other bots and Apps are still closed" do
    assert closes?(login: "someone-elses-app[bot]", association: "NONE")
    assert closes?(login: "github-actions[bot]", association: "NONE")
    # GraphQL spells the bot without the suffix; on a PR payload that spelling is a
    # user account that merely shares the slug, not the App.
    assert closes?(login: "tadasant-zimmer-agent", association: "NONE")
  end

  test "behaviour for every other author is unchanged" do
    assert closes?(login: "a-stranger", association: "NONE")
    assert closes?(login: "a-stranger", association: "CONTRIBUTOR")
    assert closes?(login: "a-stranger", association: "FIRST_TIME_CONTRIBUTOR")
    refute closes?(login: "tadasant", association: "OWNER")
    refute closes?(login: "a-member", association: "MEMBER")
    refute closes?(login: "a-collaborator", association: "COLLABORATOR")
    refute closes?(login: "dependabot[bot]", association: "NONE")
  end

  test "it still runs only on opened and reopened PRs, from the base repo's context" do
    on = YAML.load_file(WORKFLOW)[true]

    assert_equal [ "pull_request_target" ], on.keys
    assert_equal %w[opened reopened], on.dig("pull_request_target", "types")
  end
end
