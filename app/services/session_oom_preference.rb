# frozen_string_literal: true

# Makes a session's processes the kernel's preferred out-of-memory victims, where nothing
# else protects the Rails worker from a container full of sessions.
#
# With session cgroups (SessionMemoryCgroup) an OOM is declared inside a group that holds
# only session processes, so the worker cannot be picked. Under plain runc there are none:
# the container's own limit is the only one, the kernel chooses among every process in it,
# and by size alone that is usually the GoodJob worker. Losing it interrupts every running
# turn (tadasant/zimmer#1898).
#
# HOW
# ---
# A process may raise its own `oom_score_adj` without privileges, and its children inherit
# it across fork, exec and a change of uid. So the runtime's argv is wrapped in a small `sh`
# that raises its own value and then `exec`s the real command, as
# SessionMemoryCgroup#enter_command does for the cgroup. `exec` keeps the pid. Everything
# the agent starts is covered, and the worker, which is the parent, is not.
#
# WHAT IT DOES NOT DO
# -------------------
# It limits nothing. Sessions can still fill the container, and among them the kernel picks
# by size, so the session that is killed may not be the one that grew. ADJUSTMENT is a head
# start and not a guarantee: see there. And like the cgroup it is a guardrail, not a
# sandbox. A session may lower its own value again, which Chromium does for its children.
module SessionOomPreference
  SCORE_FILE = "/proc/self/oom_score_adj"

  # Added to the value the worker itself runs with, because it is the difference between
  # the two that decides. The kernel counts each point as a thousandth of the memory limit
  # that ran out, so 500 is a head start of half of it: a session process is killed before
  # the worker unless the worker is larger by more than half the container. A worker that
  # large is what is filling the container, and killing every session first would free
  # little and then lose the worker as well.
  ADJUSTMENT = 500

  # `sh -c SCRIPT $0 $1 $2 $3...`: the score file, the amount to add, then the real argv.
  #
  # Every way to fail reaches the `exec`. The `case` rejects anything that is not an integer
  # before the arithmetic, because an arithmetic error ends a POSIX shell. The redirections
  # are on `read` and `echo`, whose failure does not. Raise-only: 1000 is the kernel's
  # maximum, and a value already there is left alone.
  RAISE_SCRIPT = <<~SH.freeze
    zimmer_oom_adj=
    { read -r zimmer_oom_adj < "$1"; } 2>/dev/null
    case "${zimmer_oom_adj#-}" in
      "" | *[!0-9]*) zimmer_oom_adj= ;;
      *)
        zimmer_oom_adj=$((zimmer_oom_adj + $2))
        if [ "$zimmer_oom_adj" -gt 1000 ]; then zimmer_oom_adj=1000; fi
        ;;
    esac
    if [ -z "$zimmer_oom_adj" ] || ! { echo "$zimmer_oom_adj" > "$1"; } 2>/dev/null; then
      echo "zimmer: could not raise $1 - the kernel may kill the Rails worker before this session if memory runs out" >&2
    fi
    unset zimmer_oom_adj
    shift 2
    exec "$@"
  SH

  module_function

  # Whether sessions here rely on this rather than on their own cgroups.
  #
  # False with ZIMMER_SESSION_MEMORY_MAX_MB=0, whatever the container can do: that setting
  # is the way to take the `sh` wrapper out of the spawn path, and it has to remove this one
  # too. False where the kernel has no such file (a dev Mac).
  def applies?
    return false if SessionMemoryCgroup.limit_bytes.zero?

    !SessionMemoryCgroup.available? && File.exist?(score_file)
  end

  # The test environment configures a path that does not exist. `presence` because an unset
  # `config.x` key reads as an empty options object and not as nil.
  def score_file = Rails.configuration.x.session_oom_score_file.presence || SCORE_FILE

  # @param command [Array<String>]
  # @return [Array<String>] argv that raises its own score and becomes `command`
  def wrap(command)
    [ "/bin/sh", "-c", RAISE_SCRIPT, "zimmer-session-oom-preference", score_file, ADJUSTMENT.to_s, *command ]
  end
end
