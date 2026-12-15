// One refresh at a time, spaced out, and never short of the last change.
//
// A busy session family announces changes in bursts: a router spawning ten workers
// is ten announcements in a second. Each announcement calls `request()`. However
// many arrive, refreshes run one at a time and at least `interval` ms apart.
//
// What makes dropping announcements safe is WHEN `pending` is cleared: just before a
// refresh starts. A change announced after that point sets it again, so the refresh
// that may have read too early to see it is always followed by another.
//
// `refresh` returns a promise. Rejecting means "this did not work, the page is still
// behind" and is retried after another `interval`, `maxFailures` times in a row at
// most; the next request starts the count over.
export class CoalescedRefresh {
  constructor(refresh, { delay = 500, interval = 5000, maxFailures = 3, ready = () => true } = {}) {
    this.refresh = refresh
    this.delay = delay
    this.interval = interval
    this.maxFailures = maxFailures
    this.ready = ready
    this.pending = false
    this.running = false
    this.timer = null
    this.failures = 0
    this.finishedAt = null
    this.stopped = false
  }

  request() {
    this.pending = true
    this.failures = 0
    this.schedule()
  }

  // Also the way back in for a caller whose `ready` was false: a hidden tab that has
  // just been looked at.
  schedule() {
    if (this.stopped || !this.pending || this.running || this.timer !== null || !this.ready()) return

    const spacing = this.finishedAt === null ? 0 : this.finishedAt + this.interval - Date.now()
    this.timer = setTimeout(() => this.run(), Math.max(this.delay, spacing))
  }

  async run() {
    this.timer = null
    if (!this.ready()) return

    this.pending = false
    this.running = true
    try {
      await this.refresh()
      this.failures = 0
    } catch (_e) {
      this.failures += 1
      if (this.failures < this.maxFailures) this.pending = true
    } finally {
      this.running = false
      this.finishedAt = Date.now()
    }
    this.schedule()
  }

  // For good. A refresh already under way finishes, and nothing follows it.
  stop() {
    clearTimeout(this.timer)
    this.timer = null
    this.stopped = true
  }
}
