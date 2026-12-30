# frozen_string_literal: true

require "fileutils"
require "open3"
require "path_sanitizer"

# Service for forking a session at a specific message in the conversation.
#
# Forking creates a new session that is a "carbon copy" of the source session
# up to and including the specified message index. The new session:
# - Has a new clone directory (copy of the source clone's git state — or, for a
#   caller that passes `scaffold_missing_clone` and whose fork does not read the
#   tree, an empty directory when the source clone is already gone)
# - Has a new session_id UUID for Claude CLI
# - Has a truncated transcript containing only messages up to the fork point
# - Starts in needs_input status, ready for user to provide a new prompt
#
# This enables exploring alternative conversation branches without affecting
# the original session.
#
# @example
#   result = ForkSessionService.call(
#     source_session: session,
#     message_index: 5,
#     file_system: RealFileSystemAdapter.new
#   )
#   if result.success?
#     redirect_to result.forked_session
#   else
#     flash[:alert] = result.error
#   end
class ForkSessionService
  include DatabaseRetry

  # Result object returned by the service.
  #
  # `source_clone_discarded` marks the one failure here that is not a fault: the
  # source session reached the trash and `DeferredCloneCleanupJob` deleted the
  # clone this fork was copying. Callers that fork on a session's behalf rather
  # than at a user's request (SessionStatusSummaryGenerator) read it to skip
  # quietly, instead of recording a failure about work that is moot.
  Result = Struct.new(:success?, :forked_session, :error, :source_clone_discarded, keyword_init: true)

  # Waits between clone-copy attempts. Their count is the retry budget: three
  # attempts, ~2.5s of backoff in the worst case.
  #
  # The budget is deliberately small, because a retry is not free — each one
  # re-walks the whole tree, and a user-initiated fork runs inside the request
  # that asked for it. A longer ladder would turn a fork that cannot be made
  # into a request that hangs. It rides out a tree being written to, not a tree
  # being rebuilt: a copy racing a `bundle install` that runs for half a minute
  # can still exhaust the budget and fail, loudly, which is the right outcome.
  COPY_RETRY_DELAYS = [ 0.5, 2.0 ].freeze

  # `git init` in an empty directory: instant, or wedged.
  SCAFFOLD_GIT_TIMEOUT_SECONDS = 30

  # What a fork's title is built from — see #generate_forked_title.
  FORK_TITLE_PREFIX = "Fork of "
  TITLE_OMISSION = "…"

  # The cap a generated title has to fit, read off Session's own validator
  # rather than restated here: a change to the model's limit must not leave this
  # service composing titles the model then rejects, which fails the fork
  # deterministically. It reads the `maximum` off every length validator on
  # :title and takes the smallest, so a context-scoped one narrows the budget
  # too; nil means no length validator declares a maximum, and nothing is
  # truncated.
  def self.title_length_limit
    Session.validators_on(:title)
      .select { |validator| validator.is_a?(ActiveModel::Validations::LengthValidator) }
      .filter_map { |validator| validator.options[:maximum] }
      .min
  end

  attr_reader :source_session, :message_index, :file_system, :extra_metadata, :copy_exclusions,
              :scaffold_missing_clone, :copy_source_tree

  # @param extra_metadata [Hash] merged into the forked session's metadata at
  #   CREATE time. Callers that need the fork classified from its very first
  #   commit must use this rather than updating it afterwards: `Session`'s
  #   after_create_commit broadcasts a card to every open dashboard, and it has
  #   already fired by the time an update could add the marker.
  # @param copy_exclusions [Array<String>] fnmatch patterns, relative to the
  #   clone root, to leave out of the copied clone. Empty by default: a
  #   user-initiated fork is a working session and wants the tree it forked.
  #   Whatever a caller passes is unioned with `NonRelocatableClonePaths`, which
  #   every fork sheds — a directory that hard-codes the source clone's own path
  #   is not a warm cache in a clone at a different path, it is a stale one.
  # @param scaffold_missing_clone [Boolean] when the source clone is gone, give
  #   the fork an empty working directory instead of failing. Off by default,
  #   and only for callers whose fork does not read the tree — see
  #   #scaffold_clone.
  # @param copy_source_tree [Boolean] whether the fork gets a copy of the source
  #   clone at all. On by default: a user-initiated fork is a working session
  #   and wants the tree it forked. Off for a fork that never reads the tree,
  #   which then gets a scaffolded empty working directory whether or not the
  #   source is still on disk — see #scaffold_clone?. Copying a tree nobody
  #   opens is not free: it is a per-file recursive walk of a live working tree,
  #   it runs inline on the caller's thread, and it has no timeout, so on a
  #   two-thread queue two of them are the whole lane (zimmer#771).
  def initialize(source_session:, message_index:, file_system: nil, extra_metadata: {}, copy_exclusions: [],
                 scaffold_missing_clone: false, copy_source_tree: true)
    @source_session = source_session
    @message_index = message_index
    @file_system = file_system || RealFileSystemAdapter.new
    @extra_metadata = extra_metadata || {}
    @copy_exclusions = copy_exclusions || []
    @scaffold_missing_clone = scaffold_missing_clone
    @copy_source_tree = copy_source_tree
    # Set by the paths that can end on a missing source clone — see
    # #archived_source_session? — and carried out on the Result.
    @source_clone_discarded = false
    # Whether this fork's clone was scaffolded rather than copied. Recorded on
    # the fork's metadata so an operator reading an oddly-empty clone knows it
    # was made that way on purpose.
    @clone_scaffolded = false
    @logger = StructuredLogger.new({ session_id: source_session.id, service: "ForkSessionService" })
  end

  # The transcript as this service sees it: one JSON object per line, with blank
  # and unparseable lines dropped. `message_index` is an index into THIS, not
  # into the raw line count — see #validate_inputs, which bounds it against this
  # length, and #truncate_transcript, which slices it.
  #
  # Exposed because a caller computing a fork point from a session's line count
  # is computing it in the wrong index space: one blank line anywhere puts the
  # last raw index out of range.
  def self.parsed_messages(transcript)
    return [] if transcript.blank?
    return transcript if transcript.is_a?(Array)

    transcript.lines.filter_map do |line|
      JSON.parse(line.strip)
    rescue JSON::ParserError
      nil
    end
  end

  def self.call(...)
    new(...).call
  end

  def call
    # Validate inputs
    validation_error = validate_inputs
    return failure(validation_error) if validation_error

    # Parse and truncate transcript
    truncated_transcript = truncate_transcript
    return failure("Failed to truncate transcript") unless truncated_transcript

    # Create new clone directory
    new_clone_path = create_forked_clone
    return failure("Failed to create forked clone directory") unless new_clone_path

    # Generate new session_id for Claude CLI
    new_session_id = SecureRandom.uuid

    # Calculate new working directory
    new_working_directory = calculate_working_directory(new_clone_path)

    # Create new session record
    forked_session = create_forked_session(
      new_clone_path: new_clone_path,
      new_working_directory: new_working_directory,
      new_session_id: new_session_id,
      truncated_transcript: truncated_transcript
    )
    unless forked_session
      # The clone was copied in full before this point, and no record was
      # written to claim it — so nothing but OrphanCloneFilesystemCleanupJob's
      # 48h sweep would ever collect it.
      discard_partial_clone(new_clone_path)
      return failure("Failed to create forked session record")
    end

    # The fork's tree is a copy of one a session wrote, `.git/config` included. Under
    # per-session uids it goes to the fork's own uid here, before anything below (or an
    # archive of a fork that never ran) runs git in it.
    begin
      SessionUid.hand_over_clone!(forked_session, new_clone_path)
    rescue StandardError => e
      @logger.error("Could not hand the fork's clone to its session", error: e.message)
      cleanup_on_failure(forked_session, new_clone_path)
      return failure("Could not hand the fork's clone to its session: #{e.message}")
    end

    # Generate the fork's MCP configuration — AFTER the fork record exists, because
    # it has to be generated FOR the fork.
    #
    # It is needed at all because the source clone's `.mcp.json` may reference old
    # paths, a resumed fork does not regenerate its own config, and without it the
    # fork has no MCP servers.
    #
    # It has to name the FORK, and until #400 it named the source. This ran from
    # inside #create_forked_clone, before the fork record existed, so the only
    # session it could be handed was the source — and everything AIR writes into
    # the fork's clone is written for whichever session it is given: the
    # `session_id` stamped onto the injected Zimmer MCP server's URL, the runtime
    # system-prompt file, and AirPrepareService's stale-skill scrub, which
    # `update_column`s `catalog_skills` on the session it was passed.
    #
    # The stamp is the one that bites. `RuntimeConfigPostProcessor#with_session_id`
    # leaves a `session_id` already on the URL alone, so a hand-pointed entry keeps
    # pointing where it was aimed, and used to leave the source's own stamp alone with
    # it. (It re-stamps one naming the session this was forked from.)
    # The fork therefore ran with a connection that identified it, to Zimmer, as the
    # source session: `Mcp::Context#self_session_id` was the source's id, so every
    # self-management tool it called defaulted to the source, and the archive guard
    # that refuses one session archiving another's live turn read it as the source
    # archiving itself and stood down. That is the connection behind the #400
    # incident.
    generate_mcp_config(forked_session, new_working_directory)

    # Write truncated transcript to the new location. :skipped (a runtime with no
    # single-file resume path, or a transcript with no conversation to resume
    # into) is not a failure — only :failed is.
    write_transcript_result = write_transcript_file(
      forked_session: forked_session,
      new_working_directory: new_working_directory,
      truncated_transcript: truncated_transcript
    )
    if write_transcript_result == :failed
      # Cleanup on failure
      cleanup_on_failure(forked_session, new_clone_path)
      return failure("Failed to write transcript file")
    end

    # Log success
    @logger.info("Session forked successfully",
      source_session_id: source_session.id,
      forked_session_id: forked_session.id,
      message_index: message_index,
      transcript_lines: truncated_transcript.lines.count
    )

    Result.new(success?: true, forked_session: forked_session)
  rescue => e
    @logger.error("Failed to fork session", error: e.message, backtrace: e.backtrace&.first(5))
    failure("Failed to fork session: #{e.message}")
  end

  private

  # Every unsuccessful exit, so the classification below rides out on all of them
  # rather than on the two that happen to set it.
  def failure(error)
    Result.new(success?: false, error: error, source_clone_discarded: @source_clone_discarded)
  end

  def validate_inputs
    # Source session must exist and have a transcript
    # `transcript_present?`, not `transcript.blank?`: the question is whether there
    # is a conversation at all, and the row answers it without reassembling one.
    return "Source session has no transcript" unless source_session.transcript_present?
    if source_session.transcript_purged?
      return "Source session's transcript is in object storage; restore it (restore_transcript) before forking"
    end

    # Before the clone is copied. Session validates it again when the fork's row is written.
    return SessionUid.refusal_message(source_session.agent_runtime) if SessionUid.runtime_refused?(source_session.agent_runtime)
    return NoBuiltinTools.refusal_message(source_session) if NoBuiltinTools.refused?(source_session)

    clone_error = validate_source_clone
    return clone_error if clone_error

    # Parse transcript and validate message_index
    parsed = parse_transcript
    return "Failed to parse transcript" if parsed.nil?
    return "Message index #{message_index} is out of range (transcript has #{parsed.length} messages)" if message_index < 0 || message_index >= parsed.length

    nil # No error
  end

  # A source clone this fork can be built from — unless the caller has said it
  # does not need one, in which case a missing clone is a scaffold rather than a
  # failure and there is nothing here to check.
  def validate_source_clone
    return nil if scaffold_missing_clone

    # Source session must have clone metadata
    source_clone_path = source_session.clone_root
    return "Source session has no clone path" if source_clone_path.blank?

    # Clone must exist. It can already be gone for the benign reason below, when
    # the cleanup of an archived session's clone finishes before the fork starts
    # rather than during its copy.
    unless file_system.directory?(source_clone_path)
      @source_clone_discarded = archived_source_session?
      return "Source clone directory does not exist"
    end

    nil
  end

  def parse_transcript
    @parsed_transcript ||= self.class.parsed_messages(source_session.transcript)
  end

  def truncate_transcript
    parsed = parse_transcript
    return nil unless parsed

    # Keep messages from index 0 to message_index (inclusive)
    truncated = parsed[0..message_index]
    @truncated_message_count = truncated.length

    # Convert back to JSONL format
    truncated.map { |msg| JSON.generate(msg) }.join("\n") + "\n"
  rescue => e
    @logger.error("Failed to truncate transcript", error: e.message)
    nil
  end

  def create_forked_clone
    new_clone_path = generate_fork_clone_path

    file_system.mkdir_p(File.dirname(new_clone_path))
    materialize_fork_clone(new_clone_path)

    new_clone_path
  rescue => e
    @source_clone_discarded = source_clone_enoent?(e) && archived_source_session?

    if @source_clone_discarded
      # The archive pipeline won a race it is entitled to win: the tree being
      # copied was unlinked under the copy because the session it belongs to went
      # to the trash. Nothing is broken, nothing can be done, and the fork was
      # moot the moment the session was archived — so this must not page. An
      # ENOENT on a clone that should still be there still does, one line down.
      @logger.info("Abandoned a fork whose source clone the trash deleted", error: e.message)
    else
      @logger.error("Failed to create forked clone", error: e.message)
    end
    # Whatever got written before the failure belongs to nobody:
    # OrphanCloneFilesystemCleanupJob's scheduled sweep ignores anything younger
    # than its 48h threshold, so a partial clone left here sits on disk for two
    # days unless the volume comes under enough pressure to trigger that job's
    # 2h reclamation path.
    discard_partial_clone(new_clone_path)
    nil
  end

  # Fills the fork's clone directory: a copy of the source tree, or — when the
  # caller allows it and there is no source tree left — an empty one.
  #
  # The fallback inside the copy is the same case one race later. #validate_inputs
  # saw a live clone, DeferredCloneCleanupJob unlinked it during the copy, and a
  # caller that said it does not need the tree still does not need it.
  #
  # `archived_source_session?` is what keeps that narrow. An ENOENT naming a path
  # inside the source clone is ALSO what an exhausted retry budget looks like on a
  # LIVE tree being churned by its own agent — a genuine copy failure, which must
  # keep failing loudly rather than being written off as an empty scaffold. The
  # session's status is the discriminator for the same reason #archived_source_session?
  # explains: what the tree looks like mid-delete is not a fact about whether this
  # fork is in trouble.
  def materialize_fork_clone(new_clone_path)
    return scaffold_clone(new_clone_path) if scaffold_clone?

    begin
      copy_clone_directory(source_session.clone_root, new_clone_path)
    rescue Errno::ENOENT => e
      raise unless scaffold_missing_clone && source_clone_enoent?(e) && archived_source_session?

      @logger.info("Scaffolding an empty clone for a fork whose source tree vanished mid-copy", error: e.message)
      # cp_r into a surviving partial tree nests or merges rather than failing,
      # so the scaffold starts from nothing or not at all — the same
      # precondition #copy_clone_directory enforces before a retry.
      discard_partial_clone(new_clone_path)
      raise if file_system.exists?(new_clone_path)

      return scaffold_clone(new_clone_path)
    end

    # Clean up Claude-specific files that shouldn't be inherited
    # Under per-session uids #copy_tree left them out instead: the copy is not its session's
    # yet, and the paths in it are the source's doing.
    cleanup_inherited_files(new_clone_path) unless SessionUid.enabled?
  end

  # Whether this fork gets an empty working directory instead of a copy.
  #
  # Only for a fork that never reads the tree it runs in — a status-summary
  # fork answers from the conversation it was forked with and is told not to run
  # tools, so what it needs from the filesystem is a directory to be spawned in
  # and the transcript this service writes at the runtime's resume path (for a
  # runtime that has one — see #write_transcript_file). That makes
  # a summary regenerable for a session whose clone Zimmer has already reclaimed
  # — DeferredCloneCleanupJob for one archived more than the undo window ago,
  # which is every archived session an operator actually opens later, and
  # StaleCloneCleanupJob for one that failed more than a day ago.
  #
  # Such a caller says so with `copy_source_tree: false`, and then the answer
  # does not depend on the source at all. The two reasons are different in kind
  # and only one of them is about a missing tree: `scaffold_missing_clone` says
  # a tree that is *gone* must not fail the fork, while `copy_source_tree: false`
  # says a tree that is *there* must not be copied either, because nothing will
  # open it.
  def scaffold_clone?
    return true unless copy_source_tree
    return false unless scaffold_missing_clone

    source_clone_path = source_session.clone_root.to_s
    source_clone_path.blank? || !file_system.directory?(source_clone_path)
  end

  # An empty tree at the fork's clone path, with the subdirectory the session's
  # working directory points into created too — the spawn chdirs there, and a
  # working directory that does not exist fails the fork at the process rather
  # than here.
  #
  # Which branch logs is decided by WHY the tree is empty, because the two are
  # not the same event.
  #
  # A caller that asked for no copy got what it asked for, and a live source is
  # the normal thing for it to have — `info`. The other two are a scaffold
  # standing in for a copy the caller DID want, which only a caller passing both
  # `copy_source_tree: true` and `scaffold_missing_clone: true` can reach: the
  # source is archived and its tree already reclaimed (expected, `info`), or it is
  # not in the trash and the tree is gone anyway (`warn` — StaleCloneCleanupJob
  # reclaims a FAILED session's clone after 24 hours, and a day-old failed session
  # is exactly the kind an operator opens to press Regenerate).
  def scaffold_clone(new_clone_path)
    if !copy_source_tree
      @logger.info("Scaffolding an empty clone for a fork that does not copy the source tree",
        destination: new_clone_path)
    elsif archived_source_session?
      @logger.info("Scaffolding an empty clone for a fork that does not read the source tree", destination: new_clone_path)
    else
      @logger.warn("Scaffolding an empty clone for a fork of a session that is not in the trash", destination: new_clone_path)
    end

    @clone_scaffolded = true
    file_system.mkdir_p(calculate_working_directory(new_clone_path))
    initialize_scaffold_repository(new_clone_path)
  end

  # `git init`, because a bare directory is not a working tree every runtime will
  # start in. `codex exec` refuses to run outside a git repository unless it is
  # given --skip-git-repo-check, which Zimmer does not pass and should not have to:
  # every clone it has ever spawned into was a real repository, and an empty repo
  # keeps that true for a scaffold at the cost of one cheap subprocess.
  #
  # Guarded on the REAL directory rather than the adapter's, so a fork driven by a
  # test double does not reach out and create a tree on disk. Best-effort: a
  # runtime that does not care must not lose its summary because git is
  # unavailable, so a failure is logged and the fork carries on.
  def initialize_scaffold_repository(new_clone_path)
    return unless File.directory?(new_clone_path)

    _out, error, status = BoundedSubprocess.run([ "git", "init", "--quiet", new_clone_path ], timeout: SCAFFOLD_GIT_TIMEOUT_SECONDS)
    return if SubprocessStatus.success?(status)

    @logger.warn("Could not initialize a repository in a scaffolded clone", path: new_clone_path, error: error.to_s.strip)
  rescue StandardError => e
    @logger.warn("Could not initialize a repository in a scaffolded clone", path: new_clone_path, error: e.message)
  end

  def generate_fork_clone_path
    # Generate new clone path the way GitCloneService#generate_clone_path does:
    # "<repo>-<branch>-<timestamp>-<random>", with the repository name taken
    # from the git root and the branch's slashes flattened. Deriving either from
    # the source clone's directory name instead cannot be done unambiguously —
    # both halves can contain dashes ("tadasant-internal", a branch
    # "claude/fix-x") — and an unsanitized branch would nest the fork one level
    # below the clones base, where the orphan sweeps, which scan the base's
    # direct children, would never see it.
    timestamp = Time.now.to_i
    random = SecureRandom.hex(4)
    branch = source_session.branch || "main"
    repo_name = File.basename(source_session.git_root.to_s, ".git")
    safe_branch = branch.tr("/", "-")

    File.join(ClonesDirectory.base, "#{repo_name}-#{safe_branch}-#{timestamp}-#{random}")
  end

  # Copies the source clone, retrying the whole copy when a file vanishes from
  # under it.
  #
  # The source is a LIVE working tree. Its own agent process, its jobs
  # (BundleInstallJob rewrites `vendor/bundle` wholesale) and the archive
  # pipeline all keep writing to it while the copy walks it, and a recursive
  # copy enumerates a directory before it stats the entries it found — so a file
  # that disappears in between aborts the entire copy with ENOENT. That is
  # transient by construction: the next attempt enumerates a tree that no longer
  # contains the file.
  #
  # Only that case is retried. Any other errno — EACCES, ENOSPC — and an ENOENT
  # raised because the source clone itself is gone (the archive pipeline deleted
  # it) will not fix itself, and must fail on the first hit rather than spend the
  # retry budget first.
  def copy_clone_directory(source_clone_path, new_clone_path)
    attempt = 0

    # A fork's clone is at a NEW path, so anything in the source tree that
    # hard-codes the source's own path arrives broken — and, for a virtualenv,
    # broken in the way that still runs (zimmer#671).
    #
    # Detected per attempt rather than once, because a retry re-enumerates a
    # tree that has changed. That is safe for the retry accounting only because
    # `detect` swallows its own SystemCallError: a source tree vanishing during
    # the scan returns [] instead of raising an ENOENT the rescue below would
    # read as a mid-copy vanish and spend an attempt on.
    begin
      attempt += 1
      non_relocatable = NonRelocatableClonePaths.detect(
        source_clone_path, file_system: file_system, prune: copy_exclusions
      )
      exclusions = copy_exclusions | NonRelocatableClonePaths.to_patterns(non_relocatable)

      log_context = {
        source: source_clone_path,
        destination: new_clone_path,
        attempt: attempt,
        exclusions: exclusions
      }
      log_context[:non_relocatable] = non_relocatable if non_relocatable.any?
      @logger.info("Copying clone directory", **log_context)

      # Use file_system.cp_r for deep copy (allows mocking in tests)
      copy_tree(source_clone_path, new_clone_path, exclusions)
    rescue Errno::ENOENT => e
      delay = COPY_RETRY_DELAYS[attempt - 1]
      raise if delay.nil? || !retryable_copy_target?(source_clone_path, new_clone_path)

      # Deliberately .info, not .warn/.error: this is the expected cost of
      # copying a live tree, and the fork has not failed yet. The terminal case
      # still logs .error from #create_forked_clone, and still pages.
      @logger.info("Retrying clone copy after a source file vanished mid-copy",
        error: e.message,
        attempt: attempt,
        retry_in_seconds: delay
      )

      # Restart from an empty destination. This is a precondition, not a
      # courtesy: cp_r given a destination that already exists copies INTO it as
      # a subdirectory, and a pruned copy merges into it — so a retry over a
      # surviving partial tree produces a nested or stale clone rather than a
      # failure. rm_rf reports nothing when it removes only part of a tree, so
      # the check is on the result, not on the call.
      discard_partial_clone(new_clone_path)
      raise if file_system.exists?(new_clone_path)

      sleep(delay)
      retry
    end
  end

  # Under per-session uids a live source decides what the copy reads, so it is read as the
  # source session (SessionUid::CloneCopy), after the files the app wrote there since the
  # last handover have become that session's.
  def copy_tree(source_clone_path, new_clone_path, exclusions)
    return file_system.cp_r(source_clone_path, new_clone_path, exclude: exclusions) unless SessionUid.enabled?

    SessionUid.hand_over_clone!(source_session, source_clone_path, again: true)
    omit = inherited_files(source_clone_path).map { |path| path.delete_prefix("#{source_clone_path}/") }
    SessionUid::CloneCopy.call(source_clone_path, new_clone_path, exclude: exclusions, omit: omit)
  end

  # An ENOENT is only worth another attempt while both ends of the copy are
  # still there. A source clone the archive pipeline deleted, or a clones
  # directory that went away under us, will not come back.
  def retryable_copy_target?(source_clone_path, new_clone_path)
    file_system.directory?(source_clone_path) && file_system.directory?(File.dirname(new_clone_path))
  end

  # An ENOENT naming a path inside the source clone — the shape a tree being
  # deleted under the copy produces. An ENOENT from anywhere else in the fork
  # (the clones volume, the destination) is a different fault, and must not be
  # written off because the source session happens to be archived.
  def source_clone_enoent?(error)
    return false unless error.is_a?(Errno::ENOENT)

    source_clone_path = source_session.clone_root
    source_clone_path.present? && error.message.include?(source_clone_path)
  end

  # Whether the session whose clone this is has reached the trash, which is the
  # one benign reason that clone can go missing under a copy:
  # DeferredCloneCleanupJob deletes an archived session's clone.
  #
  # The SESSION's status is the ground truth here, deliberately, rather than
  # whether the clone root is still on disk. AtomicCloneRemoval renames the clone
  # aside before deleting it, and the copy walking that tree keeps resolving the
  # paths it already opened — so "is the clone root there" answers differently at
  # different instants of one deletion, for reasons that say nothing about this
  # fork. A live session is never this case: its clone going missing is a genuine
  # fault and stays loud.
  #
  # `reload` because the archive lands DURING the copy, which is the whole race:
  # the status this service was handed says nothing about it. Nothing here may
  # raise — it runs inside a rescue whose remaining job is to dispose of the
  # partial clone — and an answer we cannot get is the loud one.
  def archived_source_session?
    source_session.reload.archived?
  rescue StandardError => e
    @logger.warn("Could not tell whether a failed fork's source session is archived", error: e.message)
    false
  end

  # Removal on a path that was never created is a no-op, so this needs no guard
  # beyond having a path at all — and the destination may be a partially written
  # tree, a bare directory, or nothing.
  #
  # Atomic (AtomicCloneRemoval, #412), which strengthens the caller's
  # precondition rather than merely preserving it: the callers check
  # `file_system.exists?(new_clone_path)` afterwards because cp_r into a
  # surviving partial tree nests or merges instead of failing. A rename clears
  # the path in one step, so a delete interrupted halfway through no longer
  # leaves a partial tree at it.
  def discard_partial_clone(path)
    AtomicCloneRemoval.remove(path, file_system: file_system) if path.present?
  rescue => e
    @logger.warn("Failed to remove partial forked clone", path: path, error: e.message)
  end

  # Remove the spawn artifacts the source session's process left in the clone -
  # the new session will create its own.
  def cleanup_inherited_files(clone_path)
    inherited_files(clone_path).each do |path|
      file_system.rm_rf(path) if file_system.exists?(path)
    end
  end

  def inherited_files(clone_path)
    # The list comes from the runtime the
    # fork will be driven by, so a forked Codex session sheds codex_stderr.log and
    # codex_events.jsonl rather than a Claude filename it never writes. Shedding
    # the Codex event log is not tidiness: it names the SOURCE session's Codex
    # thread, and the transcript pipeline reads that id back (CodexEventStream),
    # so a fork that kept it would continue someone else's conversation.
    adapter_class = RuntimeRegistry.cli_adapter_class_for(source_session.agent_runtime)

    directories = [ clone_path ]
    # If there's a subdirectory, also clean up there
    directories << File.join(clone_path, source_session.subdirectory) if source_session.subdirectory.present?

    directories.flat_map { |dir| adapter_class.spawn_artifact_paths(dir) }
  end

  # Generate MCP configuration and inject skills for the forked session using AIR CLI.
  #
  # `forked_session`, never `source_session` — see the call site for what naming the
  # source cost (#400). The artifact lists are the fork's own copies of the source's,
  # so which one is read makes no difference to WHAT is prepared; it decides who the
  # prepared config says the session is.
  #
  # @param forked_session [Session] the fork this config belongs to
  # @param working_directory [String] the fork's working directory
  def generate_mcp_config(forked_session, working_directory)
    air_service = AirPrepareService.new(
      session: forked_session,
      working_directory: working_directory,
      file_system: file_system
    )
    if forked_session.mcp_servers.present? || forked_session.catalog_skills.present? || forked_session.catalog_hooks.present? || forked_session.catalog_plugins.present?
      air_service.prepare!
    else
      air_service.ensure_baseline_mcp_config!
    end

    @logger.info("AIR prepare completed for forked session",
      forked_session_id: forked_session.id,
      working_directory: working_directory,
      mcp_servers: forked_session.mcp_servers
    )
  rescue => e
    # Log the error but don't fail the fork - config can be regenerated later
    @logger.warn("Failed to run AIR prepare for forked session",
      forked_session_id: forked_session.id,
      error: e.message,
      mcp_servers: forked_session.mcp_servers
    )
  end

  # Is there a conversation in this transcript for the fork to resume into?
  #
  # A "no" settles two decisions at once: nothing is written at the fork's resume
  # path, and `runtime_started` stays off — because the copy would poison the
  # fork's freshly minted session id rather than give it anything to resume. A
  # "yes" only clears the way for them; the write can still be skipped for a
  # runtime with no single-file resume path (Codex), which is why that runtime
  # gets `runtime_started` and no file.
  #
  # Not memoized. The scan stops at the first conversation record, so asking
  # twice on a fork costs almost nothing — and a memo keyed on nothing would
  # answer a later, different transcript with this one's answer.
  def resumable_transcript?(truncated_transcript)
    RuntimeConversationPresence.conversation?(truncated_transcript, session: source_session)
  end

  def calculate_working_directory(new_clone_path)
    if source_session.subdirectory.present?
      File.join(new_clone_path, source_session.subdirectory)
    else
      new_clone_path
    end
  end

  # Returning nil has to mean "no record exists", because the caller disposes of
  # the copied clone on that answer — so the session and its two log rows are
  # written in one transaction. Without it, a log insert that fails leaves a
  # committed Session whose metadata names a clone the caller then deletes, and
  # a retried block creates a second Session for the same fork.
  def create_forked_session(new_clone_path:, new_working_directory:, new_session_id:, truncated_transcript:)
    with_db_retry do
      Session.transaction do
        # Build metadata for the new session
        # IMPORTANT: runtime_started must be set to true because we're creating a
        # transcript file with the new session_id. When the user sends their first
        # follow-up message, AgentSessionJob checks this flag to determine whether
        # to use --resume vs --session-id. Since the transcript file already exists,
        # Claude CLI MUST use --resume mode, otherwise it will fail with
        # "Session ID already in use" error.
        #
        # A runtime with no single-file resume path (Codex) gets the flag anyway,
        # and no transcript file — see #write_transcript_file. Its first follow-up
        # therefore resumes a conversation id the runtime never minted, and falls
        # through to the failed-resume recovery the poller already handles. That
        # is unchanged by routing the write through the seam: the file this used
        # to write was one `codex` never read either. #54 tracks the real fix.
        #
        # A transcript with no conversation in it is the one case where the flag
        # goes the other way: nothing is written for the fork to resume into, so
        # claiming otherwise would send its first follow-up to `--resume` against
        # a conversation that does not exist (#519).
        new_metadata = {
          "clone_path" => new_clone_path,
          "working_directory" => new_working_directory,
          "forked_from_session_id" => source_session.id,
          "forked_at_message_index" => message_index,
          "broadcast_message_count" => @truncated_message_count, # Set to transcript length to prevent replay
          "runtime_started" => resumable_transcript?(truncated_transcript) # --resume mode on first follow-up
        }.merge(extra_metadata)

        scope_root = SessionUid.scope_root(source_session)
        new_metadata[SessionUid::SCOPE_ROOT_KEY] = scope_root if scope_root.present?

        new_metadata[McpEvents::HumanCapture::METADATA_KEY] = McpEvents::HumanCapture::INCOMPLETE if McpEvents::HumanCapture.reached?(source_session)

        # An empty clone is a deliberate state, not a half-finished copy — say so
        # on the record, so anyone who finds the directory (or the fork) can tell
        # the two apart without reading this service.
        new_metadata["clone_scaffolded"] = true if @clone_scaffolded

        # The fork's clone is a copy of the source's, config file included, so the
        # record of what the token broker wrote into that file goes with it.
        # Without it a later prepare keeps the source's revoked token on Pi.
        brokered = source_session.metadata&.dig(RuntimeConfigPostProcessor::BROKERED_ENTRIES_KEY)
        new_metadata[RuntimeConfigPostProcessor::BROKERED_ENTRIES_KEY] = brokered if brokered.present?

        # The fork copies the source's server list verbatim, so it has to copy
        # the reason that list is empty too. This metadata is built from scratch
        # rather than inherited, so without carrying the marker across,
        # McpServerBackfill reads the fork's empty column as an accident and
        # restores the agent root's defaults — handing the fork exactly the
        # servers the source declined.
        if source_session.mcp_servers_explicitly_empty?
          new_metadata[Session::EXPLICIT_EMPTY_MCP_SERVERS_KEY] = true
        end

        selection, dropped = copyable_catalog_selection
        # Drift emptied the list rather than the source declining servers, but
        # the fork must not be backfilled with defaults the source never had.
        if Array(source_session.mcp_servers).any?(&:present?) && selection[:mcp_servers].empty?
          new_metadata[Session::EXPLICIT_EMPTY_MCP_SERVERS_KEY] = true
        end

        # Create the forked session
        forked_session = Session.create!(
          agent_runtime: source_session.agent_runtime,
          git_root: source_session.git_root,
          branch: source_session.branch,
          subdirectory: source_session.subdirectory,
          mcp_servers: selection[:mcp_servers],
          catalog_skills: selection[:catalog_skills],
          catalog_hooks: selection[:catalog_hooks],
          catalog_plugins: selection[:catalog_plugins],
          custom_metadata: dropped.empty? ? {} : { Session::DROPPED_UNKNOWN_CATALOG_IDS_KEY => dropped },
          config: source_session.config,
          # The fork resumes a copy of the source's conversation, so it needs the
          # room the source has: at a smaller window its first turn would be spent
          # compacting.
          auto_compact_window: source_session.auto_compact_window,
          goal: source_session.goal,
          goal_inherited: true,
          is_autonomous: source_session.is_autonomous,
          session_notes: source_session.session_notes,
          session_notes_updated_at: source_session.session_notes_updated_at,
          session_id: new_session_id,
          status: :needs_input,
          transcript: truncated_transcript,
          metadata: new_metadata,
          title: generate_forked_title
        )

        # Create a log entry for the forked session
        forked_session.logs.create!(
          content: "Session forked from session ##{source_session.id} at message #{message_index + 1}",
          level: "info"
        )

        # Also log in the source session
        source_session.logs.create!(
          content: "Session forked to session ##{forked_session.id} at message #{message_index + 1}",
          level: "info"
        )

        forked_session
      end
    end
  rescue => e
    @logger.error("Failed to create forked session record", error: e.message)
    nil
  end

  # The source's artifact selection, minus every id the catalog no longer knows
  # (zimmer#1257), plus the record of what was dropped — the source's own record
  # carried over, and anything newly dropped here added to it.
  #
  # The fork is a new row, so Session's catalog validation judges every id it
  # copies, and a source created before the catalog renamed or removed one of
  # them would fail `create!` outright. That is drift, not a caller error, so it
  # gets the same answer AirPrepareService#reconciled_catalog_selection gives the
  # source itself: drop it at WARN and tell the agent.
  #
  # Nothing is filtered when the catalog failed to load as a whole (every facade
  # empty), judged across the catalog rather than per type for the reason
  # AirPrepareService#reconciled_catalog_selection gives: one type can
  # legitimately be empty, and its stale ids would still fail validation.
  #
  # @return [Array(Hash{Symbol => Array<String>}, Hash{String => Array<String>})]
  def copyable_catalog_selection
    references = source_session.class.catalog_artifact_references
    catalog_unloaded = references.all? { |reference| reference.config.all.empty? }
    dropped = source_session.dropped_unknown_catalog_ids
    selection = references.to_h do |reference|
      requested = Array(source_session.public_send(reference.attribute)).reject(&:blank?)
      resolvable = catalog_unloaded ? requested : requested.select { |id| reference.config.exists?(id) }
      unknown = requested - resolvable
      if unknown.any?
        @logger.warn(
          "Not copying #{reference.alert_noun}(s) the catalog no longer knows into the fork",
          attribute: reference.attribute.to_s, dropped: unknown
        )
        dropped = dropped.merge(reference.attribute.to_s => (Array(dropped[reference.attribute.to_s]) | unknown))
      end
      [ reference.attribute, resolvable ]
    end
    [ selection, dropped ]
  end

  # A fork's title is the source's under a prefix — and it has to survive
  # Session's own length validation, which the source title may have spent all
  # of. A source title over 92 characters composes one over the cap, and titles
  # that long are legal and routine, so the base is truncated to whatever the
  # prefix leaves, with an ellipsis so the result still reads as the session it
  # forked.
  def generate_forked_title
    base_title = source_session.title.presence || "Session #{source_session.id}"
    limit = self.class.title_length_limit
    return "#{FORK_TITLE_PREFIX}#{base_title}" if limit.nil?

    # A cap too small to hold the prefix and an omission leaves nothing to
    # budget with, so the whole composed title is truncated instead.
    budget = limit - FORK_TITLE_PREFIX.length
    return "#{FORK_TITLE_PREFIX}#{base_title}".truncate(limit, omission: TITLE_OMISSION) if budget < TITLE_OMISSION.length

    "#{FORK_TITLE_PREFIX}#{base_title.truncate(budget, omission: TITLE_OMISSION)}"
  end

  # Write the truncated transcript to the path the FORKED session's runtime
  # resumes from. Mirrors AgentSessionJob#write_transcript_to_clone.
  #
  # The path comes from TranscriptSource#resume_transcript_path, which returns
  # nil for runtimes that cannot be restored by writing stored bytes to a single
  # deterministic path (Codex: date-partitioned, UUID-named, possibly
  # Zstandard-compressed rollouts). For those runtimes there is nothing to write,
  # and writing a Claude-shaped file the runtime will never read is worse than
  # writing nothing — so :skipped is a normal outcome, NOT a failure. A fork of a
  # Codex session must succeed.
  #
  # @param forked_session [Session] the new session, whose runtime and session_id
  #   decide the path (not the source session's)
  # @return [Symbol] :written when the transcript landed on disk, :skipped when
  #   the runtime has no single-file resume path, :failed when the write was
  #   attempted and raised
  def write_transcript_file(forked_session:, new_working_directory:, truncated_transcript:)
    # A transcript with no conversation in it must not be written at all. The
    # runtime refuses `--session-id` for an id whose file exists and `--resume`
    # for one whose file holds no message, so copying a message-free transcript
    # under the fork's freshly minted id makes that id unusable by either flag
    # before the fork has run once — which is how a fork of a session wedged by
    # #519 inherits the wedge on an id that was never used. The fork spawns fresh
    # instead (see #resumable_transcript?, which turns runtime_started off to
    # match).
    unless resumable_transcript?(truncated_transcript)
      @logger.info("Forked transcript holds no conversation; skipping transcript write so the fork's session id stays usable",
        forked_session_id: forked_session.id
      )
      return :skipped
    end

    transcript_file = TranscriptRuntime.source_for(forked_session, file_system: file_system)
      .resume_transcript_path(session: forked_session, working_directory: new_working_directory)

    if transcript_file.nil?
      @logger.info("Runtime has no single-file resume transcript path; skipping transcript write",
        agent_runtime: forked_session.agent_runtime
      )
      return :skipped
    end

    file_system.mkdir_p(File.dirname(transcript_file))

    @logger.info("Writing transcript file", path: transcript_file, lines: truncated_transcript.lines.count)

    # The stored transcript is the redacted copy; a marker inside a tool name
    # would make every request the fork sends a 400 (#1603).
    file_system.write(transcript_file, ReplayTranscriptToolNames.repair(truncated_transcript))

    :written
  rescue => e
    @logger.error("Failed to write transcript file", error: e.message)
    :failed
  end

  def cleanup_on_failure(forked_session, new_clone_path)
    # Delete the forked session if it was created
    forked_session&.destroy if forked_session&.persisted?

    # Delete the clone directory if it exists
    if new_clone_path && file_system.directory?(new_clone_path)
      AtomicCloneRemoval.remove(new_clone_path, file_system: file_system)
    end
  rescue => e
    @logger.error("Failed to cleanup after fork failure", error: e.message)
  end
end
