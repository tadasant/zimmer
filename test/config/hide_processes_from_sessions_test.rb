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

  test "a remount that hides nothing from a session is not reported as success" do
    status, mounts = run_script(app_sees_under: 1000, session_blind: false)
    assert_equal 1, status.exitstatus
    assert_equal "remount,hidepid=0", mounts.last
  end

  test "a refused second gid still undoes the first" do
    status, mounts = run_script(app_sees_under: 5, refuses: 101_000)
    assert_equal 1, status.exitstatus
    assert_equal %w[remount,hidepid=2,gid=1000 remount,hidepid=0], mounts
  end

  private

  # @param app_sees_under [Integer] the gid= under which the app still sees every process
  # @param session_blind [Boolean] whether a remount hides anything from a session
  # @param refuses [Integer, nil] a gid= the remount is refused for
  def run_script(app_sees_under:, session_blind: true, refuses: nil)
    Dir.mktmpdir do |dir|
      log = File.join(dir, "mounts")
      # The script's own awk program, over the gid map of a container mapped at 100000.
      File.write(File.join(dir, "gid_map"), "         0     100000      65536\n")
      stub(dir, "awk", %(exec #{`which awk`.strip} "$1" "$2" "$3" #{dir}/gid_map))
      stub(dir, "mount", <<~SH)
        [ "$LIBMOUNT_FORCE_MOUNT2" = always ] || exit 32
        [ "$2" = "remount,hidepid=2,gid=#{refuses}" ] && exit 32
        echo "$2" >> #{log}
      SH
      stub(dir, "setpriv", <<~SH)
        case "$1" in
          --reuid=1000) [ "$(tail -1 #{log})" = "remount,hidepid=2,gid=#{app_sees_under}" ] ;;
          *) exit #{session_blind ? 0 : 1} ;;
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
