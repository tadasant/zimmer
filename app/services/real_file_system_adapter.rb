# frozen_string_literal: true

require "fileutils"

# Real implementation of FileSystemAdapter using Ruby's File, Dir, and FileUtils
# This adapter performs actual file system operations and is used in production.
#
# Usage:
#   adapter = RealFileSystemAdapter.new
#   adapter.write("/tmp/test.txt", "Hello World")
#   content = adapter.read("/tmp/test.txt") # => "Hello World"
class RealFileSystemAdapter < FileSystemAdapter
  # Reads and writes go through SessionUid::PathGuard: under ZIMMER_SESSION_UID=1 a session
  # must not be able to point one of its files at something only the app may read or write.
  # With the flag unset the guard is the File or FileUtils call of the same name, unchanged.
  def read(path)
    SessionUid::PathGuard.read(path)
  end

  def write(path, content, **options)
    SessionUid::PathGuard.write(path, content, **options)
  end

  def exists?(path)
    File.exist?(path)
  end

  def directory?(path)
    File.directory?(path)
  end

  def glob(pattern)
    Dir.glob(pattern)
  end

  def children(path)
    Dir.children(path)
  end

  def symlink?(path)
    File.symlink?(path)
  end

  def mtime(path)
    File.mtime(path)
  end

  def mkdir_p(path)
    SessionUid::PathGuard.mkdir_p(path)
  end

  def rm_rf(path)
    SessionUid::PathGuard.rm_rf(path)
  end

  def rename(src, dest)
    SessionUid::PathGuard.rename(src, dest)
  end

  def chmod(mode, path)
    SessionUid::PathGuard.chmod(mode, path)
  end

  # Opens the path rather than asking `File.readable?`. That ends in access(2), which
  # answers for the real uid with its capabilities dropped, so it says no to a 0700
  # directory an isolated session owns (SessionUid) that this process can open.
  # NONBLOCK so a FIFO cannot hang the open.
  def readable?(path)
    File.open(path, File::RDONLY | File::NONBLOCK) { true }
  rescue SystemCallError
    false
  end

  def cp_r(src, dest, exclude: [])
    return FileUtils.cp_r(src, dest) if exclude.blank?

    copy_pruned(src, dest, exclude)
  end

  def binwrite(path, content)
    SessionUid::PathGuard.binwrite(path, content)
  end

  def binread(path)
    SessionUid::PathGuard.binread(path)
  end

  def open_binary(path, &block)
    SessionUid::PathGuard.open(path, "rb", &block)
  end

  def each_line(path, &block)
    SessionUid::PathGuard.foreach(path, mode: "rb", &block)
  end

  private

  # FileUtils offers no filter hook, so a pruned copy walks the tree itself.
  # Entries are matched by their path relative to the copy root, which is what
  # lets "vendor/bundle" mean that one directory rather than every directory
  # named `bundle`.
  #
  # Modes ride along: FileUtils.copy_entry creates each file with the source's
  # mode, so an executable stays executable.
  def copy_pruned(src, dest, patterns, relative_prefix = nil)
    FileUtils.mkdir_p(dest)

    Dir.children(src).each do |name|
      relative = relative_prefix ? File.join(relative_prefix, name) : name
      next if patterns.any? { |pattern| File.fnmatch?(pattern, relative, File::FNM_PATHNAME | File::FNM_DOTMATCH) }

      from = File.join(src, name)
      to = File.join(dest, name)

      if File.directory?(from) && !File.symlink?(from)
        copy_pruned(from, to, patterns, relative)
      else
        # copy_entry keeps a symlink a symlink rather than following it.
        FileUtils.copy_entry(from, to)
      end
    end
  end
end
