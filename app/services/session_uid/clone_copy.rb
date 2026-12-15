# frozen_string_literal: true

require "tempfile"

module SessionUid
  # Copies one session's clone for another session (a fork), under per-session uids.
  #
  # The source session may be running, and decides what is in its tree while it is read.
  # So the app does not read it. `tar` reads it as the source session, and can put in the
  # copy only what that session could read itself. A second `tar` writes the copy as the
  # app without its capabilities, into a new directory no session can enter. The caller
  # then hands that directory to the fork's uid.
  #
  # Both ends work relative to directory descriptors, and a symlink is copied as a
  # symlink. A source whose session runs as the app is read as the app, also without the
  # capabilities: they are what would let it reach an isolated session's files.
  module CloneCopy
    class Error < StandardError; end

    FNMATCH_FLAGS = File::FNM_PATHNAME | File::FNM_DOTMATCH

    # tar's exit status when files changed or vanished while it read them, which a live
    # source does. The copy holds everything else.
    CHANGED_WHILE_READING = 1

    module_function

    # @param exclude [Array<String>] fnmatch patterns relative to the clone, as
    #   FileSystemAdapter#cp_r takes them
    # @raise [Errno::ENOENT] when the source is gone, as a plain copy would
    # @raise [Error]
    def call(source, destination, exclude: [], logger: Rails.logger)
      source = File.expand_path(source)
      destination = File.expand_path(destination)
      raise Errno::ENOENT, source unless File.directory?(source)

      excluded = excluded_paths(source, exclude).map { |path| "--exclude=./#{path}" }
      Dir.mkdir(destination, 0o700)
      read, env, options = SessionUid.as_owner_of(source,
        [ "tar", "-C", source, "--ignore-failed-read", "--anchored", "--no-wildcards", *excluded, "-cf", "-", "." ])
      read = SessionUid.strip_capabilities(read) if options.empty?
      write = SessionUid.strip_capabilities([ "tar", "-C", destination, "-xf", "-", "--no-same-owner", "--preserve-permissions" ])

      read_status, write_status, errors = pipe(read, env, options, write)
      logger.warn "[SessionUid::CloneCopy] #{source}: #{errors.truncate(1_000)}" if errors.present?
      return if write_status&.success? && (read_status&.success? || read_status&.exitstatus == CHANGED_WHILE_READING)

      raise Errno::ENOENT, source unless File.directory?(source)

      raise Error, "could not copy #{source}: #{errors.presence || 'tar was killed'}"
    end

    def pipe(read, env, options, write)
      Tempfile.create("clone-copy") do |errors|
        from, to = IO.pipe
        reader = Process.detach(Process.spawn(env, *read, in: File::NULL, out: to, err: errors, chdir: "/", **options))
        writer = Process.detach(Process.spawn(*write, in: from, err: errors, chdir: "/"))
        [ from, to ].each(&:close)
        statuses = [ reader.value, writer.value ]
        errors.rewind
        [ *statuses, errors.read.scrub.strip ]
      ensure
        [ from, to ].compact.each { |io| io.close unless io.closed? }
      end
    end

    # The paths `patterns` match, as tar is given them: literally, so that fnmatch's
    # reading of a pattern is the only one. This lists names and opens no file.
    def excluded_paths(source, patterns, relative = nil)
      return [] if patterns.empty?

      Dir.children(relative ? File.join(source, relative) : source).flat_map do |name|
        path = relative ? File.join(relative, name) : name
        next [ path ] if patterns.any? { |pattern| File.fnmatch?(pattern, path, FNMATCH_FLAGS) }

        full = File.join(source, path)
        File.directory?(full) && !File.symlink?(full) ? excluded_paths(source, patterns, path) : []
      end
    rescue Errno::ENOENT, Errno::ENOTDIR
      []
    end
  end
end
