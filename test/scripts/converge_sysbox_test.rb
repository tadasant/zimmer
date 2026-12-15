# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "open3"
require "digest"
require "json"

# Drives scripts/converge-sysbox.sh against a fake host. `ssh` is stubbed on PATH and runs
# the remote script locally under `sh` (dash on the droplet), with daemon.json and the
# sysbox-runc binary rerooted into a throwaway directory, and apt-get, dpkg-query, curl,
# systemctl and cloud-init stubbed. So these tests assert what lands on a box, not the
# strings the script meant to send.
#
# The case that matters most is the one staging hit on 2026-12-12: daemon.json names the
# sysbox-runc runtime, the binary is missing, and a container (Caddy) exists. The apt-get
# stub reproduces the package's own refusal in that state -- it will not install while
# containers exist unless daemon.json already has `bip` and `default-address-pools` -- so a
# script that stops pre-seeding those keys fails here instead of on the droplet.
class ConvergeSysboxTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("scripts", "converge-sysbox.sh")
  CLOUD_INIT = Rails.root.join("infra", "terraform", "cloud-init.yaml.tftpl")
  WORKFLOW = Rails.root.join(".github", "workflows", "deploy-staging.yml")

  FAKE_DEB = "not really a deb\n"

  SSH_STUB = <<~'SH'
    printf '%s\t' "$@" >> "$CALLS"; printf '\n' >> "$CALLS"
    remote="$(mktemp)"
    sed -e "s#^runc_bin=/usr/bin/sysbox-runc#runc_bin=${FAKEROOT}/usr/bin/sysbox-runc#" \
        -e "s#^daemon_json=/etc/docker/daemon.json#daemon_json=${FAKEROOT}/etc/docker/daemon.json#" \
        -e "s#^SYSBOX_SHA256=.*#SYSBOX_SHA256=${FIXTURE_SHA:-0000}#" > "$remote"
    sh "$remote"
    rc=$?
    rm -f "$remote"
    exit $rc
  SH

  CLOUD_INIT_STUB = 'echo "status: done"'

  DPKG_QUERY_STUB = <<~'SH'
    [ -e "$FAKEROOT/state/pkg" ] || exit 1
    case "$*" in
      *Version*) cat "$FAKEROOT/state/version" 2>/dev/null || printf "$PINNED.linux" ;;
      *) printf 'install ok installed' ;;
    esac
  SH

  CURL_STUB = <<~'SH'
    echo "curl $*" >> "$CALLS"
    out=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then out="$2"; shift; fi
      shift
    done
    printf 'not really a deb\n' > "$out"
  SH

  # Mirrors the package's debconf `config` script: with containers present and no bip /
  # default-address-pools lines (indented, as it greps for them), it refuses.
  APT_GET_STUB = <<~'SH'
    echo "apt-get $*" >> "$CALLS"
    last=""
    for a in "$@"; do last="$a"; done
    case "$last" in
      *.deb)
        dj="$FAKEROOT/etc/docker/daemon.json"
        if [ -e "$FAKEROOT/state/containers" ] && \
           ! { grep -Eq '^[ ]+"bip": "[0-9.]+' "$dj" && grep -Eq '^[ ]+"default-address-pools"' "$dj"; }; then
          echo "The Sysbox installer requires a docker service restart ... existing Docker containers."
          exit 100
        fi
        touch "$FAKEROOT/state/pkg"
        mkdir -p "$FAKEROOT/usr/bin"
        printf '#!/bin/sh\n' > "$FAKEROOT/usr/bin/sysbox-runc"
        chmod +x "$FAKEROOT/usr/bin/sysbox-runc"
        ;;
    esac
  SH

  SYSTEMCTL_STUB = <<~'SH'
    echo "systemctl $*" >> "$CALLS"
    s="$FAKEROOT/state"
    case "$1" in
      is-enabled) [ -e "$s/enabled" ] ;;
      is-active) [ -e "$s/active" ] ;;
      enable) touch "$s/enabled" "$s/active" ;;
      *) exit 0 ;;
    esac
  SH

  # `ip -4 route show`, from a fixture file. Empty unless a test writes routes.
  IP_STUB = 'cat "$FAKEROOT/state/routes" 2>/dev/null; exit 0'

  MERGED_DAEMON_JSON = {
    "runtimes" => { "sysbox-runc" => { "path" => "/usr/bin/sysbox-runc" } },
    "features" => { "time-namespaces" => false }
  }.freeze

  class Host
    attr_reader :root, :calls

    def initialize(dir)
      @dir = dir
      @root = File.join(dir, "fakeroot")
      @calls = File.join(dir, "calls.log")
      FileUtils.mkdir_p(File.join(@root, "state"))
      FileUtils.mkdir_p(File.join(@root, "etc/docker"))
      FileUtils.touch(@calls)
      stub("ssh", SSH_STUB)
      stub("cloud-init", CLOUD_INIT_STUB)
      stub("dpkg-query", DPKG_QUERY_STUB)
      stub("curl", CURL_STUB)
      stub("apt-get", APT_GET_STUB)
      stub("systemctl", SYSTEMCTL_STUB)
      stub("ip", IP_STUB)
    end

    def bin = File.join(@dir, "bin")

    def stub(name, body)
      FileUtils.mkdir_p(bin)
      path = File.join(bin, name)
      File.write(path, "#!/bin/sh\n#{body}\n")
      File.chmod(0o755, path)
    end

    def daemon_json_path = File.join(@root, "etc/docker/daemon.json")
    def daemon_json = JSON.parse(File.read(daemon_json_path))
    def write_daemon_json(hash) = File.write(daemon_json_path, JSON.pretty_generate(hash) + "\n")
    def flag(name) = FileUtils.touch(File.join(@root, "state", name))
    def log = File.read(@calls)

    # What cloud-init leaves when its sysbox install worked.
    def healthy!
      %w[pkg enabled active].each { |f| flag(f) }
      FileUtils.mkdir_p(File.join(@root, "usr/bin"))
      File.write(File.join(@root, "usr/bin/sysbox-runc"), "#!/bin/sh\n")
      File.chmod(0o755, File.join(@root, "usr/bin/sysbox-runc"))
      write_daemon_json(MERGED_DAEMON_JSON.merge("bip" => "172.20.0.1/16"))
    end

    # Staging on 2026-12-12: daemon.json names the runtime, nothing else is there, and
    # Caddy is running.
    def broken_like_staging!
      write_daemon_json(MERGED_DAEMON_JSON)
      flag("containers")
    end

    def converge(fixture_sha: Digest::SHA256.hexdigest(FAKE_DEB))
      env = {
        "PATH" => [ bin, ENV["PATH"] ].join(File::PATH_SEPARATOR),
        "FAKEROOT" => @root, "CALLS" => @calls, "FIXTURE_SHA" => fixture_sha,
        "PINNED" => File.read(SCRIPT)[/^SYSBOX_VERSION=(\S+)$/, 1]
      }
      stdout, stderr, status = Open3.capture3(env, "bash", SCRIPT.to_s, "testhost")
      [ status.exitstatus, stdout + stderr ]
    end
  end

  def with_host
    Dir.mktmpdir { |dir| yield Host.new(dir) }
  end

  test "a healthy host is left alone: no download, no install, no docker restart" do
    with_host do |host|
      host.healthy!
      before = File.read(host.daemon_json_path)

      code, out = host.converge

      assert_equal 0, code, out
      assert_match(/result: already converged/, out)
      assert_no_match(/::warning::/, out)
      assert_no_match(/^curl /, host.log)
      assert_no_match(/^apt-get /, host.log)
      assert_no_match(/restart docker/, host.log)
      assert_equal JSON.parse(before), host.daemon_json
    end
  end

  test "a host on another sysbox version is reported and not touched" do
    with_host do |host|
      host.healthy!
      File.write(File.join(host.root, "state", "version"), "0.6.7.linux")

      code, out = host.converge

      assert_equal 0, code, out
      assert_match(/::warning::This host runs sysbox 0\.6\.7\.linux; the pin is/, out)
      assert_match(/result: already converged/, out)
      assert_no_match(/^(curl|apt-get) /, host.log)
    end
  end

  test "repairs the 2026-12-12 staging state despite a running container" do
    with_host do |host|
      host.broken_like_staging!

      code, out = host.converge

      assert_equal 0, code, out
      assert_match(/result: repaired/, out)
      assert_match(%r{^apt-get .*install -y fuse3 jq rsync$}, host.log)
      assert_match(%r{^apt-get .*install -y .*\.deb$}, host.log)
      assert_match(/systemctl enable --now sysbox.service/, host.log)
      assert_match(/systemctl restart docker/, host.log)

      dj = host.daemon_json
      assert_equal "/usr/bin/sysbox-runc", dj.dig("runtimes", "sysbox-runc", "path")
      assert_equal false, dj.dig("features", "time-namespaces")
      assert_equal "172.20.0.1/16", dj["bip"]
      assert_equal [ { "base" => "172.25.0.0/16", "size" => 24 } ], dj["default-address-pools"]
    end
  end

  test "a stopped sysbox.service is started without restarting docker" do
    with_host do |host|
      host.healthy!
      FileUtils.rm_f(File.join(host.root, "state", "active"))

      code, out = host.converge

      assert_equal 0, code, out
      assert_match(/systemctl enable --now sysbox.service/, host.log)
      assert_no_match(/restart docker/, host.log)
      assert_no_match(/^apt-get /, host.log)
    end
  end

  test "refuses to seed docker subnets that overlap a routed network" do
    with_host do |host|
      host.broken_like_staging!
      File.write(File.join(host.root, "state", "routes"), "172.20.0.0/16 dev br-abc proto kernel scope link\n")
      before = File.read(host.daemon_json_path)

      code, out = host.converge

      assert_equal 1, code, out
      assert_match(/already routed on this host/, out)
      assert_no_match(/\.deb$/, host.log.lines.grep(/^apt-get/).join)
      assert_equal before, File.read(host.daemon_json_path)
    end
  end

  test "a second run after a repair changes nothing" do
    with_host do |host|
      host.broken_like_staging!
      assert_equal 0, host.converge.first
      File.write(host.calls, "")

      code, out = host.converge

      assert_equal 0, code, out
      assert_match(/result: already converged/, out)
      assert_no_match(/^apt-get /, host.log)
      assert_no_match(/restart docker/, host.log)
    end
  end

  test "keeps existing daemon.json keys and an existing bip" do
    with_host do |host|
      host.write_daemon_json("log-driver" => "json-file", "bip" => "172.30.0.1/16")
      host.flag("containers")

      code, out = host.converge

      assert_equal 0, code, out
      dj = host.daemon_json
      assert_equal "json-file", dj["log-driver"]
      assert_equal "172.30.0.1/16", dj["bip"]
      assert_equal "/usr/bin/sysbox-runc", dj.dig("runtimes", "sysbox-runc", "path")
    end
  end

  test "a checksum mismatch installs nothing and fails" do
    with_host do |host|
      host.broken_like_staging!
      before = File.read(host.daemon_json_path)

      code, out = host.converge(fixture_sha: "0" * 64)

      assert_equal 1, code, out
      assert_match(/does not match the pinned sha256/, out)
      assert_no_match(/\.deb$/, host.log.lines.grep(/^apt-get/).join)
      assert_no_match(/restart docker/, host.log)
      assert_equal before, File.read(host.daemon_json_path)
    end
  end

  test "cloud-init and the converge script pin the same sysbox .deb" do
    script = File.read(SCRIPT)
    template = File.read(CLOUD_INIT)

    url = script[/^SYSBOX_URL=(\S+)$/, 1]
    sha = script[/^SYSBOX_SHA256=([0-9a-f]{64})$/, 1]
    assert url, "SYSBOX_URL is gone from #{SCRIPT}"
    assert sha, "SYSBOX_SHA256 is gone from #{SCRIPT}"

    assert_equal url, template[/^\s*sysbox_url=(\S+)$/, 1],
      "cloud-init and scripts/converge-sysbox.sh download different sysbox .debs; bump them together"
    assert_equal sha, template[/^\s*sysbox_sha=([0-9a-f]{64})$/, 1],
      "cloud-init and scripts/converge-sysbox.sh pin different sysbox checksums; bump them together"
    assert_match %r{\Ahttps://github\.com/nestybox/sysbox/releases/download/}, url,
      "pin the GitHub release asset, not the downloads.nestybox.com redirect that broke on 2026-12-12"
    # The install must be gated on the checksum by `&&`. A `( set -e; ... ) || echo`
    # subshell looks equivalent and is not: errexit is ignored inside anything `||` tests.
    assert_match %r{sha256sum -c - \\\n\s*&& apt-get install -y /tmp/sysbox\.deb}, template,
      "cloud-init must install the sysbox .deb only after its checksum verified"
  end

  test "the staging deploy converges sysbox before it preflights it" do
    workflow = YAML.safe_load(File.read(WORKFLOW))
    steps = workflow.dig("jobs", "deploy", "steps")
    names = steps.map { |s| s["name"] }

    converge = names.index("Converge sysbox (install or repair)")
    preflight = names.index("Preflight the droplet's sysbox runtime")
    assert converge, "the converge step is gone from #{WORKFLOW}"
    assert preflight, "the sysbox preflight is gone from #{WORKFLOW}"
    assert_operator converge, :<, preflight

    step = steps[converge]
    assert_equal "${{ inputs.nested_docker }}", step["if"]
    assert_includes step["run"], "scripts/converge-sysbox.sh"
  end

  # The preflight's uid check once parsed ssh's "Warning: Permanently added ..." line as the
  # uid_map and passed on the word "Permanently". Run its parser over real captured shapes.
  test "the preflight reads the host uid only off a uid_map line" do
    steps = YAML.safe_load(File.read(WORKFLOW)).dig("jobs", "deploy", "steps")
    run = steps.find { |s| s["name"] == "Preflight the droplet's sysbox runtime" }["run"]
    assert_includes run, "ssh -o LogLevel=ERROR"
    parser = run[/host_uid=\$\(echo "\$\{map\}" \| awk '([^']+)'\)/, 1]
    assert parser, "the preflight no longer derives host_uid with awk; update this test"

    parse = ->(map) { Open3.capture2("awk", parser, stdin_data: map).first.strip }
    assert_equal "100000", parse.call("Warning: Permanently added 'h' (ED25519) to the list of known hosts.\n         0     100000      65536\n")
    assert_equal "0", parse.call("         0          0 4294967295\n")
    assert_equal "", parse.call("Warning: Permanently added 'h' (ED25519) to the list of known hosts.\n")
    assert_includes run, 'if [ -z "${host_uid}" ]; then'
  end
end
