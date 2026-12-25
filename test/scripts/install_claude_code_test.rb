# frozen_string_literal: true

require "test_helper"
require "digest"
require "open3"

# Drives bin/install-claude-code against a release directory of its own, signed by a key
# made here. curl reads it over file://.
class InstallClaudeCodeTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("bin/install-claude-code").to_s
  PLATFORM = { "x86_64" => "linux-x64", "aarch64" => "linux-arm64" }[Etc.uname[:machine]]

  setup do
    skip "Linux only" unless Etc.uname[:sysname] == "Linux" && PLATFORM
    skip "needs gpg and jq" unless system("command -v gpg jq >/dev/null")

    # Long enough that gpg-agent could not make its socket in here: the script must not need one.
    @root = Dir.mktmpdir("install-claude-code-test")
    @home = File.join(@root, "home")
    @releases = File.join(@root, "releases")
    FileUtils.mkdir_p([ @home, @releases ])
    @key = make_key("one")
    %w[2.1.350 2.1.352 2.1.357].each { |version| publish(version) }
    File.write(File.join(@releases, "stable"), "2.1.352")
    File.write(File.join(@releases, "latest"), "2.1.357")
  end

  teardown do
    Array(@gpg_homes).each do |home|
      system("gpgconf", "--homedir", home, "--kill", "all", err: File::NULL)
      FileUtils.rm_rf(home)
    end
    FileUtils.rm_rf(@root) if @root
  end

  test "installs the stable channel, then has nothing to do" do
    assert_match(/Installed 2\.1\.352 \(was none/, install!)
    assert_equal "claude 2.1.352", `#{launcher}`.strip
    assert_match(/Already on 2\.1\.352/, install!)
  end

  test "an empty setting, which is how an unset one reaches the container, means stable" do
    assert_match(/Installed 2\.1\.352 \(was none, from stable\)/, install!("ZIMMER_CLAUDE_CODE_VERSION" => ""))
  end

  test "an exact version is taken early, and stable does not undo it until it passes it" do
    install!
    install!("ZIMMER_CLAUDE_CODE_VERSION" => "2.1.357")
    assert_equal "2.1.357", current

    assert_match(/Staying on 2\.1\.357: the stable channel is at 2\.1\.352/, install!)
    assert_equal "2.1.357", current

    publish("2.1.360")
    File.write(File.join(@releases, "stable"), "2.1.360")
    install!
    assert_equal "2.1.360", current
  end

  test "an exact version can be an older one" do
    install!
    install!("ZIMMER_CLAUDE_CODE_VERSION" => "2.1.350")
    assert_equal "2.1.350", current
  end

  test "a download that does not match its manifest is refused" do
    install!("ZIMMER_CLAUDE_CODE_VERSION" => "2.1.350")
    File.write(binary("2.1.352"), "#!/bin/sh\necho other")
    assert_refused(/does not match its checksum/)
  end

  test "a manifest edited after signing is refused" do
    install!("ZIMMER_CLAUDE_CODE_VERSION" => "2.1.350")
    File.write(manifest("2.1.352"), File.read(manifest("2.1.352")) + " ")
    assert_refused(/no valid signature by the Claude Code release key/)
  end

  test "a manifest signed by another key is refused, even when its key is the one supplied" do
    install!("ZIMMER_CLAUDE_CODE_VERSION" => "2.1.350")
    other = make_key("two")
    publish("2.1.352", key: other)
    assert_refused(/no valid signature by the Claude Code release key.*Staying on 2\.1\.350.*When the signing key changes/)
    assert_refused(/signed by a different key/, "CLAUDE_CODE_RELEASE_KEY" => other[:file])
  end

  test "an expired or revoked release key is refused" do
    install!("ZIMMER_CLAUDE_CODE_VERSION" => "2.1.350")
    expired = File.join(@root, "expired.asc")
    system(*@key[:gpg], "--passphrase", "", "--quick-set-expire", @key[:fingerprint], "seconds=1", exception: true)
    system(*@key[:gpg], "--armor", "--output", expired, "--export", exception: true)
    sleep 2
    assert_refused(/expired or revoked/, "CLAUDE_CODE_RELEASE_KEY" => expired)

    # A key of its own, so that this one is only revoked.
    other = make_key("two")
    publish("2.1.352", key: other)
    trusted = { "CLAUDE_CODE_RELEASE_FINGERPRINT" => other[:fingerprint] }
    revoked = File.join(@root, "revoked.asc")
    certificate = File.read(File.join(other[:home], "openpgp-revocs.d", "#{other[:fingerprint]}.rev")).sub(/^:-----BEGIN/, "-----BEGIN")
    IO.popen([ *other[:gpg], "--import" ], "w", err: File::NULL) { |io| io.write(certificate) }
    system(*other[:gpg], "--armor", "--output", revoked, "--export", exception: true)
    assert_refused(/expired or revoked/, trusted.merge("CLAUDE_CODE_RELEASE_KEY" => revoked))
    install!(trusted.merge("CLAUDE_CODE_RELEASE_KEY" => other[:file]))
    assert_equal "2.1.352", current, "the same key before it was revoked"
  end

  test "a genuine manifest of another release is refused" do
    install!("ZIMMER_CLAUDE_CODE_VERSION" => "2.1.350")
    %w[manifest.json manifest.json.sig].each do |name|
      FileUtils.cp(File.join(@releases, "2.1.350", name), File.join(@releases, "2.1.352", name))
    end
    assert_refused(/manifest is for another version/)
  end

  test "says why the key could not be read" do
    install!("ZIMMER_CLAUDE_CODE_VERSION" => "2.1.350")
    broken = File.join(@root, "broken.asc").tap { |path| File.write(path, "not a key") }
    assert_refused(/could not read the release key: gpg: no valid OpenPGP data/, "CLAUDE_CODE_RELEASE_KEY" => broken)
  end

  test "an unreachable channel and a name that is not a version leave things as they are" do
    install!("ZIMMER_CLAUDE_CODE_VERSION" => "2.1.350")
    assert_refused(/not a version/, "ZIMMER_CLAUDE_CODE_VERSION" => "../evil")
    assert_refused(/not a version/, "ZIMMER_CLAUDE_CODE_VERSION" => "last-verified")
    FileUtils.rm(File.join(@releases, "stable"))
    assert_refused(/could not read the stable channel/)
  end

  test "a launcher somebody else made is left alone" do
    FileUtils.mkdir_p(File.dirname(launcher))
    File.write(launcher, "mine")
    assert_match(/leaving it alone/, install!)
    assert_equal "mine", File.read(launcher)
  end

  test "keeps the running version and the two before it" do
    %w[2.1.350 2.1.352 2.1.357].each { |version| install!("ZIMMER_CLAUDE_CODE_VERSION" => version) }
    publish("2.1.358")
    oldest = File.join(versions, "2.1.350")
    File.utime(1.day.ago.to_time, 1.day.ago.to_time, oldest)
    install!("ZIMMER_CLAUDE_CODE_VERSION" => "2.1.358")
    assert_equal %w[2.1.352 2.1.357 2.1.358], Dir.children(versions).sort
  end

  test "a rollback keeps the version it left, and a killed install's leftovers are cleared" do
    %w[2.1.350 2.1.352 2.1.357 2.1.350].each { |version| install!("ZIMMER_CLAUDE_CODE_VERSION" => version) }
    leftover = File.join(versions, "..", ".install-abc123")
    FileUtils.mkdir_p(leftover)
    publish("2.1.358")
    install!("ZIMMER_CLAUDE_CODE_VERSION" => "2.1.358")
    assert_includes Dir.children(versions), "2.1.350"
    assert_not File.exist?(leftover)
  end

  # What Dockerfile.base does when the current release is refused.
  test "a refused signature exits 3, and the recorded release then installs by its checksum" do
    other = make_key("two")
    publish("2.1.352", key: other)
    output, status = run_script({})
    assert_equal 3, status.exitstatus, output
    assert_not File.exist?(launcher)

    record = File.join(@root, "last-verified")
    good = Digest::SHA256.file(binary("2.1.350")).hexdigest
    File.write(record, "# a comment\n2.1.350 other-platform #{"0" * 64}\n2.1.350 #{PLATFORM} #{"0" * 64}\n")
    output, status = run_script({ "CLAUDE_CODE_LAST_VERIFIED" => record }, "--last-verified")
    assert_equal 1, status.exitstatus, output
    assert_match(/2\.1\.350 does not match its checksum/, output)
    assert_not File.exist?(launcher)

    File.write(record, "2.1.350 #{PLATFORM} #{good}\n")
    output, status = run_script({ "CLAUDE_CODE_LAST_VERIFIED" => record }, "--last-verified")
    assert_predicate status, :success?, output
    assert_equal "claude 2.1.350", `#{launcher}`.strip
  end

  test "failures other than a refused signature do not exit 3, so the image build stops" do
    File.write(binary("2.1.352"), "tampered")
    assert_equal 1, run_script({}).last.exitstatus
    FileUtils.rm(File.join(@releases, "stable"))
    assert_equal 1, run_script({}).last.exitstatus
    assert_includes Rails.root.join("Dockerfile.base").read,
      "RUN ./bin/install-claude-code || { [ $? -eq 3 ] && ./bin/install-claude-code --last-verified; }"
  end

  test "the recorded release is one version, with a checksum for each platform" do
    rows = Rails.root.join("config/claude_code/last-verified").readlines.reject { |line| line.start_with?("#") }.map(&:split)
    assert_equal %w[linux-arm64 linux-x64], rows.map(&:second).sort
    assert_equal 1, rows.map(&:first).uniq.size
    rows.each { |row| assert_match(/\A\h{64}\z/, row.third) }
  end

  test "the key in the repository is the one Anthropic documents" do
    listed = `gpg --show-keys --with-colons #{Rails.root.join("config/claude_code/release-key.asc")} 2>/dev/null`
    fingerprint = File.read(SCRIPT)[/CLAUDE_CODE_RELEASE_FINGERPRINT:-(\h{40})/, 1]
    assert_includes listed, "fpr:::::::::#{fingerprint}:"
  end

  private

  def launcher = File.join(@home, ".local/bin/claude")
  def versions = File.join(@home, ".local/share/claude/versions")
  def current = File.basename(File.readlink(launcher))
  def binary(version) = File.join(@releases, version, PLATFORM, "claude")
  def manifest(version) = File.join(@releases, version, "manifest.json")

  def run_script(env, *arguments)
    Open3.capture2e({
      "HOME" => @home, "ZIMMER_CLAUDE_CODE_VERSION" => nil, "CLAUDE_CODE_RELEASES_URL" => "file://#{@releases}",
      "CLAUDE_CODE_RELEASE_KEY" => @key[:file], "CLAUDE_CODE_RELEASE_FINGERPRINT" => @key[:fingerprint]
    }.merge(env), SCRIPT, *arguments)
  end

  def install!(env = {})
    output, status = run_script(env)
    assert_predicate status, :success?, output
    output
  end

  def assert_refused(message, env = {})
    before = [ current, Dir.children(versions).sort ]
    output, status = run_script(env)
    assert_not status.success?, output
    assert_match message, output
    assert_equal before, [ current, Dir.children(versions).sort ]
    assert_empty Dir.glob(File.join(versions, "..", ".install-??????"), File::FNM_DOTMATCH)
  end

  def make_key(name)
    # A short path: gpg-agent's socket lives here and has a length limit.
    home = Dir.mktmpdir("g", "/tmp")
    File.chmod(0o700, home)
    (@gpg_homes ||= []) << home
    gpg = [ "gpg", "--homedir", home, "--batch", "--quiet" ]
    system(*gpg, "--passphrase", "", "--quick-gen-key", "#{name}@example.com", "ed25519", "sign", "never", err: File::NULL, exception: true)
    file = File.join(@root, "#{name}.asc")
    system(*gpg, "--armor", "--output", file, "--export", exception: true)
    fingerprint = IO.popen([ *gpg, "--with-colons", "--list-keys" ], err: File::NULL, &:read)[/^fpr:+(\h{40}):/, 1]
    { file: file, fingerprint: fingerprint, gpg: gpg, home: home }
  end

  def publish(version, key: @key)
    FileUtils.mkdir_p(File.dirname(binary(version)))
    File.write(binary(version), "#!/bin/sh\necho claude #{version}\n")
    checksum = Digest::SHA256.file(binary(version)).hexdigest
    File.write(manifest(version), JSON.generate("version" => version, "platforms" => { PLATFORM => { "checksum" => checksum } }))
    system(*key[:gpg], "--yes", "--detach-sign", "--output", "#{manifest(version)}.sig", manifest(version), exception: true)
  end
end
