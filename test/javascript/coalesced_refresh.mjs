// Runs the shipped lib/coalesced_refresh.js on a fake clock and prints one JSON row per
// scenario. Asserted on by coalesced_refresh_test.rb.
import { readFileSync } from "node:fs"

let now = 0
let timers = []
Date.now = () => now
globalThis.setTimeout = (fn, ms) => {
  const timer = { fn, at: now + ms }
  timers.push(timer)
  return timer
}
globalThis.clearTimeout = (timer) => {
  timers = timers.filter((other) => other !== timer)
}

const flush = async () => {
  for (let i = 0; i < 20; i++) await Promise.resolve()
}

async function advance(ms) {
  const end = now + ms
  for (;;) {
    await flush()
    const next = timers.filter((timer) => timer.at <= end).sort((a, b) => a.at - b.at)[0]
    if (!next) break
    timers = timers.filter((timer) => timer !== next)
    now = next.at
    next.fn()
  }
  now = end
  await flush()
}

const source = readFileSync(process.argv[2], "utf8")
const { CoalescedRefresh } = await import(`data:text/javascript;base64,${Buffer.from(source).toString("base64")}`)

// A stand-in server: `version` is the last change committed, and a refresh shows the
// page what was true when it STARTED, `takes` ms later.
async function scenario(name, { takes = 300, failFirst = 0 }, play) {
  now = 0
  timers = []
  const world = { version: 0, shown: 0, starts: [], overlapping: 0, most: 0, visible: true }
  const refresher = new CoalescedRefresh(
    async () => {
      world.starts.push(now)
      world.most = Math.max(world.most, ++world.overlapping)
      const read = world.version
      await new Promise((resolve) => setTimeout(resolve, takes))
      world.overlapping--
      if (world.starts.length <= failFirst) throw new Error("no")
      world.shown = read
    },
    { delay: 500, interval: 5000, ready: () => world.visible }
  )
  const change = () => {
    world.version++
    refresher.request()
  }
  const extra = await play({ world, refresher, change })
  console.log(
    JSON.stringify({ name, version: world.version, shown: world.shown, starts: world.starts, most: world.most, ...extra })
  )
}

await scenario("burst", {}, async ({ change }) => {
  for (let i = 0; i < 33; i++) {
    change()
    await advance(10)
  }
  await advance(60000)
})

await scenario("change_during_refresh", { takes: 2000 }, async ({ change }) => {
  change()
  await advance(1000)
  change()
  await advance(60000)
})

await scenario("steady_stream", {}, async ({ change }) => {
  for (let i = 0; i < 600; i++) {
    change()
    await advance(100)
  }
  await advance(60000)
})

await scenario("hidden_then_seen", {}, async ({ world, refresher, change }) => {
  world.visible = false
  change()
  await advance(60000)
  const whileHidden = world.starts.length
  world.visible = true
  refresher.schedule()
  await advance(60000)
  return { whileHidden }
})

await scenario("one_failure", { failFirst: 1 }, async ({ change }) => {
  change()
  await advance(60000)
})

await scenario("server_down", { failFirst: Infinity }, async ({ change }) => {
  change()
  await advance(600000)
})

await scenario("stopped", { takes: 2000 }, async ({ change, refresher }) => {
  change()
  await advance(1000)
  refresher.stop()
  change()
  await advance(60000)
})
