# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "tmpdir"

# SessionTempDirectory — the private TMPDIR an isolated session runs with.
#
# A session under a uid of its own (SessionUid) still shares the worker's /tmp. Files it
# makes there are 0600, but their names are listed to every other session, and a tool that
# picks a fixed path locks out whichever session comes second. So each isolated session
# gets a 0700 directory its uid owns. A session left out of the flag has none and keeps
# using /tmp.
#
# Under the system's temporary directory, not the session's HOME: HOME is on the durable
# volume, and a socket path has to fit in 108 bytes. The container's replacement takes it
# away, and SessionUid::Sandbox makes it again before every spawn. DeferredCloneCleanupJob
# removes it at archive, DurableSessionStorage with the session's other directories, and
# Session#reclaim_session_directories when a row is deleted.
#
# Override the location with AGENT_SESSION_TMP_DIR.
module SessionTempDirectory
  SUBDIR = "zimmer-sessions"
  BASE_VARIABLE = "AGENT_SESSION_TMP_DIR"

  module_function

  # @return [String]
  def base
    configured = ENV[BASE_VARIABLE].presence
    return File.expand_path(configured) if configured

    File.join(Dir.tmpdir, SUBDIR)
  end

  # Whether the base is the one every Zimmer process on this machine would use.
  def default_base?
    ENV[BASE_VARIABLE].blank?
  end

  # @return [String]
  def path_for(session_id)
    raise ArgumentError, "session_id is required" if session_id.blank?

    File.join(base, session_id.to_s)
  end

  # Make the base, or prove the one that is there is the app's. Its parent is writable by
  # everyone, so unlike the other per-session bases this one could be somebody else's
  # directory or a link. Once it is the app's, /tmp's sticky bit keeps it that way.
  #
  # @raise [SystemCallError]
  def ensure_base!
    FileUtils.mkdir_p(File.dirname(base))
    begin
      Dir.mkdir(base, 0o700)
    rescue Errno::EEXIST
      nil
    end
    stat = File.lstat(base)
    unless stat.directory? && stat.uid == Process.euid
      raise Errno::EACCES, "#{base} is not a directory owned by uid #{Process.euid}"
    end

    # Traverse only, whatever the umask made of it.
    File.chmod(0o711, base) unless stat.mode & 0o777 == 0o711
  end

  # The session's directory when it is there and belongs to `uid`, else nil.
  def owned_by(session_id, uid)
    path = path_for(session_id)
    stat = File.lstat(path)
    path if stat.directory? && stat.uid == uid
  rescue SystemCallError
    nil
  end

  # Renamed before it is deleted: deleting can take a while, and a session unarchived
  # meanwhile must get a new directory, not one that is about to go. A copy an interrupted
  # delete left goes with the next cleanup, or when SessionUid.release! clears /tmp.
  def cleanup_for(session_id)
    return if session_id.blank?

    path = path_for(session_id)
    SessionUid::PathGuard.rename(path, "#{path}.deleting-#{SecureRandom.hex(4)}") if Dir.exist?(path)
    Dir.glob("#{path}.deleting-*").each { |doomed| SessionUid::PathGuard.rm_rf(doomed) }
  rescue => e
    Rails.logger.warn("[SessionTempDirectory] Failed to clean up the temporary directory of session #{session_id}: #{e.message}")
  end
end
