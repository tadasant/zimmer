# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "open3"

# bin/block-metadata-service against a fake iptables that keeps its rules in a
# file, so the add-once logic and the exit status are exercised with no
# CAP_NET_ADMIN. That the rules really refuse the metadata service was proven
# against real iptables and a nested dockerd (see the PR that added it).
class BlockMetadataServiceTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("bin", "block-metadata-service").to_s

  FAKE_IPTABLES = <<~'SH'
    #!/bin/bash
    # args: -w <op> <chain> [rule...]; rules live one per line in $RULES.
    shift # -w
    op="$1"; chain="$2"; shift 2
    rule="$chain $*"
    echo "$op $rule" >> "$RULES.calls"
    [ -n "${FAIL_CHAIN:-}" ] && [ "$chain" = "$FAIL_CHAIN" ] && [ "$op" = "-I" ] && exit 1
    case "$op" in
      -N) grep -qx "chain $chain" "$RULES" 2>/dev/null && exit 1; echo "chain $chain" >> "$RULES" ;;
      -C) grep -qxF "$rule" "$RULES" 2>/dev/null ;;
      -I) shift; echo "$chain $*" >> "$RULES" ;; # drop the position
    esac
  SH

  def run_script(dir, env = {})
    Open3.capture2e({ "IPTABLES" => File.join(dir, "iptables"), "RULES" => File.join(dir, "rules") }.merge(env), SCRIPT)
  end

  def with_fake_iptables
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "iptables"), FAKE_IPTABLES)
      File.chmod(0o755, File.join(dir, "iptables"))
      yield dir
    end
  end

  test "rejects the metadata address in OUTPUT and DOCKER-USER, once however often it runs" do
    with_fake_iptables do |dir|
      2.times do
        _out, status = run_script(dir)
        assert_predicate status, :success?
      end

      rules = File.readlines(File.join(dir, "rules"), chomp: true)
      assert_equal [ "chain DOCKER-USER", "OUTPUT -d 169.254.169.254 -j REJECT", "DOCKER-USER -d 169.254.169.254 -j REJECT" ], rules
      inserts = File.readlines(File.join(dir, "rules.calls"), chomp: true).grep(/\A-I /)
      assert_equal [ "-I OUTPUT 1 -d 169.254.169.254 -j REJECT", "-I DOCKER-USER 1 -d 169.254.169.254 -j REJECT" ], inserts
    end
  end

  test "exits nonzero when a rule cannot be added, after still trying the other" do
    with_fake_iptables do |dir|
      _out, status = run_script(dir, "FAIL_CHAIN" => "OUTPUT")

      refute_predicate status, :success?
      assert_includes File.readlines(File.join(dir, "rules"), chomp: true), "DOCKER-USER -d 169.254.169.254 -j REJECT"
    end
  end
end
