# frozen_string_literal: true

# Helpers for the per-session state that lives on the durable `zimmer_data`
# volume next to the clone: the scratch directory (SessionScratchDirectory), the
# Claude config directory (ClaudeSessionConfigDirectory), and prompt attachments
# (FileStorageService / ImageStorageService).
#
# Why this is grouped apart from the clone
# ----------------------------------------
# A clone is reconstructable — unarchive re-clones from the remote and replays
# preserved artifacts on top — so it is reaped as soon as the undo window
# closes. Scratch and prompt attachments have no remote to come back from: once
# deleted they are gone, and UnarchiveSessionService has nothing to restore
# them from. Archive is reversible for SessionStateMachine::TRASH_RETENTION_PERIOD,
# so this state is held for that window and reaped by EmptyTrashJob at the trash
# deadline — the same lifecycle preserved clone artifacts already get.
module DurableSessionStorage
  extend ActiveSupport::Concern

  private

  # Whether any durable side-state exists on disk for the session.
  def durable_session_storage_exists?(session_id)
    scratch_dir_exists?(session_id) || claude_config_dir_exists?(session_id) ||
      prompt_attachments_exist?(session_id) || session_home_exists?(session_id) ||
      session_temp_exists?(session_id)
  end

  # Only a session that ran under its own uid (SessionUid) has one.
  def session_home_exists?(session_id)
    Dir.exist?(SessionHomeDirectory.path_for(session_id))
  rescue ArgumentError
    false
  end

  # Likewise. Not durable, and usually gone since the archive (DeferredCloneCleanupJob).
  def session_temp_exists?(session_id)
    Dir.exist?(SessionTempDirectory.path_for(session_id))
  rescue ArgumentError
    false
  end

  def scratch_dir_exists?(session_id)
    Dir.exist?(SessionScratchDirectory.path_for(session_id))
  rescue ArgumentError
    false
  end

  # The per-session CLAUDE_CONFIG_DIR, which holds the session's mcpOAuth tokens
  # and the CLI's own conversation state. Reaped on the same lifecycle as scratch
  # — it has no remote to be restored from either.
  def claude_config_dir_exists?(session_id)
    Dir.exist?(ClaudeSessionConfigDirectory.path_for(session_id))
  rescue ArgumentError
    false
  end

  # Whether the session's SessionSecretsDirectory (SecretsOutsideClone) exists.
  def session_secrets_exist?(session_id)
    Dir.exist?(SessionSecretsDirectory.path_for(session_id))
  rescue ArgumentError
    false
  end

  def prompt_attachments_exist?(session_id)
    Dir.exist?(FileStorageService.new(session_id: session_id).session_dir) ||
      Dir.exist?(ImageStorageService.new(session_id: session_id).session_dir)
  rescue ArgumentError
    false
  end

  # Deletes the scratch directory and prompt attachments for a session.
  #
  # Both underlying cleanups swallow their own errors, so each one is confirmed
  # against the filesystem afterwards. A caller writes what this returns into a
  # durable session log; reporting a deletion that an EACCES or EBUSY quietly
  # refused would leave the bytes on disk under a log line saying they are gone.
  #
  # @return [Array<String>] human-readable descriptions of what was actually
  #   removed; empty when there was nothing on disk, or nothing could be removed.
  def cleanup_durable_session_storage(session_id)
    removed = []

    if scratch_dir_exists?(session_id)
      SessionScratchDirectory.cleanup_for(session_id)
      removed << "scratch directory deleted" unless scratch_dir_exists?(session_id)
    end

    if claude_config_dir_exists?(session_id)
      ClaudeSessionConfigDirectory.cleanup_for(session_id)
      removed << "Claude config directory deleted" unless claude_config_dir_exists?(session_id)
    end

    if prompt_attachments_exist?(session_id)
      FileStorageService.cleanup_for(session_id)
      ImageStorageService.cleanup_for(session_id)
      removed << "prompt attachments deleted" unless prompt_attachments_exist?(session_id)
    end

    if session_home_exists?(session_id)
      SessionHomeDirectory.cleanup_for(session_id)
      removed << "session home deleted" unless session_home_exists?(session_id)
    end

    if session_temp_exists?(session_id)
      SessionTempDirectory.cleanup_for(session_id)
      removed << "temporary directory deleted" unless session_temp_exists?(session_id)
    end

    if session_secrets_exist?(session_id)
      SessionSecretsDirectory.cleanup_for(session_id)
      removed << "session secrets deleted" unless session_secrets_exist?(session_id)
    end

    removed
  end
end
