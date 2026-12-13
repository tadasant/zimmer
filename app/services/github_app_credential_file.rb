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
    File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write(token) }
    File.chown(owner.uid, owner.gid, tmp) unless owner.uid == Process.euid
    File.rename(tmp, path)
  ensure
    FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
  end

  # The token in `path`, or nil. Never follows a symlink: once the directory is a
  # session's, the session could plant one pointing at a file only the app can read.
  def read(path)
    token = File.open(path, File::RDONLY | File::NOFOLLOW, &:read).to_s.strip
    token.empty? ? nil : token
  rescue SystemCallError
    nil
  end

  def delete(path)
    FileUtils.rm_f(path)
  end
end
