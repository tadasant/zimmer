# frozen_string_literal: true

require "fileutils"
require "securerandom"

# Reads and writes one GitHub App credential file (GithubAppSessionTokens).
#
# Plain Ruby with no Rails in it, so the uid boundary test
# (test/services/github_app_credential_uid_boundary_test.rb) loads this exact file in
# a container where it can run as root and as a session's uid.
#
# == Who can read the file
#
# The file takes the owner of the directory it is written into. A session's credential
# directory starts out the app's; with ZIMMER_SESSION_UID on, SessionUid::Sandbox hands
# it to the session's uid before every spawn, and from then on every rewrite (the
# refresh job's, every ten minutes) is chowned to that uid before it replaces the old
# file. So the file is always 0600 and owned by exactly the uid whose git and gh read
# it, inside a 0700 directory owned by the same uid. Another session's uid cannot
# traverse the directory, let alone read the file.
#
# Chowning to another uid needs CAP_CHOWN, which the worker holds under the flag
# (SessionUid::APP_CAPABILITIES). Without the flag the directory is the app's own and
# nothing is chowned.
module GithubAppCredentialFile
  module_function

  # Write `token` so a concurrent reader sees the old file or the new one, never a
  # partial one, and so nobody but the directory's owner can read it.
  def write(path, token)
    dir = File.dirname(path)
    FileUtils.mkdir_p(dir, mode: 0o700)
    File.chmod(0o700, dir)
    owner = File.stat(dir)
    tmp = File.join(dir, ".#{File.basename(path)}.#{SecureRandom.hex(6)}")
    File.open(tmp, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |f|
      # Through the descriptor (fchown), never the path: the directory is the session's,
      # so between a close and a path-based chown it could swap `tmp` for a symlink and
      # have the worker's CAP_CHOWN hand it any file in the container.
      f.chown(owner.uid, owner.gid) unless owner.uid == Process.euid
      f.write(token)
    end
    File.rename(tmp, path)
  ensure
    FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
  end

  # Longer than any installation token; a file bigger than this is not one.
  MAX_BYTES = 4096

  # The token in `path`, or nil. Once the directory is a session's, the session can
  # plant anything at that name, so this never follows a symlink, never blocks on a
  # FIFO (NONBLOCK, then only a regular file is read) and never reads more than
  # MAX_BYTES of a file the session made huge.
  def read(path)
    token = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
      f.stat.file? ? f.read(MAX_BYTES).to_s.strip : ""
    end
    token.empty? ? nil : token
  rescue SystemCallError, IOError
    nil
  end

  def delete(path)
    FileUtils.rm_f(path)
  end
end
