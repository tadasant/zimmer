# frozen_string_literal: true

module Github
  # Links a pull request to the session that opened it by asking GitHub, when the
  # transcript could not say.
  #
  # TranscriptHooks::GithubPrUrlHook records a PR by reading its URL out of what the
  # session's create printed. That fails whenever the URL never reaches the
  # transcript, and since `gh` 2.106.0 that is an ordinary shape: `gh pr create`
  # prints the URL and then a seven-line `gh event listen` hint on stderr, so the
  # long-standing idiom `gh pr create ... 2>&1 | tail -2` keeps two lines of hint
  # and drops the URL. Session https://zimmer.tadasant.com/sessions/31733 opened
  # tadasant/zimmer#1689 exactly that way and had nothing recorded for five hours,
  # so the merge poller could not tell it about the merge and a voice approval
  # was refused with "This session has no PR."
  #
  # No amount of transcript reading recovers a URL that was never printed, so this
  # asks GitHub instead: **which PRs have, as their head, a branch this session
  # pushed, and were opened after this session existed.** The branches come from
  # two places, both local and cheap:
  #
  #   - the `--head` of a create the hook saw run and print no URL
  #     (`github_pr_unresolved_creates`, written by the hook), and
  #   - the branch the session's clone has checked out, which catches the creates
  #     the hook cannot see at all — a wrapper script, a subagent. Only when the
  #     clone's reflog says the branch was created there from the base branch
  #     (`git checkout -b`), so a branch the session merely checked out — a
  #     teammate's, `develop`, a `gh pr checkout` — is not read as one it pushed.
  #
  # The session's base branch and the usual default names are never asked about:
  # every PR in a repo targets them, and none of those is evidence of anything.
  #
  # Four guards keep this from adopting someone else's PR, which is the opposite
  # failure (#214) and the one GithubPrUrlHook is built around:
  #
  #   - **Opened after the session was created.** A session that checks out an
  #     existing PR's branch to fix it does not become that PR's owner.
  #   - **Recorded by no other session.** If another session's transcript already
  #     shows it opening the PR, that session holds it.
  #   - **The session's own repository only.** The lookup is `--repo` the clone's
  #     own remote, and a PR from a fork (`isCrossRepository`) is refused, so a
  #     branch name shared with another repository cannot reach in.
  #
  # Every link is written to the session's timeline, so a PR attached this way is
  # never attached silently.
  class SessionPrReconciler
    LOOKUP_TIMEOUT = 20
    # A cap on how many branches one pass asks about. A session pushes one or two;
    # anything beyond this is not worth a GitHub call each.
    MAX_BRANCHES = 5
    # Clock skew between Zimmer and GitHub. A PR cannot be opened before the
    # session that opened it exists, but the two clocks are not the same clock.
    CREATED_AT_SKEW = 2.minutes

    # Never evidence of a session's own PR: every PR targets one of these.
    BASE_BRANCH_NAMES = %w[main master HEAD].freeze

    UNRESOLVED_CREATES_KEY = "github_pr_unresolved_creates"

    LINKED_LOG_PREFIX = "[GitHub] Linked"

    # @param session [Session]
    # @return [Array<String>] the PR URLs newly linked to the session
    def self.call(session)
      new(session).call
    end

    def initialize(session)
      @session = session
    end

    def call
      return [] if session.status_summary_fork?

      repo = session_repo
      return [] if repo.nil?

      candidates = candidate_branches.flat_map { |branch| prs_on_branch(repo, branch) }
      urls = candidates.select { |pr| opened_during_session?(pr) }.map { |pr| pr["url"] }.uniq
      urls.reject! { |url| recorded_by_another_session?(url) }

      link!(urls)
    rescue => e
      Rails.logger.error "[Github::SessionPrReconciler] Session #{session.id}: #{e.class}: #{e.message}"
      []
    end

    # The branches worth asking GitHub about, most specific first.
    #
    # @return [Array<String>]
    def candidate_branches
      unresolved = (session.custom_metadata&.dig(UNRESOLVED_CREATES_KEY) || {}).values
      heads = unresolved.filter_map { |create| create["head"] if create.is_a?(Hash) }

      (heads + [ clone_branch ])
        .compact
        .map(&:strip)
        .reject { |branch| branch.empty? || base_branch?(branch) }
        .uniq
        .first(MAX_BRANCHES)
    end

    private

    attr_reader :session

    def base_branch?(branch)
      BASE_BRANCH_NAMES.include?(branch) || branch == session.branch
    end

    # The branch the session's clone has checked out, when the clone itself
    # created it from the base branch — or nil: no clone to ask (archived and
    # cleaned up, or never cloned), a detached HEAD, or a branch that came from
    # anywhere else.
    def clone_branch
      dir = session.metadata&.dig("working_directory").presence || session.metadata&.dig("clone_path").presence
      return nil if dir.nil? || !File.directory?(dir)

      branch = git(dir, "symbolic-ref", "--quiet", "--short", "HEAD")
      return nil if branch.nil?

      branch if created_here_from_base?(git(dir, "reflog", "show", "--format=%gs", "refs/heads/#{branch}"))
    rescue => e
      Rails.logger.warn "[Github::SessionPrReconciler] Session #{session.id}: could not read the clone's branch: #{e.message}"
      nil
    end

    # Whether a branch's reflog opens with its creation from the base branch:
    # `git checkout -b x` writes "branch: Created from HEAD", `git branch x main`
    # writes "branch: Created from main". A branch made from a remote-tracking ref
    # (`git checkout x` of someone's pushed branch) names that ref instead, and a
    # `gh pr checkout` writes a fetch, not a creation.
    def created_here_from_base?(reflog)
      first = reflog.to_s.lines.last.to_s.strip
      origin = first[/\Abranch: Created from (.+)\z/, 1]
      return false if origin.nil?

      base = session.branch.presence || "main"
      [ "HEAD", base, "origin/#{base}", "refs/heads/#{base}", "refs/remotes/origin/#{base}" ].include?(origin)
    end

    def git(dir, *args)
      stdout, _stderr, status = BoundedSubprocess.run([ "git", "-C", dir, *args ], timeout: 10)
      status&.success? ? stdout.to_s.strip.presence : nil
    end

    # The PRs whose head is +branch+ on +repo+, in any state: a PR that was opened
    # and merged before this pass ran is still the session's PR.
    def prs_on_branch(repo, branch)
      command = [
        "gh", "pr", "list", "--repo", repo, "--head", branch, "--state", "all",
        "--json", "url,createdAt,headRefName,isCrossRepository", "--limit", "10"
      ]
      result = GithubCli.run(command, timeout: LOOKUP_TIMEOUT)

      unless result.success?
        Rails.logger.warn "[Github::SessionPrReconciler] gh pr list failed for #{repo}@#{branch}: #{result.failure_description}"
        return []
      end

      prs = JSON.parse(result.stdout.presence || "[]")
      return [] unless prs.is_a?(Array)

      # `--head` is a filter GitHub applies, but the answer is checked rather than
      # trusted: adopting a PR on some other branch is the failure this guards.
      # `--head` matches the branch name alone, so a fork's same-named branch would
      # pass it; the session pushes to its own repository, never a fork's.
      prs.select do |pr|
        pr.is_a?(Hash) && pr["headRefName"] == branch && pr["isCrossRepository"] == false && pr["url"].is_a?(String)
      end
    rescue JSON::ParserError => e
      Rails.logger.warn "[Github::SessionPrReconciler] Unparseable gh pr list output for #{repo}@#{branch}: #{e.message}"
      []
    end

    def opened_during_session?(pr)
      opened_at = Time.zone.parse(pr["createdAt"].to_s)
      opened_at.present? && opened_at >= session.created_at - CREATED_AT_SKEW
    rescue ArgumentError
      false
    end

    def recorded_by_another_session?(url)
      Session.where.not(id: session.id)
             .where("custom_metadata -> 'github_pull_request_urls' @> ?::jsonb", [ url ].to_json)
             .exists?
    end

    # Append under a row lock. GithubPrUrlHook takes the same lock for its own
    # append, so neither writer can put back a list that is missing the other's URL.
    def link!(urls)
      return [] if urls.empty?

      added = []
      session.with_lock do
        metadata = session.custom_metadata || {}
        existing = Array(metadata["github_pull_request_urls"])
        added = urls - existing
        next if added.empty?

        timestamps = (metadata["github_pr_tracking_started_at"] || {}).dup
        now = Time.current.iso8601
        added.each { |url| timestamps[url] ||= now }

        session.merge_custom_metadata!(
          "github_pull_request_urls" => existing + added,
          "github_pr_tracking_started_at" => timestamps
        )
      end

      added.each do |url|
        session.logs.create!(
          level: "info",
          content: "#{LINKED_LOG_PREFIX} #{url} to this session: GitHub shows it opened from a branch this " \
                   "session pushed, after the session started. The transcript never showed its URL."
        )
      end
      Rails.logger.info "[Github::SessionPrReconciler] Session #{session.id}: linked #{added.join(', ')}" if added.any?
      added
    end

    # `owner/repo` of the session's own remote, or nil when it is not on GitHub.
    def session_repo
      git_root = session.git_root.to_s
      match = git_root.match(%r{github\.com[/:]([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?\z})
      match && match[1]
    end
  end
end
