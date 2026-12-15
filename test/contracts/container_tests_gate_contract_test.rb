# frozen_string_literal: true

require "test_helper"

# A test that starts a real container goes through ContainerTestHelpers, so it fails without
# Docker under CI and stays out of the way inside a sysbox container.
#
# A check of each file's text, so it knows the form these tests use, docker and its
# subcommand as adjacent strings, and not a command built some other way.
class ContainerTestsGateContractTest < ActiveSupport::TestCase
  STARTS_A_CONTAINER = /"docker",\s*"(?:run|create|start|build|compose|container)"/

  test "every test file that starts a container asks require_container_runtime! first" do
    starters = Rails.root.glob("test/**/*_test.rb").select { |file| file.read.match?(STARTS_A_CONTAINER) }
    assert_operator starters.size, :>=, 4, "the pattern no longer finds the container tests"

    ungated = starters.reject { |file| file.read.include?("require_container_runtime!") }
    assert_empty ungated.map { |file| file.relative_path_from(Rails.root).to_s },
      "call require_container_runtime! before the first docker command (test/support/container_test_helpers.rb)"
  end
end
