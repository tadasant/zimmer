# frozen_string_literal: true

require "test_helper"

# The app writes into a session's directories only through SessionUid::PathGuard (which
# RealFileSystemAdapter uses) or as the session. A plain File or FileUtils call follows
# whatever the session put at that path, with the app's capabilities.
#
# Nothing can tell from the source whether a path is in a session's directory, so this
# holds every file that changes the disk directly to a list: what it writes, why that is
# not a session's, and how many such lines it has. A new one fails here. Use PathGuard or
# the file system adapter, or, for a path no session controls, add it with its reason.
class SessionUidDirectWritesTest < ActiveSupport::TestCase
  DIRECT_WRITE = /
    \bFile\.(?:write|binwrite|rename|symlink|link|l?chmod|l?chown|truncate|delete|unlink|mkfifo|utime)\b(?!\?) |
    \bFile\.(?:open|new)\(.*(?:,\s*["'][wa]|WRONLY|RDWR|CREAT) |
    \bFileUtils\.(?!pwd|cd|compare)\w+ |
    \bDir\.(?:mkdir|rmdir|unlink|delete)\b |
    \bIO\.(?:write|binwrite|copy_stream)\b |
    \bPathname.*\.(?:write|binwrite|delete|mkpath|rmtree)\b
  /x

  # file => [ lines that write directly, what they write ]
  ALLOWED = {
    "app/jobs/runtime_login_job.rb" => [ 1, "a login's own temporary directory" ],
    "app/jobs/transcript_archive_job.rb" => [ 9, "the transcript archive" ],
    "app/models/claude_account.rb" => [ 2, "the app's own Codex login" ],
    "app/services/air_catalog_service.rb" => [ 2, "the rewritten catalog config, under the app's tmp" ],
    "app/services/air_prepare_service.rb" => [ 21, "the AIR CLI's install directory and its lock, and a config under the app's tmp" ],
    "app/services/cache_clear_service.rb" => [ 1, "the app's own npm and pip caches" ],
    "app/services/claude_cli_adapter.rb" => [ 2, "/dev/null, and the warm process pool's stdout log" ],
    "app/services/claude_credential_store.rb" => [ 4, "entries of a per-session root itself, in a directory no session can swap" ],
    "app/services/claude_session_config_directory.rb" => [ 3, "a per-session root itself, and the link the app makes in it" ],
    "app/services/clone_artifact_service.rb" => [ 1, "the preserved artifacts of an archived clone, outside every clone" ],
    "app/services/codex_mcp_credential_writer.rb" => [ 4, "the app's own Codex home" ],
    "app/services/codex_runtime_adapter.rb" => [ 1, "/dev/null" ],
    "app/services/git_clone_service.rb" => [ 1, "a new clone's root, before any session has it" ],
    "app/services/github_app_credential_file.rb" => [ 6, "entries of a per-session root itself, opened O_EXCL | O_NOFOLLOW" ],
    "app/services/github_tokens.rb" => [ 1, "a gh directory under the app's tmp" ],
    "app/services/live_conversations/claude_client.rb" => [ 2, "a temporary directory of the call's own" ],
    "app/services/native_claude_print_runner.rb" => [ 2, "a temporary directory of the call's own" ],
    "app/services/npx_install_pool.rb" => [ 16, "the install pool, and the npm cache of a session that runs as the app's own user" ],
    "app/services/operator_ssh_key_provisioner.rb" => [ 6, "the app's own ~/.ssh" ],
    "app/services/pi_runtime_adapter.rb" => [ 1, "/dev/null" ],
    "app/services/real_file_system_adapter.rb" => [ 3, "cp_r, which a fork does not use under per-session uids (SessionUid::CloneCopy)" ],
    "app/services/session_attachment_storage.rb" => [ 1, "a per-session root itself" ],
    "app/services/session_memory_cgroup.rb" => [ 12, "the cgroup file system" ],
    "app/services/session_scratch_directory.rb" => [ 1, "a per-session root itself" ],
    "app/services/session_secrets_directory.rb" => [ 7, "the secrets directory, which no session's uid is given" ],
    "app/services/session_temp_directory.rb" => [ 3, "the temporary base, proved to be the app's own" ],
    "app/services/session_uid/clone_copy.rb" => [ 1, "the fork's new root, before its session has it" ],
    "app/services/session_uid/lockdown.rb" => [ 2, "modes of the app's own directories" ],
    "app/services/session_uid/path_guard.rb" => [ 11, "the guard itself" ],
    "app/services/session_uid/prepare_stage.rb" => [ 10, "the stage, and AIR's manifest, both the app's" ],
    "app/services/session_uid/sandbox.rb" => [ 13, "the app's links to a session's logs, and per-session roots still the app's" ],
    "app/services/token_usage_backfill_service.rb" => [ 1, "links in a temporary directory of the app's" ],
    "app/services/transcript_archive_splicer.rb" => [ 1, "the transcript archive" ],
    "app/services/transcript_archive_staging.rb" => [ 6, "the transcript archive's staging directory" ],
    "app/services/transcript_directory_reaper.rb" => [ 1, "entries of the app's shared transcript directory" ],
    "app/services/warm_clone_pool.rb" => [ 8, "pooled clones, which no session has had" ],
    "app/services/warm_process_pool.rb" => [ 13, "the warm pool, which stands down where its sessions would be isolated" ],
    "app/services/warm_process_pool/entry.rb" => [ 2, "the warm pool, as above" ],
    "config/environments/staging.rb" => [ 2, "the rewritten catalog config, under the app's tmp" ],
    "lib/schema_verify_task.rb" => [ 1, "a developer task's report" ],
    "lib/tasks/clones.rake" => [ 1, "a developer task's destination" ]
  }.freeze

  def direct_writes
    Dir[Rails.root.join("{app,lib,config}/**/*.{rb,rake}")].to_h do |path|
      lines = File.readlines(path).count { |line| !line.lstrip.start_with?("#") && !line.include?("PathGuard.") && line.match?(DIRECT_WRITE) }
      [ path.delete_prefix("#{Rails.root}/"), lines ]
    end.select { |_file, lines| lines.positive? }
  end

  test "every direct write is one no session's path can reach" do
    assert_equal ALLOWED.transform_values(&:first).sort.to_h, direct_writes.sort.to_h,
      "a direct write was added or removed. In a session's directory it must go through " \
      "SessionUid::PathGuard or the file system adapter; see this test's comment"
  end

  test "the pattern sees the ways a write is spelled" do
    [ 'File.write(path, "x")', 'File.open(path, "w") { }', "File.open(path, File::WRONLY | File::CREAT)", "FileUtils.mkdir_p(dir)",
      "FileUtils.rm_rf(dir)", "File.symlink(a, b)", "Dir.mkdir(dir)", "File.delete(path)" ].each { |line| assert_match DIRECT_WRITE, line }
    [ "File.read(path)", "File.open(path)", "File.symlink?(path)", "SessionUid::PathGuard.write(path, x)", "file_system.write(path, x)" ].each { |line| refute_match DIRECT_WRITE, line }
  end
end
