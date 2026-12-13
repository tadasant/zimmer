# frozen_string_literal: true

require "test_helper"
require "yaml"
require "json"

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
  # The one list clause: further agent App bots, from a repository variable.
  LIST_CLAUSE = /\A!\(startsWith\(vars\.([A-Z_]+), '\['\) && contains\(fromJSON\(vars\.\1\), (github\.event\.pull_request\.[a-z_.]+)\)\)\z/
  LIST_VARIABLE = "AGENT_APP_BOT_LOGINS"

  def condition
    YAML.load_file(WORKFLOW).dig("jobs", "close", "if")
  end

  # Split on the top-level `&&` only: the list clause has one inside its parentheses.
  def all_clauses
    depth = 0
    condition.each_char.with_object([ +"" ]) do |char, parts|
      depth += 1 if char == "("
      depth -= 1 if char == ")"
      parts.last << char
      if depth.zero? && parts.last.end_with?("&&")
        parts.last.delete_suffix!("&&")
        parts << +""
      end
    end.map(&:strip)
  end

  def clauses
    all_clauses.reject { |clause| LIST_CLAUSE.match?(clause) }.map do |clause|
      match = CLAUSE.match(clause)
      raise "unexpected clause shape in pr-auto-close.yml: #{clause.inspect}" unless match

      [ match[1], match[2] ]
    end
  end

  def list_clauses
    all_clauses.filter_map { |clause| LIST_CLAUSE.match(clause)&.captures }
  end

  # @param vars [Hash] repository variables, as Actions exposes them (strings)
  # @return [Boolean] whether the workflow closes a PR with this author
  def closes?(login:, association:, vars: {})
    payload = { "github" => { "event" => { "pull_request" => {
      "user" => { "login" => login }, "author_association" => association
    } } } }

    literal_ok = clauses.all? { |path, literal| payload.dig(*path.split(".")).to_s.casecmp(literal) != 0 }
    # Actions' contains() on an array: some element equal to the item, case-insensitively.
    list_ok = list_clauses.all? do |variable, path|
      raw = vars[variable].to_s
      # startsWith(vars.X, '[') guards the parse: only an array is ever consulted.
      next true unless raw.start_with?("[")

      JSON.parse(raw).none? { |entry| entry.to_s.casecmp(payload.dig(*path.split(".")).to_s).zero? }
    end
    literal_ok && list_ok
  end

  test "the agent App's bot is not closed, whatever its author association" do
    %w[NONE CONTRIBUTOR FIRST_TIME_CONTRIBUTOR].each do |association|
      refute closes?(login: AGENT_BOT, association: association), "closed #{AGENT_BOT} (#{association})"
    end
  end

  test "the exemption is exactly two logins: Dependabot and the agent App's bot" do
    exempt = clauses.select { |path, _| path == "github.event.pull_request.user.login" }.map(&:last)

    assert_equal [ "dependabot[bot]", AGENT_BOT ].sort, exempt.sort
    assert_equal [ [ LIST_VARIABLE, "github.event.pull_request.user.login" ] ], list_clauses
    outside_list = all_clauses.reject { |clause| LIST_CLAUSE.match?(clause) }.join(" && ")
    refute_match(/endsWith|startsWith|contains|\.type\b/, outside_list,
      "the exemption must name logins, not match a class of account")
  end

  test "a further agent App bot listed in the repository variable is not closed; nothing else is exempted by it" do
    vars = { LIST_VARIABLE => '["second-agent[bot]"]' }

    refute closes?(login: "second-agent[bot]", association: "NONE", vars: vars)
    refute closes?(login: "Second-Agent[bot]", association: "NONE", vars: vars)
    assert closes?(login: "second-agent", association: "NONE", vars: vars), "the bare slug is a user, not the App"
    assert closes?(login: "second-agent[bot]x", association: "NONE", vars: vars)
    assert closes?(login: "agent[bot]", association: "NONE", vars: vars)
    assert closes?(login: "second-agent[bot]", association: "NONE"), "unset means no further bot"
    # A JSON string would turn contains() into a substring match; it is never read.
    assert closes?(login: "agent[bot]", association: "NONE", vars: { LIST_VARIABLE => '"second-agent[bot]"' })
    assert closes?(login: "second-agent[bot]", association: "NONE", vars: { LIST_VARIABLE => "second-agent[bot]" })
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
