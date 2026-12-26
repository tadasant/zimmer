# frozen_string_literal: true

require "test_helper"
require "open3"
require "tmpdir"

# With per-session uids, /tmp is shared with users who are not the app. A name the app
# always uses there can be taken first, so the app keeps its fixed names in directories
# only it, or root, can write.
class AppTemporaryNamesTest < ActiveSupport::TestCase
  # bin/ensure-playwright-browsers still gives npx the prefix /tmp: see limitations.md.
  test "the image and the entrypoint keep no fixed name in /tmp" do
    assert_empty code_lines("bin/docker-entrypoint").grep(%r{(?<![\w/])/tmp\b})

    images = %w[Dockerfile Dockerfile.base].flat_map { |file| code_lines(file) }
    assert_empty images.grep(%r{mkdir.*\s/tmp/})
  end

  test "the boot tasks marker is written in the app's own tmp" do
    Dir.mktmpdir do |dir|
      cwd = File.join(dir, "app")
      FileUtils.mkdir_p([ cwd, File.join(dir, "stubs") ])
      stub = File.join(dir, "stubs", "id")
      File.write(stub, "#!/bin/bash\nif [ \"$1\" = \"-u\" ]; then echo 1000; fi\n")
      File.chmod(0o755, stub)
      env = { "PATH" => "#{dir}/stubs:#{ENV.fetch("PATH")}", "MIGRATION_VERSION_GUARD_DIR" => dir, "LD_PRELOAD" => "",
              "ZIMMER_BOOT_TASKS_MARKER" => nil }

      # Output is read to its end, which is when the backgrounded boot tasks have finished.
      out, status = Open3.capture2e(env, Rails.root.join("bin/docker-entrypoint").to_s, "printenv", "ZIMMER_BOOT_TASKS_MARKER", chdir: cwd)

      marker = File.join(File.realpath(cwd), "tmp", "zimmer-boot-tasks-ready")
      assert_predicate status, :success?, out
      assert_equal marker, out.strip
      assert_equal "ok\n", File.read(marker)
    end
  end

  test "the AIR install lock is in the user's own cache directory" do
    Dir.mktmpdir do |home|
      Dir.stub(:home, home) { AirPrepareService.send(:with_install_lock) { nil } }

      assert_equal 1, Dir.glob(File.join(home, ".cache/zimmer/air-cli-*.install.lock")).size
    end
  end

  private

  def code_lines(file)
    Rails.root.join(file).readlines.reject { |line| line.lstrip.start_with?("#") }
  end
end
