# frozen_string_literal: true

require "test_helper"
require "json"
require "open3"
require "yaml"

# pr-auto-close.yml closes outsiders' pull requests. This runs the script in
# the workflow file, as it stands, under Node against a stand-in for GitHub that records
# every write (test/javascript/pr_auto_close.mjs).
#
# Closing one of our own PRs is worse than missing an outsider's, so most of this is about
# the PRs it must leave alone, each checked with every other sign pointing at an outsider.
class PrAutoCloseWorkflowTest < ActiveSupport::TestCase
  WORKFLOW = Rails.root.join(".github/workflows/pr-auto-close.yml")
  HARNESS = Rails.root.join("test/javascript/pr_auto_close.mjs")
  REPO = "tadasant/zimmer"
  AGENT_BOT = "tadasant-zimmer-agent[bot]"

  def workflow = YAML.load_file(WORKFLOW)
  def step = workflow.dig("jobs", "close", "steps").sole

  def pr(number = 7, login: "a-stranger", association: "NONE", head: "a-stranger/zimmer", title: "A change")
    { number: number, title: title, author_association: association, user: login && { login: login },
      head: { repo: head && { full_name: head } }, base: { repo: { full_name: REPO } } }
  end

  def run_script(prs, close: true, bots: "", **scenario)
    Tempfile.create([ "pr-auto-close", ".js" ]) do |file|
      file.write(step.dig("with", "script"))
      file.flush
      output, errors, status = Open3.capture3(
        { "CLOSE" => close.to_s, "AGENT_APP_BOT_LOGINS" => bots }, "node", HARNESS.to_s, file.path,
        stdin_data: { prs: Array.wrap(prs), **scenario }.to_json
      )
      assert_predicate status, :success?, errors
      JSON.parse(output)
    end
  end

  def assert_left_open(prs, **options)
    did = run_script(prs, **options)
    assert_empty did["closed"], options.inspect
    assert_empty did["commented"], options.inspect
    did
  end

  test "an outsider's PR gets the comment and is closed" do
    %w[NONE CONTRIBUTOR FIRST_TIMER FIRST_TIME_CONTRIBUTOR MANNEQUIN].each do |association|
      did = run_script(pr(association: association))
      assert_equal [ [ 7, "closed" ] ], did["closed"], association
      number, body = did["commented"].sole
      assert_equal 7, number
      assert_match(/\AHi @a-stranger, and thank you/, body)
      assert_includes body, "https://github.com/tadasant/zimmer/issues/new?template=bug_report.yml"
      assert_empty did["failures"]
      assert_equal [ { "owner" => "tadasant", "repo" => "zimmer", "state" => "open", "per_page" => 100 } ], did["listed"]
    end
    assert_equal 1, run_script(pr, permissions: { "a-stranger" => "none" })["closed"].size
  end

  test "a PR from a branch of this repository is left open, whoever its author seems to be" do
    did = assert_left_open([ pr(head: REPO), pr(8, login: "someone-elses-app[bot]", head: REPO) ])
    assert_equal [ "tadasant" ], did["asked"], "only the check that the lookup works"
  end

  test "the owner, members and collaborators are left open, from a fork too" do
    %w[OWNER MEMBER COLLABORATOR].each { |association| assert_left_open pr(association: association) }
  end

  test "somebody with write access is left open when the association does not show it" do
    %w[write admin].each { |permission| assert_left_open pr, permissions: { "a-stranger" => permission } }
  end

  test "Dependabot and the agent App's bot are left open, from a fork too" do
    [ "dependabot[bot]", AGENT_BOT, AGENT_BOT.upcase ].each { |login| assert_left_open pr(login: login) }
  end

  test "a bot in the repository variable is left open, by its exact login" do
    bots = '["second-agent[bot]"]'
    assert_left_open pr(login: "Second-Agent[bot]"), bots: bots
    [ "second-agent", "agent[bot]", "second-agent[bot]x", "tadasant-zimmer-agent" ].each do |login|
      assert_equal 1, run_script(pr(login: login), bots: bots)["closed"].size, login
    end
  end

  test "another App's bot is closed" do
    assert_equal 1, run_script(pr(login: "someone-elses-app[bot]"), permissions: { "someone-elses-app[bot]" => "none" })["closed"].size
  end

  test "a bot list that cannot be read closes nothing and fails the run" do
    [ "second-agent[bot]", '"second-agent[bot]"', "{}", '["second-agent[bot] "]', '[{"login":"second-agent[bot]"}]',
      '["app/second-agent"]', '["second-agent"]' ].each do |bots|
      assert_not_empty assert_left_open(pr, bots: bots)["failures"], bots
    end
  end

  test "an answer it does not have leaves the PR open" do
    [ 500, 403, 404 ].each do |status|
      assert_not_empty assert_left_open(pr, permissions: { "a-stranger" => status })["failures"], status
    end
    assert_equal 1, assert_left_open(pr, permissions: { "a-stranger" => "something new" })["failures"].size
    assert_equal 2, assert_left_open([ pr(association: nil), pr(8, association: "SOMETHING_NEW"), pr(9, login: nil) ])["failures"].size
    assert_not_empty assert_left_open(pr, failing: { list: 502 })["failures"]
  end

  test "a write-access lookup that does not work fails every run, with or without an outsider's PR" do
    [ 403, 404, 500, "read", "none" ].each do |answer|
      [ [], pr ].each do |prs|
        did = assert_left_open(prs, permissions: { "tadasant" => answer })
        assert_equal 1, did["failures"].size, answer
        assert_equal 1, assert_left_open(prs, close: false, permissions: { "tadasant" => answer })["failures"].size, answer
      end
    end
    assert_match(/write-access lookup is not working/, run_script([], permissions: { "tadasant" => "read" })["failures"].sole)
  end

  test "agents' own PRs, as they open them now, are left open" do
    prs = %w[NONE CONTRIBUTOR].flat_map do |association|
      [ REPO, "tadasant-zimmer-agent/zimmer" ].map { |head| pr(login: AGENT_BOT, association: association, head: head) }
    end
    assert_left_open prs, permissions: { AGENT_BOT => "none" }
    second = "second-agent[bot]"
    assert_left_open pr(login: second, association: "CONTRIBUTOR"), bots: [ second ].to_json, permissions: { second => "none" }
  end

  test "one PR that fails does not stop the others" do
    did = run_script([ pr(7, login: "one"), pr(8, login: "two") ], permissions: { "one" => 500 })
    assert_equal [ [ 8, "closed" ] ], did["closed"]
    assert_match(/#7 was left open/, did["failures"].sole)
  end

  test "a deleted fork does not make an outsider one of us" do
    assert_equal 1, run_script(pr(head: nil))["closed"].size
  end

  test "it comments once, however often the PR is reopened, and only its own comment counts" do
    body = run_script(pr)["commented"].sole.last
    ours = { user: { login: "github-actions[bot]" }, body: body }
    again = run_script(pr, comments: { "7" => [ ours ] })
    assert_empty again["commented"]
    assert_equal 1, again["closed"].size

    copied = { user: { login: "a-stranger" }, body: body }
    assert_equal 1, run_script(pr, comments: { "7" => [ copied ] })["commented"].size
  end

  test "it closes at most ten in a run, not counting the ones that failed, and lists them all" do
    prs = (1..12).map { |number| pr(number, login: "stranger-#{number}") }
    did = run_script(prs, permissions: { "stranger-1" => 500 })
    assert_equal (2..11).to_a, did["closed"].map(&:first)
    assert_equal "12 open, 10 closed.", did["log"].last
    assert_equal 20, run_script((1..25).map { |number| pr(number) }, failing: { update: 403 })["commented"].size
    assert_equal "12 open, 12 would be closed.", run_script(prs, close: false)["log"].last
  end

  test "two runs never handle PRs at once, whatever started them" do
    assert_equal({ "group" => "pr-auto-close", "cancel-in-progress" => false }, workflow["concurrency"])
    assert_nil workflow.dig("jobs", "close", "concurrency")
    assert_nil workflow.dig("jobs", "close", "if"), "no trigger is skipped"
  end

  test "listing closes nothing, and never prints a title" do
    did = assert_left_open([ pr(title: "::error::x"), pr(8, head: REPO) ], close: false)
    assert_equal [ "Would close #7 by a-stranger (NONE)", "2 open, 1 would be closed." ], did["log"]
    assert_no_match(/\.title/, step.dig("with", "script"))
  end

  test "it runs from main on a push and a schedule, lists by default when run by hand, and touches no code" do
    triggers = workflow[true]
    assert_equal %w[push schedule workflow_dispatch], triggers.keys, "pull_request_target is blocked by default"
    assert_equal({ "branches" => [ "main" ] }, triggers["push"], "never from the branch of a PR")
    assert_equal false, triggers.dig("workflow_dispatch", "inputs", "close", "default")
    assert_equal "${{ github.event_name != 'workflow_dispatch' || inputs.close }}", step.dig("env", "CLOSE")
    assert_equal({ "pull-requests" => "write" }, workflow["permissions"])
    assert_equal 3, step.dig("with", "retries"), "one bad answer from GitHub should not page"
    assert_match(%r{\Aactions/github-script@}, step["uses"], "the only step, so no checkout")
    assert_no_match(/\$\{\{/, step.dig("with", "script"), "nothing is pasted into the script")
  end
end
