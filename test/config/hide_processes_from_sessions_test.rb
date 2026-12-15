# frozen_string_literal: true

require "test_helper"
require "open3"
require "tmpdir"

# Which `gid=` bin/hide-processes-from-sessions settles on, with `mount`, `setpriv` and the
# container's gid map stubbed. A sysbox container reads the option as a host group id and a
# plain kernel as a container one; CI has no sysbox, so the two are played here. The real
# remount is in test/services/session_uid_boundary_test.rb.
class HideProcessesFromSessionsTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("bin/hide-processes-from-sessions").to_s

  test "a container whose mounts are read in the host's ids gets the host's number for the app's group" do
    status, mounts = run_script(app_sees_under: 101_000)
    assert_equal 0, status.exitstatus
    assert_equal %w[remount,hidepid=2,gid=1000 remount,hidepid=2,gid=101000], mounts
  end

  test "a container whose mounts are read in its own ids stops at its own" do
    status, mounts = run_script(app_sees_under: 1000)
    assert_equal 0, status.exitstatus
    assert_equal %w[remount,hidepid=2,gid=1000], mounts
  end

  test "when no gid leaves the app its view, the remount is undone and reported" do
    status, mounts = run_script(app_sees_under: 5)
    assert_equal 1, status.exitstatus
    assert_equal "remount,hidepid=0", mounts.last
  end

  private

  # @param app_sees_under [Integer] the gid= under which the app still sees every process
  def run_script(app_sees_under:)
    Dir.mktmpdir do |dir|
      log = File.join(dir, "mounts")
      stub(dir, "awk", %(echo 101000))
      stub(dir, "mount", <<~SH)
        [ "$LIBMOUNT_FORCE_MOUNT2" = always ] || exit 32
        echo "$2" >> #{log}
      SH
      stub(dir, "setpriv", <<~SH)
        case "$1" in
          --reuid=1000) [ "$(tail -1 #{log})" = "remount,hidepid=2,gid=#{app_sees_under}" ] ;;
          *) exit 0 ;;
        esac
      SH
      _out, _err, status = Open3.capture3({ "PATH" => "#{dir}:#{ENV["PATH"]}" }, "/bin/bash", SCRIPT, "20001")
      [ status, File.readlines(log, chomp: true) ]
    end
  end

  def stub(dir, name, body)
    path = File.join(dir, name)
    File.write(path, "#!/bin/bash\n#{body}\n")
    File.chmod(0o755, path)
  end
end
