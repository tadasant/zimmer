# frozen_string_literal: true

require "open3"

module ScriptRuns
  # The process a script trigger's TypeScript runs in.
  #
  # Four walls, and each stands without the others:
  #
  # 1. **Deno with every permission denied.** No file, network, environment, process,
  #    FFI or remote-import access, for the script and for anything it imports. Its
  #    only way out is the pipe to Zimmer, which makes the tool calls (CodeRunner).
  #    JIT compilation is off (`--jitless`), which takes away the part of V8 most
  #    sandbox escapes go through.
  # 2. **An empty environment**, so there is no secret in the process to find.
  # 3. **A unix user of its own**, on a deployment that isolates sessions
  #    (ZIMMER_SESSION_UID): no capabilities, no way to regain one, and closed out of
  #    the app's files, account logins and every session's directories by the kernel.
  #    A uid from a range no session is given. Where the flag is on and this process
  #    cannot switch user, nothing runs.
  # 4. **Kernel limits** on memory, CPU time, file writes and open files, beside the
  #    wall-clock limit CodeRunner holds it to.
  #
  # Without ZIMMER_SESSION_UID there is no third wall: the process runs as the app's
  # user, as every agent session does there.
  class Sandbox
    # Nothing was run.
    class Unavailable < StandardError; end

    HARNESS_PATH = Rails.root.join("lib/script_runtime/harness.js")

    # Where the binary is, when it is not on PATH. bin/install-deno installs it.
    PATH_VARIABLE = "ZIMMER_DENO_PATH"

    HEAP_LIMIT_MB = 128
    # Everything the process can write to, heap included. V8's own bookkeeping and
    # Deno's threads take about 200 MB of it before a script allocates anything.
    MEMORY_LIMIT_BYTES = 512 * 1024 * 1024
    OPEN_FILES_LIMIT = 64
    # CPU time past the wall-clock limit. It ends a busy loop that outlives the worker
    # that would have killed it.
    CPU_GRACE_SECONDS = 5

    # Above every uid a session is given (SessionUid::DEFAULT_MAX) and inside the 65,536
    # a user namespace maps.
    FIRST_UID = 50_000
    LAST_UID = 65_000

    DENIED = %w[read write net env sys run ffi import].map { |name| "--deny-#{name}" }.freeze

    class << self
      # @param timeout [Integer] the run's wall-clock limit, in seconds
      # @param run_id [Integer] picks the uid
      # @return [Array(IO, IO, IO, Thread)] as Open3.popen3
      # @raise [Unavailable]
      def spawn(timeout:, run_id:)
        argv = isolate(command, run_id)
        Open3.popen3(environment, *argv, options(timeout))
      rescue SystemCallError => e
        raise Unavailable, "could not start the script's sandbox: #{e.message}"
      end

      def deno_path
        named = ENV[PATH_VARIABLE].presence
        candidates = named ? [ named ] : ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "deno") }
        candidates.find { |path| File.file?(path) && File.executable?(path) } ||
          raise(Unavailable, "Deno is not installed here, and it is what runs a script's TypeScript. " \
                             "The production image carries it; elsewhere run bin/install-deno")
      end

      def command
        harness = Base64.strict_encode64(File.read(HARNESS_PATH))
        [
          deno_path, "run", "--quiet", "--no-prompt", *DENIED,
          "--no-remote", "--no-npm", "--no-config", "--no-lock", "--no-code-cache",
          "--v8-flags=--max-old-space-size=#{HEAP_LIMIT_MB},--jitless",
          # As a URL, so the process needs to read no file of the app's.
          "data:application/javascript;base64,#{harness}"
        ]
      end

      # The uid a run gets, or an error when an operator's session range has grown over
      # the scripts'.
      def uid_for(run_id)
        if SessionUid.range.last >= FIRST_UID
          raise Unavailable, "#{SessionUid::RANGE_MAX} reaches into the uids scripts run as (#{FIRST_UID} and up)"
        end

        FIRST_UID + (run_id % (LAST_UID - FIRST_UID + 1))
      end

      private

      def isolate(argv, run_id)
        return argv unless SessionUid.enabled?
        unless SessionUid.capable?
          raise Unavailable, "#{SessionUid::FLAG}=1 but this process cannot switch user, so the script was not run"
        end

        SessionUid.apply_lockdown!
        # An empty env: the option that shares the Docker socket with sessions is not for scripts.
        SessionUid.wrap(argv, uid: uid_for(run_id), env: {})
      rescue SessionUid::Unavailable => e
        raise Unavailable, e.message
      end

      def environment
        { "PATH" => "/usr/local/bin:/usr/bin:/bin", "HOME" => "/nonexistent", "DENO_DIR" => "/nonexistent",
          "DENO_NO_UPDATE_CHECK" => "1", "NO_COLOR" => "1" }
      end

      def options(timeout)
        {
          unsetenv_others: true, pgroup: true, chdir: "/",
          rlimit_data: MEMORY_LIMIT_BYTES, rlimit_cpu: timeout + CPU_GRACE_SECONDS,
          rlimit_fsize: 0, rlimit_core: 0, rlimit_nofile: OPEN_FILES_LIMIT
        }
      end
    end
  end
end
