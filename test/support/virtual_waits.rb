# frozen_string_literal: true

# Makes the two poll-until-a-deadline loops that watch an agent process take no real time when
# the process is a test's stand-in: RespawnScaffold's "stay up for five seconds before the
# respawn counts" and ProcessTerminationService's grace periods.
#
# Each instance gets its own clock. `sleep` moves it forward by the time asked for and
# `monotonic_now` reads it, so the loop makes every check it would make in production and
# reaches its deadline by the same arithmetic. Nothing else sees the clock: `Time.current`,
# other services and other threads keep real time.
#
# A wait on a real process (SystemProcessManager) stays real, because the process needs the time.
#
# A test that stubs `sleep` on one of these services with a no-op takes the clock away, and the
# loop then spins for its whole deadline. To record or react to a sleep, override it and call
# `super`.
module VirtualWaits
  def sleep(seconds)
    return super unless virtual_waits?

    @virtual_wait = @virtual_wait.to_f + seconds
    seconds.round
  end

  private

  def monotonic_now = super + @virtual_wait.to_f

  # DatabaseOutage's clock, when a test has started it, is the one that decides when the
  # database comes back, so it takes the sleeps.
  def virtual_waits?
    !process_manager.is_a?(SystemProcessManager) && !DatabaseOutage.active?
  end
end

RespawnScaffold.prepend(VirtualWaits)
ProcessTerminationService.prepend(VirtualWaits)
