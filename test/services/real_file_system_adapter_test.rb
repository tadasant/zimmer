# frozen_string_literal: true

require "test_helper"
require "tmpdir"

class RealFileSystemAdapterTest < ActiveSupport::TestCase
  setup do
    @adapter = RealFileSystemAdapter.new
    @temp_dir = Dir.mktmpdir("file_system_adapter_test")
  end

  teardown do
    FileUtils.rm_rf(@temp_dir) if File.exist?(@temp_dir)
  end

  test "writes and reads file content" do
    path = File.join(@temp_dir, "test.txt")
    content = "Hello, World!"

    bytes_written = @adapter.write(path, content)

    assert_equal content.bytesize, bytes_written
    assert_equal content, @adapter.read(path)
  end

  test "write with options" do
    path = File.join(@temp_dir, "test.txt")

    @adapter.write(path, "first line\n", mode: "w")
    @adapter.write(path, "second line\n", mode: "a")

    assert_equal "first line\nsecond line\n", @adapter.read(path)
  end

  test "exists? returns true for existing file" do
    path = File.join(@temp_dir, "test.txt")
    @adapter.write(path, "content")

    assert @adapter.exists?(path)
  end

  test "exists? returns false for non-existent file" do
    path = File.join(@temp_dir, "nonexistent.txt")

    assert_not @adapter.exists?(path)
  end

  test "exists? returns true for existing directory" do
    path = File.join(@temp_dir, "subdir")
    @adapter.mkdir_p(path)

    assert @adapter.exists?(path)
  end

  test "directory? returns true for directory" do
    path = File.join(@temp_dir, "subdir")
    @adapter.mkdir_p(path)

    assert @adapter.directory?(path)
  end

  test "directory? returns false for file" do
    path = File.join(@temp_dir, "test.txt")
    @adapter.write(path, "content")

    assert_not @adapter.directory?(path)
  end

  test "directory? returns false for non-existent path" do
    path = File.join(@temp_dir, "nonexistent")

    assert_not @adapter.directory?(path)
  end

  test "glob finds matching files" do
    @adapter.write(File.join(@temp_dir, "file1.txt"), "a")
    @adapter.write(File.join(@temp_dir, "file2.txt"), "b")
    @adapter.write(File.join(@temp_dir, "file3.rb"), "c")

    matches = @adapter.glob(File.join(@temp_dir, "*.txt"))

    assert_equal 2, matches.length
    assert_includes matches, File.join(@temp_dir, "file1.txt")
    assert_includes matches, File.join(@temp_dir, "file2.txt")
  end

  test "glob with recursive pattern" do
    @adapter.mkdir_p(File.join(@temp_dir, "subdir"))
    @adapter.write(File.join(@temp_dir, "root.txt"), "a")
    @adapter.write(File.join(@temp_dir, "subdir", "nested.txt"), "b")

    matches = @adapter.glob(File.join(@temp_dir, "**", "*.txt"))

    assert_equal 2, matches.length
    assert_includes matches, File.join(@temp_dir, "root.txt")
    assert_includes matches, File.join(@temp_dir, "subdir", "nested.txt")
  end

  test "children lists a directory's immediate entries by name" do
    @adapter.mkdir_p(File.join(@temp_dir, "subdir", "nested"))
    @adapter.write(File.join(@temp_dir, "root.txt"), "a")
    @adapter.write(File.join(@temp_dir, ".hidden"), "b")
    @adapter.write(File.join(@temp_dir, "subdir", "nested", "deep.txt"), "c")

    assert_equal [ ".hidden", "root.txt", "subdir" ], @adapter.children(@temp_dir).sort
    assert_equal [ "nested" ], @adapter.children(File.join(@temp_dir, "subdir"))
  end

  test "children raises for a path that is not a readable directory" do
    assert_raises(SystemCallError) { @adapter.children(File.join(@temp_dir, "nonexistent")) }
  end

  test "symlink? distinguishes a link from what it points at" do
    target = File.join(@temp_dir, "target")
    link = File.join(@temp_dir, "link")
    @adapter.mkdir_p(target)
    File.symlink(target, link)

    assert @adapter.symlink?(link)
    assert_not @adapter.symlink?(target)
    assert_not @adapter.symlink?(File.join(@temp_dir, "nonexistent"))
  end

  test "mtime returns modification time" do
    path = File.join(@temp_dir, "test.txt")
    before_write = Time.current - 1.second # Allow for timing precision

    @adapter.write(path, "content")
    mtime = @adapter.mtime(path)

    assert mtime >= before_write
    assert mtime <= Time.current + 1.second # Allow for timing precision
  end

  test "mtime raises error for non-existent file" do
    path = File.join(@temp_dir, "nonexistent.txt")

    assert_raises(Errno::ENOENT) { @adapter.mtime(path) }
  end

  test "mkdir_p creates directory and parents" do
    path = File.join(@temp_dir, "a", "b", "c")

    @adapter.mkdir_p(path)

    assert @adapter.directory?(path)
    assert @adapter.directory?(File.join(@temp_dir, "a"))
    assert @adapter.directory?(File.join(@temp_dir, "a", "b"))
  end

  test "mkdir_p is idempotent" do
    path = File.join(@temp_dir, "subdir")

    @adapter.mkdir_p(path)
    @adapter.mkdir_p(path) # Should not raise error

    assert @adapter.directory?(path)
  end

  test "rm_rf removes file" do
    path = File.join(@temp_dir, "test.txt")
    @adapter.write(path, "content")

    @adapter.rm_rf(path)

    assert_not @adapter.exists?(path)
  end

  test "rm_rf removes directory and contents recursively" do
    dir_path = File.join(@temp_dir, "to_remove")
    @adapter.mkdir_p(dir_path)
    @adapter.write(File.join(dir_path, "file1.txt"), "a")
    @adapter.mkdir_p(File.join(dir_path, "subdir"))
    @adapter.write(File.join(dir_path, "subdir", "file2.txt"), "b")

    @adapter.rm_rf(dir_path)

    assert_not @adapter.exists?(dir_path)
    assert_not @adapter.exists?(File.join(dir_path, "file1.txt"))
    assert_not @adapter.exists?(File.join(dir_path, "subdir"))
  end

  test "rm_rf on non-existent path does not raise error" do
    path = File.join(@temp_dir, "nonexistent")

    assert_nothing_raised { @adapter.rm_rf(path) }
  end

  test "rename moves a whole directory tree in one step" do
    src = File.join(@temp_dir, "clone")
    dest = File.join(@temp_dir, "clone.deleting-0123abcd")
    @adapter.mkdir_p(File.join(src, "subdir"))
    @adapter.write(File.join(src, "subdir", "file.txt"), "content")

    @adapter.rename(src, dest)

    assert_not @adapter.exists?(src)
    assert_equal "content", @adapter.read(File.join(dest, "subdir", "file.txt"))
  end

  test "rename raises for a source that does not exist" do
    assert_raises(Errno::ENOENT) do
      @adapter.rename(File.join(@temp_dir, "nope"), File.join(@temp_dir, "elsewhere"))
    end
  end

  test "read raises error for non-existent file" do
    path = File.join(@temp_dir, "nonexistent.txt")

    assert_raises(Errno::ENOENT) { @adapter.read(path) }
  end

  test "chmod changes file permissions" do
    path = File.join(@temp_dir, "script.sh")
    @adapter.write(path, "#!/bin/bash\necho test")

    result = @adapter.chmod(0o755, path)

    assert_equal 1, result # chmod returns number of files changed
    stat = File.stat(path)
    assert_equal 0o100755, stat.mode # Verify executable bit set
  end

  test "chmod raises error for non-existent file" do
    path = File.join(@temp_dir, "nonexistent.sh")

    assert_raises(Errno::ENOENT) { @adapter.chmod(0o755, path) }
  end

  test "readable? is whether the path opens, not what access(2) says" do
    File.stub(:readable?, false) do
      assert @adapter.readable?(@temp_dir)
      refute @adapter.readable?(File.join(@temp_dir, "nonexistent"))
    end
  end

  # --- cp_r with exclusions -------------------------------------------------

  def build_clone_tree(root)
    FileUtils.mkdir_p(File.join(root, "vendor/bundle/ruby/3.4.0/gems/activemodel-8.1.3/lib"))
    FileUtils.mkdir_p(File.join(root, "vendor/javascript"))
    FileUtils.mkdir_p(File.join(root, "docs/node_modules/astro"))
    FileUtils.mkdir_p(File.join(root, "node_modules/turbo"))
    FileUtils.mkdir_p(File.join(root, ".git"))
    FileUtils.mkdir_p(File.join(root, "bin"))

    File.write(File.join(root, "Gemfile"), "source 'https://rubygems.org'")
    File.write(File.join(root, ".gitignore"), "log/\n")
    File.write(File.join(root, ".git/HEAD"), "ref: refs/heads/main")
    File.write(File.join(root, "vendor/bundle/ruby/3.4.0/gems/activemodel-8.1.3/lib/railtie.rb"), "gem code")
    File.write(File.join(root, "vendor/javascript/stimulus.js"), "js")
    File.write(File.join(root, "docs/node_modules/astro/package.json"), "{}")
    File.write(File.join(root, "node_modules/turbo/index.js"), "js")
    File.write(File.join(root, "bin/rails"), "#!/usr/bin/env ruby")
    File.chmod(0o755, File.join(root, "bin/rails"))
    File.symlink("Gemfile", File.join(root, "Gemfile.link"))
  end

  test "cp_r copies the whole tree when nothing is excluded" do
    source = File.join(@temp_dir, "source")
    dest = File.join(@temp_dir, "dest")
    build_clone_tree(source)

    @adapter.cp_r(source, dest)

    assert @adapter.exists?(File.join(dest, "vendor/bundle/ruby/3.4.0/gems/activemodel-8.1.3/lib/railtie.rb"))
    assert @adapter.exists?(File.join(dest, "node_modules/turbo/index.js"))
  end

  test "cp_r skips excluded directories and copies everything else" do
    source = File.join(@temp_dir, "source")
    dest = File.join(@temp_dir, "dest")
    build_clone_tree(source)

    @adapter.cp_r(source, dest, exclude: [ "vendor/bundle", "**/node_modules" ])

    assert_not @adapter.exists?(File.join(dest, "vendor/bundle")),
      "an excluded directory is skipped whole, not descended into"
    assert_not @adapter.exists?(File.join(dest, "node_modules"))
    assert_not @adapter.exists?(File.join(dest, "docs/node_modules")),
      "**/node_modules matches at any depth"

    assert_equal "source 'https://rubygems.org'", @adapter.read(File.join(dest, "Gemfile"))
    assert @adapter.exists?(File.join(dest, ".gitignore")), "dotfiles ride along"
    assert @adapter.exists?(File.join(dest, ".git/HEAD"))
    assert @adapter.exists?(File.join(dest, "vendor/javascript/stimulus.js")),
      "excluding vendor/bundle must not exclude the rest of vendor/"
    assert @adapter.exists?(File.join(dest, "docs")), "the parent of an excluded directory still exists"
  end

  test "cp_r with exclusions preserves file modes and symlinks" do
    source = File.join(@temp_dir, "source")
    dest = File.join(@temp_dir, "dest")
    build_clone_tree(source)

    @adapter.cp_r(source, dest, exclude: [ "vendor/bundle" ])

    assert_equal 0o100755, File.stat(File.join(dest, "bin/rails")).mode, "an executable stays executable"
    assert File.symlink?(File.join(dest, "Gemfile.link")), "a symlink is copied as a symlink, not followed"
  end
end
