# frozen_string_literal: true

require "test_helper"

# No pull request builds the base image, and the release that does finds a wrong file owner
# only when the app image is built on top of it (scripts/assert-path-closed.sh), after which
# no image can be published.
class DockerfileBaseArchivesTest < ActiveSupport::TestCase
  test "an archive unpacked as root does not keep the owner recorded in it" do
    user = "root"
    unpacked = Rails.root.join("Dockerfile.base").readlines.reject { |line| line.lstrip.start_with?("#") }.filter_map do |line|
      user = line.split.second if line.start_with?("USER ")
      [ user, line.strip ] if line.match?(/\btar\s+-?-?[a-z]*x/)
    end

    as_root, as_app = unpacked.partition { |owner, _| %w[root 0 0:0].include?(owner) }
    assert_not_empty as_root
    as_root.each { |_, line| assert_includes line, "--no-same-owner" }
    as_app.each { |owner, line| assert_equal "1000:1000", owner, line }
  end
end
