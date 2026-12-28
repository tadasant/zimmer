# frozen_string_literal: true

require "test_helper"

# A wrong file owner in the base image shows only when the app image is built on top of it
# (scripts/assert-path-closed.sh). CI does that for a PR that touches Dockerfile.base, in
# several minutes; this says why in one second.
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
