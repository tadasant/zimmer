# frozen_string_literal: true

module SessionUid
  # Whether an isolated session is kept from seeing other users' processes.
  #
  # bin/docker-entrypoint remounts /proc so that it is, but says how that went only on the
  # container's stderr. This asks again from inside the running worker, by looking at /proc
  # as a session would, so the answer is about what is in force and not about what was
  # attempted. Worker only: web's container has its own /proc, and runs no sessions.
  module ProcessHiding
    # For /health, which web renders. SessionProcessHidingCheckJob refreshes it, so it
    # expires with the job and reads as nothing when the cache is down.
    OUTCOME_KEY = "session_uid/process_hiding"
    OUTCOME_TTL = 10.minutes

    PROBE_TIMEOUT_SECONDS = 10
    VISIBLE_EXIT = 4
    PROBE = %(test -r /proc/self/stat || exit 3; test -e "$1" && exit #{VISIBLE_EXIT}; exit 0)

    module_function

    # @return [Symbol] :active, :visible (a session sees this process), :docker (off,
    #   because sessions share the app's group) or :unknown (the probe did not run)
    def check(pid: Process.pid)
      return :docker if SessionUid.docker_allowed?

      # A clean environment: the probe runs as a session's uid, and a process that uid owns
      # has an environment that uid can read. And no pipes: that uid could hold one open, and
      # reading it to the end would then outlast the timeout.
      probe = Process.spawn(
        ENV.to_h.slice("PATH"), "timeout", "-k", "1", PROBE_TIMEOUT_SECONDS.to_s,
        *SessionUid.wrap([ "/bin/sh", "-c", PROBE, "probe", "/proc/#{pid}" ], uid: SessionUid.range.first),
        in: File::NULL, out: File::NULL, err: File::NULL, unsetenv_others: true
      )
      _, status = Process.wait2(probe)
      case status.exitstatus
      when 0 then :active
      when VISIBLE_EXIT then :visible
      else :unknown
      end
    rescue SystemCallError
      :unknown
    end

    def record(outcome)
      Rails.cache.write(OUTCOME_KEY, { "outcome" => outcome.to_s, "checked_at" => Time.current.iso8601 }, expires_in: OUTCOME_TTL)
    end

    def last_outcome = Rails.cache.read(OUTCOME_KEY)

    # How this container's /proc is mounted, for the log line.
    def proc_mount_options(path = "/proc/mounts")
      File.foreach(path).map(&:split).select { |fields| fields[1] == "/proc" }.last&.fetch(3, nil)
    rescue SystemCallError
      nil
    end
  end
end
