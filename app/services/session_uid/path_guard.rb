# frozen_string_literal: true

require "fileutils"
require "open3"

module SessionUid
  # Stops a session using the app's privileges to read, or write, a file it could not.
  #
  # Under ZIMMER_SESSION_UID=1 the app reads what sessions write — transcripts, MCP
  # logs, stderr, credential stores — and it can read anything, because it holds
  # CAP_DAC_OVERRIDE. A session controls the paths it writes, so it can replace its
  # transcript with a symlink to `~/.claude/.credentials.json`, or to another session's
  # transcript, and the poller would read that and store it as the session's own
  # transcript, where the session can read it back. The uid boundary would be intact and
  # beside the point.
  #
  # The rule, checked against the file actually opened (its fstat, and the path the
  # kernel reports for the open descriptor), so a swap between check and read changes
  # nothing:
  #
  #   1. Find the per-session root the requested path lies in: a direct child of one of
  #      the per-session bases (Lockdown.per_session_bases), reached lexically. The
  #      app's own transcript and MCP-log trees hold symlinks the app made into those
  #      roots (Sandbox), and are followed one level to the root they point into. Those
  #      links live in directories no session can write, so they can be trusted.
  #   2. A root a session's uid does not own is not isolated: its session runs as the app
  #      and can read whatever the app's uid can. All that is refused is what takes the
  #      app's capabilities, or being the app: an isolated session's file, and /proc.
  #   3. Otherwise the file must be owned by that same uid, or be one of the app's files
  #      (uid 1000) that sits physically inside that same root — something the app wrote
  #      there since the last handover.
  #
  # Anything else raises Errno::EACCES, which every caller already treats as "could not
  # read this file".
  #
  # Writes have their own rule, further down.
  module PathGuard
    module_function

    # Open `path` for reading, checked. With the flag unset this is File.open.
    def open(path, mode = "r", &block)
      return File.open(path, mode, &block) unless SessionUid.enabled?

      # O_NONBLOCK so a FIFO the session swapped in cannot hang the reader on open; it is
      # then refused for not being a regular file. Reads of a regular file ignore the flag.
      File.open(path, File::RDONLY | File::NONBLOCK, binmode: mode.include?("b")) do |io|
        raise Errno::EACCES, "#{path} is not a regular file" unless io.stat.file?

        verify!(path, io)
        block.call(io)
      end
    end

    # With the flag unset these are the very File methods they replace, not equivalents
    # built on File.open: same calls, same exceptions, same behaviour under a stub.
    def read(path)
      return File.read(path) unless SessionUid.enabled?

      open(path, "r", &:read)
    end

    def binread(path)
      return File.binread(path) unless SessionUid.enabled?

      open(path, "rb", &:read)
    end

    # Like File.foreach: without a block, an Enumerator — which opens (and checks) the
    # file only when it is iterated, so the descriptor is never closed under it.
    def foreach(path, mode: "r", &block)
      return File.foreach(path, mode: mode, &block) unless SessionUid.enabled?
      return enum_for(:foreach, path, mode: mode) unless block

      open(path, mode) { |io| io.each_line(&block) }
      nil
    end

    # @raise [Errno::EACCES]
    def verify!(path, io)
      root = session_root_for(path)
      return if root.nil?

      root_uid = owner(root)
      return refuse_isolated_target!(path, io) unless SessionUid.agent_uid?(root_uid)

      file_uid = opened_owner(io)
      return if file_uid == root_uid

      opened = File.readlink("/proc/self/fd/#{io.fileno}")
      real_root = File.realpath(root)
      return if file_uid == APP_UID && opened.start_with?("#{real_root}/")

      raise Errno::EACCES, "#{path} resolves outside its session's own files (owner #{file_uid}); refusing to read it"
    end

    def owner(path)
      File.lstat(path).uid
    end

    def opened_owner(io)
      io.stat.uid
    end

    # --- Writes ---------------------------------------------------------------------
    #
    # Every write, delete and mode change the app makes below a per-session root goes
    # through one of these. test/services/session_uid_direct_writes_test.rb fails on a new
    # one that does not.
    #
    # The app holds CAP_DAC_OVERRIDE and the session decides what is inside its own
    # directories, so a path below the root is never handed to the kernel whole. It is
    # walked: every component is opened with O_NOFOLLOW relative to the descriptor of the
    # one before it (through /proc/self/fd, Ruby having no openat), which leaves nothing to
    # swap. The root itself sits in a base directory only the app can write. A symlink the
    # repository ships that stays inside the root is resolved first and its target walked
    # the same way; one that leaves the root raises Errno::ELOOP.
    #
    # What the app creates there is given to the session's uid at once, so the session and
    # the commands run as it can use the file before the next spawn's handover.
    #
    # With the flag unset, and for a path in no per-session root, each is the File or
    # FileUtils call it names.

    # @raise [Errno::ELOOP] when a component is a symlink out of the root
    # @raise [Errno::EACCES] when what is there is not a file the session could own
    def open_for_write(path, flags, perm = 0o600, &block)
      located = SessionUid.enabled? ? locate(path) : nil
      return File.open(path, flags, perm, &block) if located.nil?

      # Truncation waits until the file has been checked: O_TRUNC would empty it first.
      truncate = flags.anybits?(File::TRUNC)
      flags &= ~File::TRUNC
      uid = agent_owner(located.first)
      file = if uid
        in_parent(located) { |parent, name| File.open("#{parent}/#{name}", flags | File::NOFOLLOW | File::NONBLOCK, perm) }
      else
        File.open(path, flags | File::NONBLOCK, perm)
      end

      begin
        uid ? verify_writable!(path, file, uid) : refuse_isolated_target!(path, file)
        file.truncate(0) if truncate
        give_to_session(file, uid)
      rescue StandardError
        file.close
        raise
      end
      return file unless block

      begin
        block.call(file)
      ensure
        file.close unless file.closed?
      end
    end

    # @return [Integer] bytes written
    def write(path, content, **options)
      return File.write(path, content, **options) if unguarded?(path)

      perm = options.delete(:perm) || 0o666
      # Said rather than ignored: a dropped `mode: "a"` would empty the file.
      raise ArgumentError, "unsupported in a session's directory: #{options.keys.join(', ')}" if options.any?

      open_for_write(path, File::WRONLY | File::CREAT | File::TRUNC, perm) { |file| file.write(content) }
    end

    def binwrite(path, content)
      return File.binwrite(path, content) if unguarded?(path)

      open_for_write(path, File::WRONLY | File::CREAT | File::TRUNC, 0o666) do |file|
        file.binmode
        file.write(content)
      end
    end

    # Replace what a file holds, all or nothing: a process killed part-way leaves the file
    # as it was. Its permission bits are kept.
    def replace(path, content)
      temporary = "#{path}.zimmer-#{SecureRandom.hex(4)}.tmp"
      mode = File.stat(path).mode & 0o7777
      binwrite(temporary, content)
      chmod(mode, temporary)
      located = unguarded?(path) ? nil : locate(path)
      if located.nil? || agent_owner(located.first).nil?
        File.rename(temporary, path)
      else
        in_parent(located) { |parent, name| File.rename("#{parent}/#{File.basename(temporary)}", "#{parent}/#{name}") }
      end
    rescue StandardError
      delete(temporary) if File.exist?(temporary)
      raise
    end

    def mkdir_p(path)
      located = unguarded?(path) ? nil : locate(path)
      uid = located && agent_owner(located.first)
      return FileUtils.mkdir_p(path) if uid.nil?
      return [ path ] if File.directory?(path)

      root, relative = resolve_inside(*located)
      walk(root, relative.split("/")) do |parent, name|
        Dir.mkdir("#{parent}/#{name}")
        File.open("#{parent}/#{name}", File::RDONLY | File::NOFOLLOW | File::NONBLOCK) { |dir| give_to_session(dir, uid) }
      rescue Errno::EEXIST
        nil
      end
      [ path ]
    end

    # Permission bits of one file or directory, set on the descriptor that was opened.
    def chmod(mode, path)
      located = unguarded?(path) ? nil : locate(path)
      return File.chmod(mode, path) if located.nil? || agent_owner(located.first).nil?

      in_parent(located) do |parent, name|
        File.open("#{parent}/#{name}", File::RDONLY | File::NOFOLLOW | File::NONBLOCK) { |file| file.chmod(mode) }
      end
    end

    # Unlink one file. A symlink is removed, never followed.
    def delete(path)
      located = unguarded?(path) ? nil : locate(path)
      return File.delete(path) if located.nil? || agent_owner(located.first).nil?

      in_parent(located, follow_last: false) { |parent, name| File.delete("#{parent}/#{name}") }
    end

    # Delete a tree. Like FileUtils.rm_rf it reports nothing it could not remove.
    #
    # FileUtils walks by path, so a directory swapped for a symlink while it walks can
    # steer it elsewhere. GNU rm walks by descriptor. Below an isolated session's root it
    # also runs as the session, and in any other session's tree without the app's
    # capabilities. Only a root itself is removed with them: that is an entry in a
    # directory of the app's, and can hold files of the session's whoever owns it.
    def rm_rf(path)
      located = unguarded?(path) ? nil : locate(path)
      return FileUtils.rm_rf(path) if located.nil?

      root, relative = located
      command = [ "rm", "-rf", "--one-file-system", "--" ]
      if relative.empty?
        Open3.capture3(*command, root)
      else
        SessionUid.run_as_owner(root, command + [ File.join(root, relative) ])
      end
      [ path ]
    rescue BoundedSubprocess::TimeoutError => e
      Rails.logger.warn "[SessionUid::PathGuard] Gave up deleting #{path}: #{e.message}"
      [ path ]
    end

    # Rename a per-session root within its base, or a file within an app directory. The app
    # has no need to rename anything below an isolated session's root by path.
    def rename(from, to)
      [ from, to ].each do |path|
        located = unguarded?(path) ? nil : locate(path)
        next if located.nil? || located.last.empty? || agent_owner(located.first).nil?

        raise Errno::EACCES, "#{path} is inside a session's own directory; refusing to rename it by path"
      end
      File.rename(from, to)
    end

    # Whether the plain File call is the right one: no flag, or no session's directory.
    def unguarded?(path)
      !SessionUid.enabled? || locate(path).nil?
    end

    # The session uid owning `root`, nil when the app does (or it does not exist yet).
    def agent_owner(root)
      uid = owner(root)
      SessionUid.agent_uid?(uid) ? uid : nil
    rescue Errno::ENOENT
      nil
    end

    # Yield the parent directory of a located path, as a path naming an open descriptor,
    # and the last component.
    def in_parent(located, follow_last: true)
      root, relative = resolve_inside(*located, follow_last: follow_last)
      components = relative.split("/")
      name = components.pop
      raise Errno::EISDIR, root if name.nil?

      walk(root, components) { |parent| yield parent, name }
    end

    # Open each component below `root` in turn. With a two-argument block it is called
    # before each component is opened, with the parent and the name (so it can create it);
    # with a one-argument block, once, with the last directory.
    def walk(root, components, &block)
      # Ruby has no O_DIRECTORY (its value differs by architecture), so each step is
      # opened O_NOFOLLOW and then required to be a directory. O_NONBLOCK so a FIFO
      # swapped in cannot hang the open.
      dirs = [ open_directory(root) ]
      each_component = block.arity == 2
      components.each do |component|
        parent = "/proc/self/fd/#{dirs.last.fileno}"
        block.call(parent, component) if each_component
        dirs << open_directory("#{parent}/#{component}")
      end
      block.call("/proc/self/fd/#{dirs.last.fileno}") unless each_component
    ensure
      dirs&.each(&:close)
    end

    def open_directory(path)
      dir = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK)
      return dir if dir.stat.directory?

      dir.close
      raise Errno::ENOTDIR, path
    end

    # `relative` with the symlinks in it resolved, when they stay inside `root`. Only a
    # convenience for a repository that ships such links: the walk that follows trusts
    # nothing about the answer.
    def resolve_inside(root, relative, follow_last: true)
      return [ root, relative ] if relative.empty?

      # The longest part that exists is resolved; what is still to be made follows it.
      existing = File.join(root, relative)
      rest = []
      until (follow_last || rest.any?) && File.exist?(existing)
        rest.unshift(File.basename(existing))
        existing = File.dirname(existing)
      end
      real = File.join(File.realpath(existing), *rest)
      real_root = File.realpath(root)
      [ root, real.start_with?("#{real_root}/") ? real.delete_prefix("#{real_root}/") : relative ]
    rescue SystemCallError
      [ root, relative ]
    end

    # A file of the session's, or one the app made there, which has no second name.
    def verify_writable!(path, file, uid)
      stat = file.stat
      raise Errno::EACCES, "#{path} is not a regular file" unless stat.file?

      owner = opened_owner(file)
      return if owner == uid || (owner == APP_UID && stat.nlink == 1)

      raise Errno::EACCES, "#{path} is not the session's own file (owner #{owner}, #{stat.nlink} names); refusing to write it"
    end

    # For a tree the app owns, because its session runs as the app: that session may reach
    # whatever the app's uid can, but not what only the app's capabilities can.
    def refuse_isolated_target!(path, io)
      return unless SessionUid.agent_uid?(opened_owner(io)) || File.readlink("/proc/self/fd/#{io.fileno}").start_with?("/proc/")

      raise Errno::EACCES, "#{path} resolves to another session's file or a process's; refusing it"
    end

    # Best effort: what this misses, the next spawn's handover takes.
    def give_to_session(io, uid)
      return if uid.nil? || !SessionUid.capable? || io.stat.uid != APP_UID

      io.chown(uid, uid)
    rescue Errno::EPERM
      nil
    end

    # The per-session root directory `path` lies in, or nil.
    def session_root_for(path)
      locate(path)&.first
    end

    # @return [Array(String, String), nil] the per-session root `path` lies in, and the
    #   path below it ("" for the root itself); nil outside every one
    def locate(path)
      expanded = File.expand_path(path.to_s)
      in_base(expanded) || through_link(expanded)
    rescue SystemCallError
      nil
    end

    def in_base(expanded)
      Lockdown.per_session_bases.each do |base|
        root = direct_child(File.expand_path(base), expanded)
        return [ root, expanded.delete_prefix(root).delete_prefix("/") ] if root
      end
      nil
    end

    def through_link(expanded)
      link_bases.each do |base|
        link = direct_child(File.expand_path(base), expanded)
        next if link.nil? || !File.symlink?(link)

        target = File.expand_path(File.readlink(link), File.dirname(link))
        located = in_base(target + expanded.delete_prefix(link))
        return located if located
      end
      nil
    end

    # The app-owned trees Sandbox links into session roots.
    def link_bases
      [ ClaudeTranscriptSource.projects_root, PathSanitizer.cache_base ]
    end

    # `base/<first component of path below base>`, when path is below base.
    def direct_child(base, path)
      return nil unless path.start_with?("#{base}/")

      first = path.delete_prefix("#{base}/").split("/").first
      first.present? ? File.join(base, first) : nil
    end
  end
end
