# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"

# The privilege drop `bin/docker-entrypoint` performs when the container starts as root.
#
# This exists because of the 2026-08-13 production freeze. Nested Docker runs the worker
# with `user: "0:0"`, and Docker derives HOME from `--user`, so HOME was `/root`. `setpriv`
# changes credentials and NOT the environment, so the app then ran as uid 1000 with
# HOME=/root -- a directory that is mode 0700 and owned by root.
#
# libpq probes `$HOME/.postgresql/postgresql.crt` on every TLS connection and tolerates
# only ENOENT/ENOTDIR; EACCES is fatal. So the worker opened no database connection at all
# for ten hours: it booted, it logged, it claimed nothing, and every container-shaped check
# stayed green because the container really was up.
#
# The old test suite could not have caught that: it read the entrypoint as text. These
# tests RUN it, with `id`, `getent` and `setpriv` stubbed on PATH, and assert the
# environment it actually hands to the app. Nothing here needs root.
#
# What these tests deliberately do not cover is the real thing -- a worker under
# `sysbox-runc` draining a real job -- because CI has no sysbox runtime and no user
# namespace. That is verified on staging; see docs/operate/nested-docker.md.
class DockerEntrypointPrivilegeDropTest < ActiveSupport::TestCase
  ENTRYPOINT = Rails.root.join("bin/docker-entrypoint").to_s

  # Stubs the three commands the root branch shells out to, so it can run unprivileged:
  #
  #   id       -- claim to be uid 0, which is what puts us on the branch at all
  #   getent   -- answer the passwd lookup with a home we control, so the assertion does
  #               not depend on whether /home/rails exists on the CI runner
  #   setpriv  -- stand in for both calls the entrypoint makes: the probe, whose `test`
  #               it runs (as this process's own uid, via bash's builtin -- so these
  #               tests cover the entrypoint's logic, NOT setpriv's ability to assume
  #               uid 1000), and the final re-exec, which reports the environment
  #               instead of running the app. It echoes its own argv first, because
  #               WHICH credentials it is asked for is half of what this file guards:
  #               a handover that re-exec'd as `--reuid=0` would leave the app running
  #               as root, which is the thing the whole block exists to prevent, and
  #               a stub that swallowed its flags could not tell the difference.
  #   chown    -- the reclaim sweep's only side effect, recorded rather than performed
  #               (these tests are not root, and `find`/`chown` are the sweep's whole
  #               implementation, so its argv IS its behaviour)
  #   find     -- records argv and then hands off to the real binary, so the sweep's
  #               scope is assertable without faking what it actually finds.
  #               `find_emits:` instead makes it print a fixed NUL-separated list,
  #               which is the only way to assert what the sweep DOES with a hit on
  #               a machine whose own uid is 1000 and which therefore cannot create
  #               one.
  #
  # Those last two record to a file rather than to stdout, and the file is the third
  # element `run_entrypoint` returns. They have no usable stream: the sweep redirects
  # find's stdout into the list it is building, and both its stderr and xargs' into
  # /dev/null, so anything either stub printed would land in the data or be discarded.
  #
  #   sleep    -- fails, which ends the `while sleep` repeat loop after zero
  #               iterations. The loop is forked and inherits stdout, so a real sleep
  #               would hold the pipe `IO.popen` reads until the interval elapsed --
  #               forever, at the default 60s, since the loop never ends on its own.
  #               `sleep_succeeds_once:` lets one iteration through instead. Note
  #               that this stub is also on PATH for the dockerd wait loop, where a
  #               failing `sleep` is the last command in the body and would abort the
  #               script under `-e`; no test reaches that loop today, because the
  #               user-namespace guard exits first.
  #
  # Pass `passwd: nil` to make the lookup find no uid 1000 at all.
  #
  # `cgroup_fs_root:` points the delegation block (which the entrypoint derives from
  # ZIMMER_SESSION_CGROUP_ROOT's parent) at a directory the test controls. It defaults to
  # one inside the stubs tmpdir that has no `cgroup.controllers`, so the block returns
  # immediately -- which is both what a machine without cgroup v2 does and what keeps every
  # other test in this file away from the runner's real /sys/fs/cgroup.
  def run_entrypoint(app_home:, env: {}, app_name: "rails", passwd: :present, sleep_succeeds_once: false,
    find_emits: nil, cgroup_fs_root: nil, entrypoint: ENTRYPOINT, path_prefix: nil)
    Dir.mktmpdir do |stubs|
      write_stub stubs, "id", <<~SH
        #!/bin/bash
        if [ "$1" = "-u" ]; then echo 0; else exit 0; fi
      SH

      write_stub stubs, "getent", passwd.nil? ? "#!/bin/bash\nexit 2\n" : <<~SH
        #!/bin/bash
        echo "#{app_name}:x:1000:1000::#{app_home}:/bin/bash"
      SH

      # The entrypoint falls back to awk over the real /etc/passwd, which on a CI
      # runner does have a uid 1000. Stub it out too, or "no app user" is untestable.
      write_stub stubs, "awk", "#!/bin/bash\nexit 0\n" if passwd.nil?

      write_stub stubs, "setpriv", <<~SH
        #!/bin/bash
        echo "SETPRIV-ARGV $*"
        while [[ "$1" == --* ]]; do shift; done
        if [ "$1" = "test" ]; then shift; test "$@"; exit $?; fi
        echo "DROPPED HOME=$HOME USER=$USER LOGNAME=$LOGNAME"
      SH

      stub_log = File.join(stubs, "stub.log")

      write_stub stubs, "chown", <<~SH
        #!/bin/bash
        echo "CHOWN-ARGV $*" >> "#{stub_log}"
      SH

      write_stub stubs, "find", if find_emits
        <<~SH
          #!/bin/bash
          echo "FIND-ARGV $*" >> "#{stub_log}"
          printf '%s\\0' #{find_emits.map { |p| "'#{p}'" }.join(' ')}
        SH
      else
        <<~SH
          #!/bin/bash
          echo "FIND-ARGV $*" >> "#{stub_log}"
          exec #{real_find} "$@"
        SH
      end

      write_stub stubs, "sleep", sleep_succeeds_once ? <<~SH : "#!/bin/bash\nexit 1\n"
        #!/bin/bash
        marker="$(dirname "$0")/.slept"
        if [ -e "$marker" ]; then exit 1; fi
        : > "$marker"
        exit 0
      SH

      # `-e` explicitly: the shebang carries it, and `bash <script>` does not honour a
      # shebang, so without it this would exercise a shell the container never runs.
      cgroup_fs_root ||= FileUtils.mkdir_p(File.join(stubs, "cgroupfs")).first
      full_env = {
        "PATH" => [ path_prefix, stubs, ENV["PATH"] ].compact.join(":"),
        "ZIMMER_SESSION_CGROUP_ROOT" => File.join(cgroup_fs_root, "zimmer.sessions")
      }.merge(env)
      output = IO.popen(full_env, [ "bash", "-e", entrypoint.to_s, "true" ], err: %i[child out], &:read)
      [ output, $?.exitstatus, File.exist?(stub_log) ? File.read(stub_log) : "" ]
    end
  end

  # The sweep stub delegates to the real thing rather than faking results, so the
  # `! -uid 1000` predicate is exercised and not merely spelled.
  def real_find
    @real_find ||= %w[/usr/bin/find /bin/find].find { |p| File.executable?(p) } ||
      raise("no find binary to delegate to")
  end

  def write_stub(dir, name, body)
    path = File.join(dir, name)
    File.write(path, body)
    File.chmod(0o755, path)
  end

  # The regression itself. Against the entrypoint as it shipped on 2026-08-13 this asserts
  # HOME=/root and fails.
  test "the privilege drop rewrites a root HOME to the app user's" do
    Dir.mktmpdir do |app_home|
      output, status = run_entrypoint(app_home: app_home, env: { "HOME" => "/root" })

      assert_equal 0, status, output
      assert_match(/DROPPED HOME=#{Regexp.escape(app_home)}\b/, output,
        "the app would run as uid 1000 with HOME=/root, which it cannot read -- libpq " \
        "fails every TLS connection with EACCES and the worker claims no jobs")
      refute_match(%r{HOME=/root}, output)
    end
  end

  # HOME is the one that broke production, but USER/LOGNAME describe the same identity and
  # a process that disagrees with itself about who it is is its own class of surprise.
  test "the privilege drop rewrites USER and LOGNAME to the app user" do
    Dir.mktmpdir do |app_home|
      output, = run_entrypoint(app_home: app_home, env: { "HOME" => "/root", "USER" => "root", "LOGNAME" => "root" })

      assert_match(/USER=rails\b/, output)
      assert_match(/LOGNAME=rails\b/, output)
    end
  end

  # A HOME the app cannot write is precisely the ten-hour outage, so the entrypoint must
  # fail loudly rather than hand over. A container that refuses to start is a failed
  # deploy; one that starts and quietly claims nothing is not.
  test "the entrypoint refuses to drop into a HOME the app user cannot write" do
    output, status = run_entrypoint(
      app_home: "/nonexistent-#{SecureRandom.hex(6)}",
      env: { "HOME" => "/root" }
    )

    assert_equal 1, status, "expected the entrypoint to refuse, got:\n#{output}"
    assert_match(/Refusing to start/, output)
    refute_match(/DROPPED/, output, "it handed over anyway")
  end

  # #496 item 2. The covered refusal above is ENOENT -- a HOME that is not there at all.
  # The route that actually froze production is EACCES: a HOME that exists, and that uid
  # 1000 cannot traverse. `/root` at mode 0700 is exactly that shape, and libpq treats the
  # two differently -- ENOENT it tolerates, EACCES is fatal -- so the tolerated one is a
  # poor stand-in for the fatal one.
  test "the entrypoint refuses a HOME that exists but the app user cannot traverse" do
    skip "running as root, which ignores the mode bits this case is made of" if Process.uid.zero?

    Dir.mktmpdir do |app_home|
      File.chmod(0o000, app_home)

      output, status = run_entrypoint(app_home: app_home, env: { "HOME" => "/root" })

      assert_equal 1, status, "expected the entrypoint to refuse, got:\n#{output}"
      assert_match(/Refusing to start/, output)
      assert_match(/cannot use HOME=#{Regexp.escape(app_home)}/, output)
      refute_match(/DROPPED/, output, "it handed over into a HOME the app cannot read")
    ensure
      # Or mktmpdir cannot remove it, and the failure surfaces as an unrelated error.
      File.chmod(0o700, app_home)
    end
  end

  # #496 item 1. Everything else here asserts the environment the app is handed; this
  # asserts the credentials, which no test did. `setpriv --reuid=0` would satisfy every
  # other assertion in this file while leaving the app running as root -- the exact
  # condition that fills the shared volumes with files uid 1000 cannot read.
  test "the handover asks setpriv for uid 1000, gid 1000 and its supplementary groups" do
    Dir.mktmpdir do |app_home|
      output, status = run_entrypoint(app_home: app_home, env: { "HOME" => "/root" })
      assert_equal 0, status, output

      calls = output.lines.grep(/^SETPRIV-ARGV /).map(&:strip)
      assert_equal 2, calls.length, "expected a probe and a handover, got:\n#{output}"

      # The probe has to ask as the uid that will have to live with the answer, or it
      # measures the wrong process's access.
      assert_equal "SETPRIV-ARGV --reuid=1000 --regid=1000 --init-groups test -x #{app_home} -a -w #{app_home}",
        calls.first

      # --init-groups and not just --regid: without it the app keeps gid 1000 alone and
      # silently loses every supplementary group the rails user belongs to.
      assert_equal "SETPRIV-ARGV --reuid=1000 --regid=1000 --init-groups #{ENTRYPOINT} true",
        calls.last
    end
  end

  # The reclaim sweep. `docker exec` inherits `user: "0:0"` and skips this script
  # entirely, so root writes into the shared volumes cannot be prevented from here --
  # only undone. What must hold is that the sweep looks in the right places.
  test "the reclaim sweeps the app's volume roots and nothing else under HOME" do
    Dir.mktmpdir do |app_home|
      FileUtils.mkdir_p([ "#{app_home}/.claude", "#{app_home}/.zimmer", "#{app_home}/.config/gh" ])
      # Not a volume, and on the container layer: sweeping it would rewrite image state.
      FileUtils.mkdir_p("#{app_home}/.cache")

      output, status, stubs = run_entrypoint(app_home: app_home, env: { "HOME" => "/root" })
      assert_equal 0, status, output

      sweep = stubs.lines.grep(/^FIND-ARGV /).first
      assert sweep, "the entrypoint never swept:\n#{output}"

      # Skip the flags that precede the operands (`-H`), then take the operands.
      roots = sweep.split[1..].drop_while { |a| !a.start_with?("/") }.take_while { |a| a.start_with?("/") }
      assert_equal [ "#{app_home}/.claude", "#{app_home}/.config/gh", "#{app_home}/.zimmer" ], roots.sort,
        "the sweep must cover the mounted volumes, and only those"
      refute_includes roots, app_home, "sweeping all of $HOME would rewrite container-layer state"
      refute_includes roots, "#{app_home}/.cache"

      # -H: `[ -d ]` above follows a symlinked root, so find must too, or such a root
      # is swept as a single inode while still logging as though it had run.
      assert_match(/\AFIND-ARGV -H /, sweep)
      # -xdev: a dev stack's own container filesystems can appear under these paths,
      # and they are not ours to rewrite.
      assert_match(/ -xdev /, sweep)
      assert_match(/ ! -uid 1000 /, sweep)
    end
  end

  # The behaviour itself, and the half that must not depend on the machine: whatever the
  # sweep finds is handed to uid 1000.
  #
  # `find_emits:` fakes the hits rather than the predicate, because a suite running AS uid
  # 1000 cannot create a file that is not owned by uid 1000, and without this the chown
  # would be asserted nowhere -- deleting it from the entrypoint would leave this file
  # green. The predicate itself is covered by the scope test above, which runs the real
  # `find`.
  test "the reclaim chowns every path the sweep turns up, whatever uid runs the suite" do
    Dir.mktmpdir do |app_home|
      FileUtils.mkdir_p("#{app_home}/.claude")
      hits = [ "#{app_home}/.claude/one.jsonl", "#{app_home}/.claude/two.jsonl" ]

      output, status, stubs = run_entrypoint(
        app_home: app_home, env: { "HOME" => "/root" }, find_emits: hits
      )
      assert_equal 0, status, output

      chowns = stubs.lines.grep(/^CHOWN-ARGV /).map(&:strip)
      assert_equal 1, chowns.length,
        "expected the batch to reach chown in one invocation, not one call per file, got:\n#{output}"
      assert_equal "CHOWN-ARGV -h 1000:1000 #{hits[0]} #{hits[1]}", chowns.first,
        "-h so a symlink is retargeted rather than whatever it points at"
      assert_match(/Reclaimed 2 path\(s\) not owned by uid 1000/, output,
        "a silent repair is one nobody can confirm ran")
    end
  end

  # The other direction: a volume that is already correct must not be churned. Only
  # assertable when the suite runs as the app user, since that is what makes the files it
  # creates match the predicate's exclusion.
  test "the reclaim leaves files already owned by uid 1000 alone" do
    skip "only uid 1000 can create files this sweep is supposed to skip" unless Process.uid == 1000

    Dir.mktmpdir do |app_home|
      FileUtils.mkdir_p("#{app_home}/.claude/projects/-app")
      File.write("#{app_home}/.claude/projects/-app/session.jsonl", "{}\n")

      output, status, stubs = run_entrypoint(app_home: app_home, env: { "HOME" => "/root" })

      assert_equal 0, status, output
      assert_empty stubs.lines.grep(/^CHOWN-ARGV /), "it rewrote files that were already correct"
      refute_match(/Reclaimed/, output)
    end
  end

  # A one-shot repair leaves the next `docker exec` free to recreate the problem, so the
  # sweep has to keep running after the handover. It is forked before the drop precisely
  # so it keeps the root credentials chown needs.
  test "the reclaim keeps sweeping after the privilege drop" do
    Dir.mktmpdir do |app_home|
      FileUtils.mkdir_p("#{app_home}/.claude")

      output, status, stubs = run_entrypoint(app_home: app_home, env: { "HOME" => "/root" }, sleep_succeeds_once: true)

      assert_equal 0, status, output
      assert_equal 2, stubs.lines.grep(/^FIND-ARGV /).length,
        "expected the boot sweep plus one repeat, got:\n#{output}"
    end
  end

  # The escape hatch, and the reason the repeat is safe to ship: a sweep that ever costs
  # more than it is worth can be turned off without redeploying a different image.
  test "ZIMMER_RECLAIM_INTERVAL=0 keeps the boot sweep and drops the repeat" do
    Dir.mktmpdir do |app_home|
      FileUtils.mkdir_p("#{app_home}/.claude")

      output, status, stubs = run_entrypoint(
        app_home: app_home,
        env: { "HOME" => "/root", "ZIMMER_RECLAIM_INTERVAL" => "0" },
        sleep_succeeds_once: true
      )

      assert_equal 0, status, output
      assert_equal 1, stubs.lines.grep(/^FIND-ARGV /).length,
        "expected the boot sweep only, got:\n#{output}"
    end
  end

  # Still the root branch -- `run_entrypoint` always stubs `id -u` to 0 -- but with an
  # environment that is already right. Normalizing must be a no-op, not a disturbance.
  test "a root container whose HOME is already the app user's is left alone" do
    Dir.mktmpdir do |app_home|
      output, status = run_entrypoint(app_home: app_home, env: { "HOME" => app_home })

      assert_equal 0, status, output
      assert_match(/DROPPED HOME=#{Regexp.escape(app_home)}\b/, output)
    end
  end

  # The other side of that `id -u` check, and the one most deploys actually take: `web`,
  # dev, test and CI all start as uid 1000 already. There is nothing to drop, and this
  # block must not touch their environment or shell out to setpriv at all.
  test "a container started as the app user skips the privilege drop entirely" do
    Dir.mktmpdir do |stubs|
      write_stub stubs, "id", "#!/bin/bash\nif [ \"$1\" = \"-u\" ]; then echo 1000; else exit 0; fi\n"
      write_stub stubs, "setpriv", "#!/bin/bash\necho DROPPED\n"

      # This is the one test that runs past the drop into the rest of the script, so it
      # gets a PATH with no `claude`/`gh` and a cwd with no ./bin/ensure-playwright-browsers.
      # Otherwise the entrypoint's background update block really would install Chromium,
      # and IO.popen would sit on the open pipe until it finished. Ruby's own directory is
      # on it because the migration version guard runs on this path, and the guard reads
      # an empty directory so this test is about the privilege drop and nothing else.
      env = { "PATH" => "#{stubs}:#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin", "HOME" => Dir.tmpdir,
              "MIGRATION_VERSION_GUARD_DIR" => stubs }
      output = Dir.mktmpdir do |cwd|
        IO.popen(env, [ "bash", "-e", ENTRYPOINT, "echo", "ran" ], chdir: cwd, err: %i[child out], &:read)
      end

      assert_equal 0, $?.exitstatus, output
      refute_match(/DROPPED/, output, "it tried to drop privileges it does not have")
      assert_match(/ran/, output)
    end
  end

  # An image with no uid 1000 cannot be dropped into at all -- `setpriv --init-groups`
  # would fail on it too -- so guessing /home/rails would only trade the real diagnosis
  # for a confident-looking wrong one.
  test "it refuses when there is no uid 1000 to drop to" do
    output, status = run_entrypoint(app_home: "/unused", env: { "HOME" => "/root" }, passwd: nil)

    assert_equal 1, status, output
    assert_match(/no uid 1000 in \/etc\/passwd/, output)
    refute_match(/DROPPED/, output)
  end

  # The guard that keeps `ZIMMER_NESTED_DOCKER=1` from starting dockerd as REAL host root.
  # CI is not user-namespaced, which is what makes this runnable here rather than only
  # readable -- but say so out loud rather than passing vacuously if that ever changes.
  test "the entrypoint refuses nested Docker without a user namespace" do
    userns_base = File.read("/proc/self/uid_map")[/\A\s*0\s+(\d+)/, 1]
    skip "this container is user-namespaced (base #{userns_base}); the guard cannot fire here" unless userns_base == "0"

    Dir.mktmpdir do |app_home|
      output, status = run_entrypoint(
        app_home: app_home,
        env: { "HOME" => "/root", "ZIMMER_NESTED_DOCKER" => "1" }
      )

      assert_equal 1, status, output
      assert_match(/not user-namespaced/, output)
      refute_match(/DROPPED/, output, "it started dockerd as real host root")
    end
  end

  # --- per-session cgroup delegation (tadasant/zimmer#815) -------------------
  #
  # Only root can create a cgroup and enable a controller on it, so this setup has to
  # happen in the entrypoint -- and if any step of it is wrong the app silently runs every
  # session unbounded, which is exactly the state #815 was filed about. These tests run the
  # block against a directory shaped like a cgroup v2 root; what they cannot cover is the
  # kernel's own enforcement (CI has no writable cgroupfs), which is verified on staging.

  # A directory that looks enough like a cgroup v2 root for the block to proceed.
  def fake_cgroupfs(dir, controllers: "cpuset cpu io memory pids", subtree_control: "memory")
    File.write(File.join(dir, "cgroup.controllers"), "#{controllers}\n")
    File.write(File.join(dir, "cgroup.subtree_control"), "#{subtree_control}\n")
    dir
  end

  test "the entrypoint delegates a session cgroup parent to uid 1000" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        output, status, stub_log = run_entrypoint(
          app_home: app_home, env: { "HOME" => "/root" }, cgroup_fs_root: cgroupfs
        )
        parent = File.join(cgroupfs, "zimmer.sessions")

        assert_equal 0, status, output
        assert File.directory?(parent), "the delegated parent was not created: #{output}"
        assert_match(/CHOWN-ARGV .*\b1000\b.*#{Regexp.escape(parent)}\b/, stub_log,
          "without the chown, uid 1000 cannot create a session cgroup and every session " \
          "runs unbounded")
      end
    end
  end

  # The `app` child is what makes the delegated parent the common ancestor of every later
  # migration. Without it, uid 1000 can create session cgroups and then not move anything
  # into them -- a bound that exists and never applies, which is worse than none because it
  # looks like it works.
  test "the entrypoint moves the app into a sibling under the delegated parent" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        output, status = run_entrypoint(
          app_home: app_home, env: { "HOME" => "/root" }, cgroup_fs_root: cgroupfs
        )
        app_procs = File.join(cgroupfs, "zimmer.sessions", "app", "cgroup.procs")

        assert_equal 0, status, output
        assert File.exist?(app_procs), "the app cgroup was never populated: #{output}"
        assert_match(/\A\d+\n?\z/, File.read(app_procs),
          "cgroup.procs takes the pid of the process joining it")
        assert_equal "+memory\n", File.read(File.join(cgroupfs, "zimmer.sessions", "cgroup.subtree_control")),
          "without +memory on the parent, a session cgroup has no memory.max to set"
      end
    end
  end

  # --- the shared sessions pool (tadasant/zimmer#981) ------------------------
  #
  # A per-session bound sums to nothing. Eight sessions each far inside their 4 GiB
  # reached 8.7 GB between them on 2026-09-05, the container's own 10 GiB cap fired, and
  # the kernel killed the biggest process in that cgroup -- `bundle exec good_job start`,
  # the Rails worker running every session on the box.

  # The placement is the fix, and it is what these assertions are really about. A
  # memory.max on `zimmer.sessions` would cover `zimmer.sessions/app` too, and the kernel
  # picks its OOM victim by size across the whole subtree of the memcg that declared the
  # OOM -- so the worker would be back in the victim pool. It has to be one level down.
  test "the entrypoint caps all sessions together, in a cgroup the app is not inside" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        output, status, stub_log = run_entrypoint(
          app_home: app_home,
          env: { "HOME" => "/root", "ZIMMER_SESSIONS_MEMORY_MAX_MB" => "7168" },
          cgroup_fs_root: cgroupfs
        )
        pool = File.join(cgroupfs, "zimmer.sessions", "sessions")

        assert_equal 0, status, output
        assert File.directory?(pool), "the sessions pool was not created: #{output}"
        assert_equal (7168 * 1024 * 1024).to_s, File.read(File.join(pool, "memory.max")).strip
        assert_equal "+memory\n", File.read(File.join(pool, "cgroup.subtree_control")),
          "without +memory on the pool, a session cgroup inside it has no memory.max to set"
        refute File.exist?(File.join(cgroupfs, "zimmer.sessions", "memory.max")),
          "a cap on the delegated parent would cover zimmer.sessions/app, which is the " \
          "Rails worker -- exactly the placement #981 is about"
        assert_match(/CHOWN-ARGV .*#{Regexp.escape(pool)}\b/, stub_log,
          "uid 1000 has to be able to create session cgroups inside the pool")
      end
    end
  end

  # The app creates and removes session cgroups in the pool and migrates processes into
  # them; it never writes the pool's own memory.max or its subtree_control, and root has
  # already written both. Withholding them is hygiene rather than a boundary -- uid 1000
  # still owns the delegated parent, and none of this is a sandbox -- but it means a bug in
  # the app cannot widen or disable the aggregate bound by accident.
  test "the pool's own memory.max and subtree_control are not handed to uid 1000" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        _output, _status, stub_log = run_entrypoint(
          app_home: app_home, env: { "HOME" => "/root" }, cgroup_fs_root: cgroupfs
        )
        pool = File.join(cgroupfs, "zimmer.sessions", "sessions")

        refute_match(/CHOWN-ARGV .*memory\.max/, stub_log)
        refute_match(/CHOWN-ARGV .*#{Regexp.escape(pool)}\/cgroup\.subtree_control/, stub_log)
        assert_match(/CHOWN-ARGV .*#{Regexp.escape(pool)}\/cgroup\.procs/, stub_log,
          "without this the app cannot migrate a session's process into its cgroup")
      end
    end
  end

  # Bash reads a non-numeric arithmetic operand as a variable name (0), and a leading zero
  # as octal. "00" is the sharp one: it passes a digits-only guard, is not string-equal to
  # "0", and evaluates to 0 -- so a version of this that gated on the STRING would write
  # `memory.max = 0`, a pool that OOM-kills every session on its first allocation.
  test "a numeric-looking zero writes no cap rather than a cap of zero" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        output, status = run_entrypoint(
          app_home: app_home,
          env: { "HOME" => "/root", "ZIMMER_SESSIONS_MEMORY_MAX_MB" => "00" },
          cgroup_fs_root: cgroupfs
        )
        max = File.join(cgroupfs, "zimmer.sessions", "sessions", "memory.max")

        assert_equal 0, status, output
        refute File.exist?(max), "wrote #{File.read(max) if File.exist?(max)} into memory.max"
        assert_match(/no aggregate memory cap/, output)
      end
    end
  end

  # A leading zero must not be read as octal either -- "010" is 10 MB, not 8.
  test "a zero-padded cap is read in base 10" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        output, status = run_entrypoint(
          app_home: app_home,
          env: { "HOME" => "/root", "ZIMMER_SESSIONS_MEMORY_MAX_MB" => "010" },
          cgroup_fs_root: cgroupfs
        )
        max = File.join(cgroupfs, "zimmer.sessions", "sessions", "memory.max")

        assert_equal 0, status, output
        assert_equal (10 * 1024 * 1024).to_s, File.read(max).strip
      end
    end
  end

  # The pool is now part of the delegation, so a failure to build it turns per-session
  # bounds off -- bounds that worked before #981. That is the right trade (a pool the app
  # writes session cgroups into has to exist), but it must be LOUD, for the same reason
  # every other step here is.
  test "a pool that cannot be created says so and turns the bounds off rather than half on" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        # A regular file where the pool directory has to go, so `mkdir -p` fails.
        FileUtils.mkdir_p(File.join(cgroupfs, "zimmer.sessions"))
        File.write(File.join(cgroupfs, "zimmer.sessions", "sessions"), "not a directory\n")

        output, status = run_entrypoint(
          app_home: app_home, env: { "HOME" => "/root" }, cgroup_fs_root: cgroupfs
        )

        assert_equal 0, status, output
        assert_match(/Per-session memory bounds are OFF: could not create/, output)
        assert_match(/run unbounded/, output)
        assert_match(/DROPPED HOME=/, output, "the handover must still happen")
      end
    end
  end

  # The mirror case, and deliberately NOT fatal: a pool without its aggregate cap is the
  # pre-#981 behaviour -- per-session bounds in force, the pile-up unbounded -- which is
  # worth strictly more than turning the whole mechanism off.
  test "a cap that cannot be written leaves the per-session bounds delegated" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        # A directory where memory.max has to go, so the write fails while everything
        # around it succeeds.
        FileUtils.mkdir_p(File.join(cgroupfs, "zimmer.sessions", "sessions", "memory.max"))

        output, status, stub_log = run_entrypoint(
          app_home: app_home, env: { "HOME" => "/root" }, cgroup_fs_root: cgroupfs
        )

        assert_equal 0, status, output
        assert_match(/could not write the aggregate memory cap/, output)
        refute_match(/Per-session memory bounds are OFF/, output,
          "an unwritable aggregate cap is not a reason to give up the per-session bounds")
        assert_match(/CHOWN-ARGV .*\b1000\b/, stub_log, "the delegation still has to complete")
      end
    end
  end

  # The break-glass. Unlike ZIMMER_SESSION_MEMORY_MAX_MB=0, which takes the whole
  # mechanism out of the spawn path, this leaves the pool in place so per-session bounds
  # keep working -- there is no `sh` wrapper here for an operator to need rid of.
  test "zero means no aggregate cap, with per-session bounds left in force" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        output, status = run_entrypoint(
          app_home: app_home,
          env: { "HOME" => "/root", "ZIMMER_SESSIONS_MEMORY_MAX_MB" => "0" },
          cgroup_fs_root: cgroupfs
        )
        pool = File.join(cgroupfs, "zimmer.sessions", "sessions")

        assert_equal 0, status, output
        assert File.directory?(pool), "the pool still has to exist, or no session gets a bound"
        refute File.exist?(File.join(pool, "memory.max"))
        assert_match(/no aggregate memory cap/, output)
      end
    end
  end

  # Bash evaluates a non-numeric arithmetic operand as a variable name, which is 0. An
  # unvalidated value would therefore write `memory.max = 0`: a pool that OOM-kills every
  # session the instant it allocates, which is far worse than no cap at all.
  test "an unparseable aggregate cap writes no cap rather than a cap of zero" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        output, status = run_entrypoint(
          app_home: app_home,
          env: { "HOME" => "/root", "ZIMMER_SESSIONS_MEMORY_MAX_MB" => "7168MB" },
          cgroup_fs_root: cgroupfs
        )
        max = File.join(cgroupfs, "zimmer.sessions", "sessions", "memory.max")

        assert_equal 0, status, output
        refute File.exist?(max), "wrote #{File.read(max) if File.exist?(max)} into memory.max"
        assert_match(/is not a non-negative/, output)
      end
    end
  end

  # Every deployment that is not the sysbox worker: read-only cgroupfs under plain runc, no
  # cgroup v2 at all on a dev Mac. The bound is a guardrail, and a guardrail that refuses to
  # boot the container is a worse outage than the one it prevents.
  test "a container with no memory controller boots normally without a session cgroup" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs, controllers: "cpuset cpu io pids")
        output, status = run_entrypoint(
          app_home: app_home, env: { "HOME" => "/root" }, cgroup_fs_root: cgroupfs
        )

        assert_equal 0, status, output
        assert_match(/DROPPED HOME=/, output, "the handover must still happen")
        refute File.exist?(File.join(cgroupfs, "zimmer.sessions")),
          "nothing should be created when the kernel cannot enforce a memory bound"
      end
    end
  end

  # A silent skip is the worst outcome available here: the app runs every session
  # unbounded -- the exact state #815 is about -- with nothing in the boot log to say why.
  test "the entrypoint says which step turned per-session memory bounds off" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs, controllers: "cpuset cpu io pids")
        output, = run_entrypoint(
          app_home: app_home, env: { "HOME" => "/root" }, cgroup_fs_root: cgroupfs
        )

        assert_match(/Per-session memory bounds are OFF: the memory controller is not available/, output)
        assert_match(/run unbounded/, output, "the consequence has to be in the message, not just the cause")
      end
    end
  end

  # The one step that can fail on a real, populated cgroup root: cgroup v2 refuses to
  # enable a controller in subtree_control while the cgroup holds processes directly. The
  # happy-path tests never reach this branch, because their fixture already lists memory.
  test "the entrypoint enables the memory controller when the root does not already offer it" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs, subtree_control: "")
        output, status = run_entrypoint(
          app_home: app_home, env: { "HOME" => "/root" }, cgroup_fs_root: cgroupfs
        )

        assert_equal 0, status, output
        assert_equal "+memory\n", File.read(File.join(cgroupfs, "cgroup.subtree_control"))
        assert File.directory?(File.join(cgroupfs, "zimmer.sessions", "app")), output
      end
    end
  end

  # The ordering that keeps a half-delegated state unreachable. The chown is what
  # SessionMemoryCgroup.available? reads, so it must come last: a parent uid 1000 can
  # create cgroups in but never migrate into is worse than no parent at all -- the app
  # would wrap every spawn, litter a cgroup per session, and report zero usage forever.
  test "the delegating chown happens only after the app is in its cgroup" do
    Dir.mktmpdir do |app_home|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        # A file where the app cgroup's directory needs to be, so `mkdir -p .../app`
        # fails and the move-in can never happen.
        FileUtils.mkdir_p(File.join(cgroupfs, "zimmer.sessions"))
        File.write(File.join(cgroupfs, "zimmer.sessions", "app"), "")

        output, status, stub_log = run_entrypoint(
          app_home: app_home, env: { "HOME" => "/root" }, cgroup_fs_root: cgroupfs
        )

        assert_equal 0, status, output
        assert_match(/Per-session memory bounds are OFF/, output)
        refute_match(/CHOWN-ARGV .*zimmer\.sessions/, stub_log,
          "delegating a parent the app never got into leaves a bound that can never apply")
      end
    end
  end

  # --- nested Docker's memory (tadasant/zimmer#1899) --------------------------
  #
  # What these cover is the wiring: which cgroup dockerd is told to use, what is written on
  # it, and what happens when it cannot be made. That the kernel then kills a build and not
  # the worker is proven under a real sysbox by .github/scripts/nested-docker-memory.sh.

  # The entrypoint with nested Docker on, its fixed paths moved into a tmpdir, and a dockerd
  # that records what it was started with and what the cgroup tree looked like at that moment.
  # The third element it returns is that record.
  def run_nested_entrypoint(cgroupfs, env: {})
    Dir.mktmpdir do |dir|
      record, socket = File.join(dir, "record"), File.join(dir, "docker.sock")
      write_stub dir, "sed", "#!/bin/bash\necho 100000\n"
      write_stub dir, "sleep", "#!/bin/bash\nexec #{real_sleep} 0.05\n"
      write_stub dir, "dockerd", <<~SH
        #!/bin/bash
        {
          echo "ARGV $*"
          echo "STALE $(ls "#{dir}" | grep -E '^docker\.(pid|sock)$' | tr '\n' ' ')"
          echo "CGROUP-ENV ${ZIMMER_NESTED_DOCKER_CGROUP-unset}"
          echo "APP-MOVED $([ -s "#{cgroupfs}/zimmer.sessions/app/cgroup.procs" ] && echo yes || echo no)"
          echo "CAP $(cat "#{cgroupfs}/zimmer.sessions/sessions/shared/nested-docker/memory.max" 2>/dev/null || echo none)"
        } > "#{record}"
        : > "#{socket}"
      SH
      write_stub dir, "entrypoint", File.read(ENTRYPOINT)
        .gsub("-S /var/run/docker.sock", "-e #{socket}")
        .gsub("rm -f /var/run/docker.sock /var/run/docker.pid", "rm -f #{socket} #{dir}/docker.pid")
        .gsub("/tmp/dockerd.log", File.join(dir, "dockerd.log"))
      FileUtils.touch([ socket, "#{dir}/docker.pid" ])
        .gsub("/rails/bin/block-metadata-service", "true")

      Dir.mktmpdir do |app_home|
        output, status, stub_log = run_entrypoint(
          app_home: app_home, cgroup_fs_root: cgroupfs, entrypoint: File.join(dir, "entrypoint"), path_prefix: dir,
          env: { "HOME" => "/root", "ZIMMER_NESTED_DOCKER" => "1", "ZIMMER_RECLAIM_INTERVAL" => "0" }.merge(env)
        )
        assert_equal 0, status, output
        assert_match(/DROPPED/, output, "the worker has to boot whatever happens to the limit")
        return [ output, stub_log, File.read(record) ]
      end
    end
  end

  def real_sleep = %w[/usr/bin/sleep /bin/sleep].find { |p| File.executable?(p) }

  # `docker start` of a container that was killed. dockerd refuses to start over a pid file
  # whose pid is alive, and the wait for it would take the old socket for a running daemon.
  test "dockerd does not start on top of what an unclean stop left behind" do
    Dir.mktmpdir do |cgroupfs|
      fake_cgroupfs(cgroupfs)
      _, _, dockerd = run_nested_entrypoint(cgroupfs)
      assert_match(/^STALE $/, dockerd)
    end
  end

  test "dockerd puts nested containers and builds under a capped cgroup in the pool's shared tier" do
    Dir.mktmpdir do |cgroupfs|
      fake_cgroupfs(cgroupfs)
      output, stub_log, dockerd = run_nested_entrypoint(cgroupfs, env: { "ZIMMER_NESTED_DOCKER_MEMORY_MAX_MB" => "2048" })

      # `shared`, because that is what a memory boost caps at "pool minus boost".
      parent = "/#{Pathname(SessionMemoryCgroup.shared_path).relative_path_from("/sys/fs/cgroup")}/nested-docker"
      assert_match(/^ARGV --group 1000 --cgroup-parent #{Regexp.escape(parent)}$/, dockerd)
      assert_match(/^CGROUP-ENV #{Regexp.escape(parent)}$/, dockerd, "the runc wrapper reads this")
      assert_match(/^CAP #{2048 * 1024 * 1024}$/, dockerd, "the cap has to be there before the first container")
      assert_match(/^APP-MOVED no$/, dockerd, "dockerd would inherit the app's cgroup")
      refute_match(/CHOWN-ARGV .*nested-docker/, stub_log, "uid 1000 must not be able to change the cap")
      assert_match(%r{CHOWN-ARGV 1000 .*/sessions/shared/memory\.max}, stub_log, "a boost writes this file")
      assert_match(/share a memory cap of #{2048 * 1024 * 1024} bytes/, output)
      assert_match(/Per-session memory bounds are available/, output)
    end
  end

  test "with nested Docker off, sessions are bounded and no cgroup is made for containers" do
    Dir.mktmpdir do |cgroupfs|
      fake_cgroupfs(cgroupfs)
      Dir.mktmpdir do |app_home|
        output, status = run_entrypoint(
          app_home: app_home, env: { "HOME" => "/root", "ZIMMER_NESTED_DOCKER" => "0" }, cgroup_fs_root: cgroupfs
        )
        assert_equal 0, status, output
      end

      assert File.directory?(File.join(cgroupfs, "zimmer.sessions", "sessions"))
      refute File.exist?(File.join(cgroupfs, "zimmer.sessions", "sessions", "shared")), "the app makes this one"
    end
  end

  test "nested Docker without a cap of its own still sits inside the pool" do
    [ "0", "2g" ].each do |value|
      Dir.mktmpdir do |cgroupfs|
        fake_cgroupfs(cgroupfs)
        output, _, dockerd = run_nested_entrypoint(cgroupfs, env: { "ZIMMER_NESTED_DOCKER_MEMORY_MAX_MB" => value })

        assert_match(/--cgroup-parent/, dockerd)
        assert_match(/^CAP none$/, dockerd, "#{value.inspect} must not become memory.max = 0")
        assert_match(/shares the sessions pool's/, output)
      end
    end
  end

  test "a worker that cannot bound nested Docker boots without the bound and says so" do
    Dir.mktmpdir do |cgroupfs|
      fake_cgroupfs(cgroupfs, controllers: "cpuset cpu io pids")
      output, _, dockerd = run_nested_entrypoint(cgroupfs)

      assert_match(/^ARGV --group 1000$/, dockerd)
      assert_match(/^CGROUP-ENV unset$/, dockerd)
      assert_match(/nested Docker has NO memory bound/, output)
    end

    # Only the nested part fails: sessions keep their own bounds.
    Dir.mktmpdir do |cgroupfs|
      fake_cgroupfs(cgroupfs)
      FileUtils.mkdir_p(File.join(cgroupfs, "zimmer.sessions", "sessions"))
      File.write(File.join(cgroupfs, "zimmer.sessions", "sessions", "shared"), "not a directory")
      output, _, dockerd = run_nested_entrypoint(cgroupfs)

      assert_match(/^ARGV --group 1000$/, dockerd)
      assert_match(/nested Docker has NO memory bound/, output)
      assert_match(/Per-session memory bounds are available/, output)
    end
  end
end
