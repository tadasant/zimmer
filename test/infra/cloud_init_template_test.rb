# frozen_string_literal: true

require "test_helper"

# cloud-init.yaml.tftpl is a Terraform `templatefile` template, and templatefile parses the
# WHOLE file as one template -- a `#` comment is not a comment to it. So a `${`/`%{` sequence
# anywhere, comments included, opens an expression, and a malformed one is a syntax error that
# surfaces nowhere but a `terraform apply` -- i.e. in a deploy, after review, on the box that
# was supposed to come up.
#
# These assertions are the cheap version of that feedback. They are not a Terraform parser;
# they catch the two ways this file actually breaks: an opener that never closes, and a
# variable the template reads but main.tf does not pass.
class CloudInitTemplateTest < ActiveSupport::TestCase
  TEMPLATE = Rails.root.join("infra/terraform/cloud-init.yaml.tftpl")
  MAIN_TF = Rails.root.join("infra/terraform/main.tf")

  # An opener of either kind: interpolation (`${`) or directive (`%{`).
  OPENER = /[$%]\{/
  # ...and one that closes on the same line, which every one in this file does.
  WELL_FORMED = /[$%]\{[^}\n]*\}/

  # Terraform builtins and directive keywords used inside the expressions here; everything
  # else an expression names must be a variable main.tf passes in.
  NON_VARIABLES = %w[if else endif for in endfor indent join].freeze

  setup do
    @template = File.read(TEMPLATE)
  end

  test "every interpolation opener closes on its own line" do
    malformed = @template.lines.each_with_index.filter_map do |line, i|
      next if line.scan(OPENER).size == line.scan(WELL_FORMED).size

      "  line #{i + 1}: #{line.strip}"
    end

    assert_empty malformed, <<~MSG
      Unterminated Terraform interpolation in #{TEMPLATE.basename}. templatefile parses this
      file whole -- COMMENTS INCLUDED -- so a `${` or `%{` in prose still opens an expression
      and fails `terraform apply` with a syntax error. Write "dollar-brace", not the literal
      sequence.

      #{malformed.join("\n")}
    MSG
  end

  test "every variable the template reads is one main.tf passes to templatefile" do
    passed = File.read(MAIN_TF)[/templatefile\(.*?\n(.*?)\n\s*\}\)/m, 1].to_s
      .scan(/^\s*(\w+)\s*=/).flatten.to_set

    assert_includes passed, "tailnet_hostname",
      "failed to parse main.tf's templatefile() block -- this test is reading the wrong thing"

    read = @template.scan(WELL_FORMED).flat_map do |token|
      token.gsub(/"[^"]*"/, "")      # drop string literals: join("\n", ...)
        .scan(/[a-z_][a-z0-9_]*/i)   # then every bare identifier
    end.uniq - NON_VARIABLES

    assert_empty read - passed.to_a, <<~MSG
      #{TEMPLATE.basename} interpolates variables that main.tf does not pass to templatefile().
      Terraform fails the apply on an unknown variable, so this never reaches the droplet.
    MSG
  end

  # The bug this guards: `- jq ... '{"a": {"b": "c"}}'` is not YAML. A plain scalar cannot
  # contain a colon-space, so that runcmd line opened an implicit mapping key and the whole
  # document failed to parse -- and cloud-init does not partially apply a cloud-config it
  # cannot parse, it runs NONE of it. The droplet would have come up with no Docker and no
  # Tailscale, unreachable over a tailnet it never joined.
  #
  # Nothing caught it, because `ignore_changes = [user_data]` means this file is rendered
  # exactly once, at droplet creation: a rendering that has not happened yet is a rendering
  # nobody has tested. Every combination of the gating variables is parsed here so that a
  # branch only one environment takes is checked before it reaches a boot.
  test "every combination of the gating variables renders to a parseable cloud-config" do
    [ true, false ].repeated_permutation(4) do |host_key, domain, node_exporter, tailscale|
      vars = {
        "ssh_host_ed25519_key" => host_key ? "key" : "",
        "domain" => domain ? "zimmer.example.com" : "",
        "node_exporter_enabled" => node_exporter,
        "tailscale_enabled" => tailscale
      }

      config = begin
        CloudInitRender.parse(vars)
      rescue Psych::SyntaxError => e
        flunk <<~MSG
          #{TEMPLATE.basename} renders to a cloud-config that is not valid YAML for
          #{vars.inspect}. cloud-init parses user_data with the same strictness and does NOT
          partially apply a document it rejects -- it runs nothing, so the droplet boots with
          no Docker and no Tailscale.

          #{e.message}
        MSG
      end

      assert_kind_of Hash, config
      assert config["runcmd"].present?, "runcmd vanished for #{vars.inspect}"
      assert config["write_files"].present?, "write_files vanished for #{vars.inspect}"
    end
  end

  # The host-side floor under bin/block-metadata-service: a REJECT in the host's DOCKER-USER
  # chain, re-applied whenever Docker starts. It must be present in every rendering (no gating
  # variable may drop it), installed after Docker is, and enabled so it survives a reboot.
  test "every rendering refuses the metadata service to containers, from a unit tied to docker" do
    [ true, false ].repeated_permutation(4) do |host_key, domain, node_exporter, tailscale|
      config = CloudInitRender.parse(
        "ssh_host_ed25519_key" => host_key ? "key" : "", "domain" => domain ? "zimmer.example.com" : "",
        "node_exporter_enabled" => node_exporter, "tailscale_enabled" => tailscale
      )
      files = config["write_files"].index_by { |f| f["path"] }

      script = files.fetch("/usr/local/sbin/zimmer-block-metadata")
      assert_equal "0755", script["permissions"]
      assert_includes script["content"], "iptables -w -C FORWARD -j DOCKER-USER",
        "a rule in a DOCKER-USER chain FORWARD never consults must fail the unit, not pass it"
      assert_includes script["content"], "iptables -w -C DOCKER-USER -d 169.254.169.254 -j REJECT"
      assert_includes script["content"], "iptables -w -I DOCKER-USER 1 -d 169.254.169.254 -j REJECT"
      refute_match(/OUTPUT/, script["content"], "the host's own processes (DigitalOcean's agents) still read the metadata service")

      unit = files.fetch("/etc/systemd/system/zimmer-metadata-block.service")["content"]
      %w[After=docker.service PartOf=docker.service WantedBy=docker.service Type=oneshot RemainAfterExit=yes].each do |line|
        assert_includes unit, line
      end

      runcmd = config["runcmd"].map(&:to_s)
      docker = runcmd.index("systemctl restart docker")
      enable = runcmd.index("systemctl enable --now zimmer-metadata-block.service")
      assert docker && enable, "runcmd must restart docker and then enable the metadata block"
      assert docker < enable, "DOCKER-USER exists only once Docker is up"
    end
  end

  # The bug this guards: downloads.nestybox.com's v0.7.0 URL began redirecting to a GitHub
  # asset that no longer existed, and `apt-get install /tmp/sysbox.deb || true` swallowed the
  # failure, so every new droplet came up without sysbox and said so nowhere (zimmer#1601's
  # staging check, run 49023207696). The package runs as root on every host, so it is also
  # verified against the SHA-256 nestybox publishes before dpkg ever sees it.
  SYSBOX_SHA256 = "eeff273671467b8fa351ab3d40709759462dc03d9f7b50a1b207b37982ce40a9"

  test "every rendering installs sysbox only after verifying its published checksum, and records a failure" do
    [ true, false ].repeated_permutation(2) do |tailscale, domain|
      runcmd = CloudInitRender.parse("tailscale_enabled" => tailscale, "domain" => domain ? "zimmer.example.com" : "")["runcmd"].map(&:to_s)
      install = runcmd.find { |cmd| cmd.include?("/tmp/sysbox.deb") && cmd.include?("apt-get install") }

      assert install, "runcmd no longer installs sysbox"
      assert_includes install, "#{SYSBOX_SHA256}  /tmp/sysbox.deb"
      assert_includes install, "sha256sum -c"
      assert install.index("sha256sum -c") < install.index("apt-get install -y /tmp/sysbox.deb"),
        "the checksum must be checked before the package is installed"
      assert_includes install, "https://github.com/nestybox/sysbox/releases/download/v0.7.0/sysbox-ce_0.7.0.linux_amd64.deb"
      refute_includes install, "downloads.nestybox.com", "that path redirects to an asset name that does not exist"
      assert_includes install, "/var/lib/zimmer/sysbox-install-failed", "a failed install must be recorded"
      services = runcmd.find { |cmd| cmd.include?("systemctl enable --now sysbox-mgr sysbox-fs") }
      assert_includes services.to_s, "/var/lib/zimmer/sysbox-install-failed", "sysbox services that fail to start must be recorded"
      refute_match(/sysbox\.deb\s*\|\|\s*true/, runcmd.join("\n"), "a swallowed install is the bug this guards")
      assert runcmd.index(install) < (runcmd.index { |cmd| cmd.include?("kamal_deploy.pub") } || runcmd.size),
        "the install must not be able to stop the deploy key being authorized; it records, it does not exit"
      refute_match(/^\s*exit\b/, install, "an exit here would skip Tailscale and the deploy keys, leaving the box unreachable")
    end
  end

  # The bug this guards: DigitalOcean force-expires root's password on a droplet created with
  # no DO-registered key (ssh_key_fingerprints is deliberately empty), and pam_unix then rejects
  # every real-OpenSSH session on :2222 AFTER publickey auth succeeds. Tailscale SSH does not run
  # pam_unix, so Kamal and CI stay green and nothing else catches a regression here.
  test "runcmd clears the forced root-password expiry before sshd starts serving" do
    runcmd = @template.split(/^runcmd:/m, 2).last

    usermod = runcmd.index("usermod -p '*' root")
    chage = runcmd.index(/^\s*-\s*chage -d .* -M -1 root/)
    restart = runcmd.index("systemctl restart ssh.socket ssh.service")

    assert usermod, "runcmd must drop DigitalOcean's root password (usermod -p '*' root)"
    assert chage, "runcmd must clear the forced-change flag and disable aging (chage -d <today> -M -1 root)"
    assert restart, "runcmd must restart ssh.socket + ssh.service"

    # Ordering is not a PAM requirement (it re-reads /etc/shadow per authentication); it keeps
    # :2222 from answering during a window where it would take a key and drop the session.
    assert usermod < restart, "neutralize the root password before the restart that serves :2222"
    assert chage < restart, "clear the expiry before the restart that serves :2222"
  end

  # An empty tailscale_auth_key is the no-Tailscale mode a second instance runs in (main.tf
  # passes `tailscale_enabled = false`). The box must not install or join Tailscale -- there
  # is no key to join with -- but everything a deploy over plain OpenSSH on :22 depends on
  # has to survive: the deploy key, key-only sshd, and the root-password fix.
  test "with Tailscale off the cloud-config installs and joins no tailnet, and keeps the deploy path" do
    with_ts = CloudInitRender.parse("tailscale_enabled" => true)["runcmd"].map(&:to_s)
    without = CloudInitRender.parse("tailscale_enabled" => false)["runcmd"].map(&:to_s)

    assert with_ts.any? { _1.start_with?("tailscale up") }, "the Tailscale branch lost `tailscale up`"
    assert with_ts.any? { _1.include?("tailscale.com/install.sh") }, "the Tailscale branch lost the install"
    refute without.any? { _1.start_with?("tailscale up") }, "no-Tailscale render still runs `tailscale up`"
    refute without.any? { _1.include?("tailscale.com/install.sh") }, "no-Tailscale render still installs Tailscale"

    assert_equal with_ts.reject { _1.include?("tailscale") }, without,
      "turning Tailscale off must remove exactly the Tailscale commands and nothing else"
    assert_includes without, "usermod -p '*' root"
    assert_includes without, "systemctl restart ssh.socket ssh.service"
  end

  # The bug this guards: the pinned host key was a write_files entry for
  # /etc/ssh/ssh_host_ed25519_key. write_files runs before cloud-init's ssh module, which
  # starts by deleting every /etc/ssh/ssh_host_*key* (ssh_deletekeys defaults to true) and
  # generating fresh ones -- so the droplet never presented the pinned key, and the first
  # client to connect with plain OpenSSH and strict host-key checking was refused with
  # REMOTE HOST IDENTIFICATION HAS CHANGED. The ssh module writes `ssh_keys` after its
  # delete step, which is why the key has to travel that way.
  test "a pinned host key is handed to cloud-init's ssh module, never to write_files" do
    pinned = CloudInitRender.parse("ssh_host_ed25519_key" => "key")
    unpinned = CloudInitRender.parse("ssh_host_ed25519_key" => "")

    assert_equal %w[ed25519_private ed25519_public], pinned["ssh_keys"]&.keys&.sort,
      "a supplied host key must render as top-level ssh_keys: { ed25519_private, ed25519_public }"
    refute pinned.key?("ssh_deletekeys"),
      "keep ssh_deletekeys at its default: the image's baked-in host keys must not survive"

    [ pinned, unpinned ].each do |config|
      host_key_files = config["write_files"].map { _1["path"] }.grep(%r{\A/etc/ssh/ssh_host_})
      assert_empty host_key_files,
        "write_files must not write host keys -- cloud-init's ssh module deletes them right after"
    end

    # The renderer substitutes a one-line placeholder, so a multi-line key never reaches the
    # parse above. indent(n, ...) pads every line but the first by n, so the call must sit at
    # exactly column n or the key's later lines fall out of the `|` block and cloud-init
    # rejects the whole document.
    key_line = @template[/^( *)\$\{indent\((\d+), ssh_host_ed25519_key\)\}/]
    assert key_line, "the private key must be interpolated with indent(n, ssh_host_ed25519_key) on its own line"
    assert_equal Regexp.last_match(2).to_i, Regexp.last_match(1).size,
      "indent()'s argument must equal the column the private key starts at"

    # ssh_keys switches off the module's own key generation, so runcmd restores RSA/ECDSA --
    # before the restart that makes the running sshd load them.
    runcmd = pinned["runcmd"].map(&:to_s)
    keygen = runcmd.index("ssh-keygen -A")
    assert keygen, "a pinned box must regenerate its RSA/ECDSA host keys (ssh-keygen -A)"
    assert keygen < runcmd.rindex("systemctl restart ssh.socket ssh.service"),
      "ssh-keygen -A must run before sshd's last restart"
    refute unpinned.key?("ssh_keys"), "no host key supplied, so cloud-init must generate its own"
    refute_includes unpinned["runcmd"], "ssh-keygen -A"
  end
end
