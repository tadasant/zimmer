# frozen_string_literal: true

module Github
  # The branch a session's clone has checked out, when the clone itself created
  # it from the session's base branch. That is the one local fact that says
  # "this session made this branch", which is what Github::SessionPrReconciler
  # needs before asking GitHub for a PR opened from it.
  #
  # Answers nil when there is no clone to ask (archived and cleaned up, or never
  # cloned), on a detached HEAD, and for a branch that came from anywhere else —
  # a teammate's branch checked out from the remote, `develop`, a `gh pr
  # checkout`. Never raises: it is one input to a backstop.
  class SessionCloneBranch
    GIT_TIMEOUT = 10

    # @param session [Session]
    def initialize(session)
      @session = session
    end

    # @return [String, nil]
    def call
      dir = @session.working_directory
      return nil if !dir.is_a?(String) || !File.directory?(dir)
      # git would run as the app in a tree the session wrote. The next turn hands it over.
      return nil if SessionUid.clone_awaiting_handover?(@session, @session.clone_root.presence || dir)

      branch = git(dir, "symbolic-ref", "--quiet", "--short", "HEAD")
      return nil if branch.nil?

      branch if created_here_from_base?(git(dir, "reflog", "show", "--format=%gs", "refs/heads/#{branch}"))
    rescue => e
      Rails.logger.warn "[Github::SessionCloneBranch] Session #{@session.id}: could not read the clone's branch: #{e.message}"
      nil
    end

    private

    # Whether a branch's reflog opens with its creation from the base branch:
    # `git checkout -b x` writes "branch: Created from HEAD", `git branch x main`
    # writes "branch: Created from main". A branch made from a remote-tracking ref
    # (`git checkout x` of someone's pushed branch) names that ref instead, and a
    # `gh pr checkout` writes a fetch, not a creation.
    def created_here_from_base?(reflog)
      first = reflog.to_s.lines.last.to_s.strip
      origin = first[/\Abranch: Created from (.+)\z/, 1]
      return false if origin.nil?

      base = @session.branch.presence || "main"
      [ "HEAD", base, "origin/#{base}", "refs/heads/#{base}", "refs/remotes/origin/#{base}" ].include?(origin)
    end

    def git(dir, *args)
      stdout, _stderr, status = BoundedSubprocess.run([ "git", "-C", dir, *args ], timeout: GIT_TIMEOUT)
      status&.success? ? stdout.to_s.strip.presence : nil
    end
  end
end
