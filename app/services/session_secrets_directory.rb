# frozen_string_literal: true

require "json"

# Where a session's resolved secrets live when SecretsOutsideClone is on: one
# directory per session, outside its clone, readable by the app alone.
#
#   <base>/<session id>/session.env    the session's scoped secrets (SessionEnvFile)
#   <base>/<session id>/mcp-env.json   the values behind the `${ZIMMER_MCP_*}`
#                                      placeholders in the session's MCP config
#
# The base is a sibling of the clones base (`~/.zimmer/session-secrets` in
# production), or `ZIMMER_SESSION_SECRETS_DIR`. Directories are 0700 and files
# 0600. The app reads both files when it spawns the runtime and hands their values
# to the process environment (CliSpawnEnv#load_env_file); the runtime never reads
# them itself.
#
# Under SessionUid the session runs as its own uid and this directory is not one
# of the roots SessionUid::Sandbox hands over, so the session cannot read it at
# all. Without SessionUid the agent runs as the app's own user and could read it
# by path; what changes is that a search of the working folder no longer finds it.
module SessionSecretsDirectory
  SUBDIR = "session-secrets"
  SESSION_ENV_FILENAME = "session.env"
  MCP_ENV_FILENAME = "mcp-env.json"
  DIR_MODE = 0o700
  FILE_MODE = 0o600

  module_function

  # @return [String] the parent of every per-session secrets directory
  def base
    configured = ENV["ZIMMER_SESSION_SECRETS_DIR"].presence
    return File.expand_path(configured) if configured

    File.join(File.dirname(ClonesDirectory.base), SUBDIR)
  end

  # @param session_id [Integer, String]
  # @return [String]
  # @raise [ArgumentError] if session_id is blank
  def path_for(session_id)
    raise ArgumentError, "session_id is required" if session_id.blank?

    File.join(base, session_id.to_s)
  end

  # Write one file, creating the directories 0700 and the file 0600.
  #
  # `perm:` sets the mode on a file this call creates, so it is never briefly
  # readable under the umask; the chmod covers a file that already existed.
  def write!(session_id, filename, content, file_system:)
    dir = path_for(session_id)
    file_system.mkdir_p(dir)
    file_system.chmod(DIR_MODE, base)
    file_system.chmod(DIR_MODE, dir)
    path = File.join(dir, filename)
    file_system.write(path, content, perm: FILE_MODE)
    file_system.chmod(FILE_MODE, path)
    path
  end

  # @return [String, nil] the file's content, nil when it does not exist
  def read(session_id, filename, file_system:)
    return nil if session_id.blank?

    path = File.join(path_for(session_id), filename)
    file_system.exists?(path) ? file_system.read(path).to_s : nil
  end

  def exists?(session_id, filename, file_system:)
    session_id.present? && file_system.exists?(File.join(path_for(session_id), filename))
  end

  # @return [Hash{String=>String}] the values behind the session's MCP placeholders
  def mcp_env(session_id, file_system:)
    raw = read(session_id, MCP_ENV_FILENAME, file_system: file_system)
    return {} if raw.blank?

    parsed = JSON.parse(raw)
    parsed.is_a?(Hash) ? parsed.select { |key, value| key.is_a?(String) && value.is_a?(String) } : {}
  rescue JSON::ParserError
    {}
  end

  # The values behind the placeholders a session's MCP config may already hold:
  # a fork parent's first, since a fork copies the parent's config, then the
  # session's own.
  #
  # @return [Hash{String=>String}]
  def mcp_env_on_record(session, file_system:)
    metadata = session.metadata.is_a?(Hash) ? session.metadata : {}
    [ metadata["forked_from_session_id"], session.id ].compact.reduce({}) do |values, id|
      values.merge(mcp_env(id, file_system: file_system))
    end
  end

  # @param values [Hash{String=>String}]
  def write_mcp_env!(session_id, values, file_system:)
    write!(session_id, MCP_ENV_FILENAME, "#{JSON.pretty_generate(values.sort.to_h)}\n", file_system: file_system)
  end

  # What the runtime process gets from this directory. The MCP values win over the
  # scoped secrets on a shared name: they are what the MCP config was written for.
  #
  # @return [Hash{String=>String}]
  def spawn_env(session_id, file_system:)
    session_env = read(session_id, SESSION_ENV_FILENAME, file_system: file_system)
    (session_env ? EnvFile.parse(session_env) : {}).merge(mcp_env(session_id, file_system: file_system))
  end

  # Remove a session's secrets directory. Never raises: called from cleanup paths
  # that must not fail on it.
  def cleanup_for(session_id)
    return if session_id.blank?

    path = path_for(session_id)
    FileUtils.rm_rf(path) if File.exist?(path)
  rescue StandardError => e
    Rails.logger.warn("[SessionSecretsDirectory] Failed to clean up secrets for session #{session_id}: #{e.message}")
  end
end
