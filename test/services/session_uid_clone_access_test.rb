# frozen_string_literal: true

require "test_helper"
require "open3"

# What the app may do in a clone an isolated session owns, with real uids: the app's own
# code, run as uid 1000 with the entrypoint's capabilities, against clones other uids own
# and rearrange while it works. Writes, deletes, a fork's copy, and the install of a
# generated config. test/containers/session_uid_clone_access.rb is what runs.
#
# Like session_uid_boundary_test.rb it needs Docker, skips without it, and fails under CI.
class SessionUidCloneAccessTest < ActiveSupport::TestCase
  IMAGE = "ruby:3.4.13-slim-bookworm"
  SCENARIO = "test/containers/session_uid_clone_access.rb"

  # Active Support and the pure-Ruby gems it loads. Gems with native extensions come from
  # the image's own Ruby.
  GEMS = %w[activesupport concurrent-ruby i18n tzinfo connection_pool securerandom].freeze

  setup do
    _out, _err, status = Open3.capture3("docker", "info")
    unless status.success?
      flunk "Docker is required for the clone access test under CI" if ENV["CI"].present?
      skip "Docker is not available; the clone access test runs under CI"
    end
  end

  test "nothing a session puts in its clone redirects what the app reads, writes, copies or installs" do
    out, err, status = run_scenario

    assert status.success?, "the scenario failed:\n#{out}\n#{err}"
    assert_empty out.lines.grep(/^FAIL/), err
    assert_equal "done", out.lines.last.strip
    assert_equal Rails.root.join(SCENARIO).read.scan(/^\s*check\(/).size - 1 + 4, out.lines.grep(/^ok /).size,
      "a check did not report:\n#{out}"
  end

  private

  def run_scenario
    libraries = GEMS.filter_map { |name| Gem.loaded_specs[name] }
    mounts = libraries.flat_map { |spec| [ "-v", "#{spec.full_gem_path}:/gems/#{spec.name}:ro" ] }
    includes = libraries.flat_map { |spec| spec.require_paths.map { |path| "-I/gems/#{spec.name}/#{path}" } }
    caps = Rails.root.join("bin/docker-entrypoint").read[/zimmer_caps="([^"]+)"/, 1]

    root = <<~SH
      set -e
      groupadd -g 1000 rails && useradd -u 1000 -g 1000 -m -d /home/rails rails
      chmod 0711 /home/rails
      mkdir -p /srv/clones /srv/homes && chown 1000:1000 /srv/clones /srv/homes && chmod 0711 /srv/clones /srv/homes
      export HOME=/home/rails
      exec setpriv --reuid=1000 --regid=1000 --init-groups --inh-caps="#{caps}" --ambient-caps="#{caps}" \
        ruby #{includes.join(' ')} /app/#{SCENARIO}
    SH

    Open3.capture3("docker", "run", "--rm", "-i", "-e", "ZIMMER_SESSION_UID=1",
      "-v", "#{Rails.root.join('app')}:/app/app:ro", "-v", "#{Rails.root.join('test/containers')}:/app/test/containers:ro",
      *mounts, IMAGE, "/bin/bash", "-s", stdin_data: root)
  end
end
