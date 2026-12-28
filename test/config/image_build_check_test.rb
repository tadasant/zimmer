# frozen_string_literal: true

require "test_helper"
require "open3"
require "yaml"

# ci.yml builds both images for a PR that touches what they are built from, going by the list
# in .github/scripts/image-inputs-changed.sh. A file missing from it is found on main, where a
# failed build stops every release.
class ImageBuildCheckTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join(".github/scripts/image-inputs-changed.sh").to_s

  def changed?(*files)
    output, status = Open3.capture2e(SCRIPT, stdin_data: files.join("\n") + "\n")
    assert_predicate status, :success?, output
    { "true" => true, "false" => false }.fetch(output.strip)
  end

  # A Dockerfile's instructions, each on one line, without its comments.
  def instructions(name)
    Rails.root.join(name).readlines.reject { |line| line.lstrip.start_with?("#") }.join.gsub(/\\\n/, " ").lines.map(&:strip)
  end

  def assert_input(path)
    path = "#{path}/file" if Rails.root.join(path).directory?
    assert changed?("README.md", path), "#{path} is not in #{SCRIPT}"
  end

  def job(name) = YAML.load_file(Rails.root.join(".github/workflows/ci.yml")).dig("jobs", name)

  test "everything that makes a release rebuild the base image counts" do
    inputs = Rails.root.join(".github/workflows/release-image.yml").read[/git ls-tree HEAD -- ([^|]+)\|/, 1].split
    assert_includes inputs, "Dockerfile.base"
    inputs.each { |path| assert_input path }
  end

  test "everything Dockerfile.base copies counts" do
    commands = instructions("Dockerfile.base")
    assert_empty commands.grep(/\AADD /), "this test does not read ADD"
    copied = commands.grep(/\ACOPY (?!--from)/).flat_map { |line| line.split.drop(1).reject { |word| word.start_with?("--") }[0..-2] }
    assert_operator copied.size, :>, 5
    copied.each { |path| assert_input path }
  end

  test "the Dockerfile and the scripts it runs count" do
    commands = instructions("Dockerfile").grep(/\ARUN /).join("\n")
    # bin/rails is the app itself.
    scripts = commands.scan(%r{(?:/rails|\.)/((?:scripts|bin)/[\w.-]+)}).flatten.uniq - %w[bin/rails]
    assert_includes scripts, "scripts/assert-path-closed.sh"
    required = scripts.flat_map do |script|
      Rails.root.join(script).read.scan(/^require_relative "([^"]+)"/).map { |(path)| File.join(File.dirname(script), "#{path}.rb") }
    end.map { |path| Pathname(path).cleanpath.to_s }
    assert_includes required, "test/support/migration_version_guard.rb"
    [ "Dockerfile", ".dockerignore", *scripts, *required ].each { |path| assert_input path }
  end

  test "anything else does not, however close its name" do
    assert_not changed?("README.md", "docs/Dockerfile", "Gemfile.lock.bak", "bin/rails", "config/claude_code_notes.md", "app/models/session.rb")
  end

  test "CI builds the app image on the base image from the same PR, and publishes neither" do
    build = job("image_builds")
    assert_equal "${{ needs.image-changes.outputs.image == 'true' }}", build["if"]
    assert_equal({ "contents" => "read" }, build["permissions"])

    commands = build["steps"].filter_map { |step| step["run"] }.join("\n")
    base = commands[/docker build --file Dockerfile\.base --tag (\S+)/, 1]
    assert base
    assert_includes commands, "docker build --build-arg BASE_IMAGE=#{base} "
    assert_no_match(/docker (login|push)|--push/, commands)
  end
end
