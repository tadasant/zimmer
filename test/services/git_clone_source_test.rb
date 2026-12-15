# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class GitCloneSourceTest < ActiveSupport::TestCase
  REMOTE = %w[https://github.com/example/repo.git http://git.example/repo ssh://git@git.example/repo
              git@github.com:example/repo.git].freeze
  NEVER = %w[--option -o helper::address].freeze
  LOCAL = %w[/srv/repo file:///srv/repo ../repo repo].freeze

  test "remote repositories are allowed; options and remote helpers never are" do
    [ false, true ].each do |isolated|
      SessionUid.stubs(:enabled?).returns(isolated)
      REMOTE.each { |address| assert_nil GitCloneSource.refusal(address), address }
      NEVER.each { |address| assert GitCloneSource.refusal(address), address }
    end
  end

  test "a local path is allowed only where sessions share the app's user" do
    SessionUid.stubs(:enabled?).returns(false)
    LOCAL.each { |address| assert_nil GitCloneSource.refusal(address), address }
    assert_includes GitCloneSource.env["GIT_ALLOW_PROTOCOL"].split(":"), "file"

    SessionUid.stubs(:enabled?).returns(true)
    LOCAL.each { |address| assert GitCloneSource.refusal(address), address }
    assert_not_includes GitCloneSource.env["GIT_ALLOW_PROTOCOL"].split(":"), "file"
  end

  test "every catalog root's repository can be cloned with isolation on" do
    SessionUid.stubs(:enabled?).returns(true)
    AgentRootsConfig.all.each { |root| assert_nil GitCloneSource.refusal(root.url), root.name }
  end
end
