# frozen_string_literal: true

require "tmpdir"

# Points every per-session directory at a temp dir for the length of a test.
#
# For a test that reads or REWRITES a session's files. A test database hands out ids from
# 1, and on a host that also runs Zimmer those are directories of real sessions.
module SessionFilesSandbox
  ENVS = %w[HOME CLAUDE_SESSION_CONFIG_DIR AGENT_FILES_DIR AGENT_SCRATCH_DIR AGENT_CLONES_DIR CODEX_HOME XDG_CACHE_HOME].freeze

  def self.included(base)
    base.setup { enter_session_files_sandbox }
    base.teardown { leave_session_files_sandbox }
  end

  def enter_session_files_sandbox
    @sandboxed_env = ENVS.index_with { |key| ENV[key] }
    @home = Dir.mktmpdir
    ENVS.each { |key| ENV[key] = key == "HOME" ? @home : File.join(@home, key.downcase) }
  end

  def leave_session_files_sandbox
    @sandboxed_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    FileUtils.rm_rf(@home)
  end
end
