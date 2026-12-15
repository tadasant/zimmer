# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "tempfile"

class ContainerTestHelpersTest < ActiveSupport::TestCase
  setup { @ci = ENV["CI"] }
  teardown { ENV["CI"] = @ci }

  # What require_container_runtime! did: :ran, or the Minitest outcome it raised.
  def outcome(ci:, sysbox:, docker: true, **options)
    ENV["CI"] = ci
    ContainerTestHelpers.stubs(:inside_sysbox?).returns(sysbox)
    stubs(:docker_answers?).returns(docker)
    require_container_runtime!(**options)
    :ran
  rescue Minitest::Assertion => e # Minitest::Skip is one
    e
  end

  test "inside sysbox the test skips without asking Docker anything, and says why" do
    expects(:docker_answers?).never
    ENV["CI"] = nil
    ContainerTestHelpers.stubs(:inside_sysbox?).returns(true)
    error = assert_raises(Minitest::Skip) { require_container_runtime! }
    assert_match(/sysbox container.*runs under CI/, error.message)
  end

  test "under CI the test runs wherever it is, and a missing Docker fails it" do
    assert_equal :ran, outcome(ci: "true", sysbox: true)
    assert_equal :ran, outcome(ci: "true", sysbox: false)
    missing = outcome(ci: "true", sysbox: false, docker: false)
    assert_not_kind_of Minitest::Skip, missing
    assert_match(/Docker is required/, missing.message)
  end

  test "elsewhere the test runs with Docker and skips without it" do
    assert_equal :ran, outcome(ci: nil, sysbox: false)
    assert_kind_of Minitest::Skip, outcome(ci: nil, sysbox: false, docker: false)
    assert_match(/compose plugin/, outcome(ci: nil, sysbox: false, docker: false, compose: true).message)
  end

  test "sysbox is recognised by the filesystem it mounts over /proc" do
    plain = "proc /proc proc rw,nosuid 0 0\n"
    { plain => false, "#{plain}sysboxfs /proc/sys fuse rw,nosuid 0 0\n" => true }.each do |mounts, expected|
      Tempfile.create("mounts") do |file|
        file.write(mounts)
        file.flush
        assert_equal expected, ContainerTestHelpers.inside_sysbox?(file.path)
      end
    end
    assert_not ContainerTestHelpers.inside_sysbox?("/nonexistent/mounts")
  end
end
