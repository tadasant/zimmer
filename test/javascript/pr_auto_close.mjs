// Runs pr-auto-close.yml's script (argv[2]) against a stand-in for GitHub and prints what it
// did as JSON. stdin: { prs, permissions: { login: permission | HTTP status }, comments: { number: [...] },
// failing: { method: HTTP status } }. The environment is the step's.
import { readFileSync } from "node:fs"

const AsyncFunction = Object.getPrototypeOf(async () => {}).constructor
const scenario = JSON.parse(readFileSync(0, "utf8"))
const did = { closed: [], commented: [], log: [], failures: [], asked: [], listed: [] }

const refuse = (status) => { throw Object.assign(new Error(`HTTP ${status}`), { status }) }
const method = (name, run) => async (args) => {
  if (scenario.failing?.[name]) refuse(scenario.failing[name])
  return { data: run(args) }
}
const github = {
  rest: {
    pulls: {
      list: method("list", (args) => { did.listed.push(args); return scenario.prs }),
      update: method("update", ({ pull_number, state }) => { did.closed.push([pull_number, state]) }),
    },
    issues: {
      listComments: method("listComments", ({ issue_number }) => scenario.comments?.[issue_number] ?? []),
      createComment: method("createComment", ({ issue_number, body }) => { did.commented.push([issue_number, body]) }),
    },
    repos: {
      getCollaboratorPermissionLevel: method("permission", ({ username }) => {
        did.asked.push(username)
        const answer = scenario.permissions?.[username] ?? (username === "tadasant" ? "admin" : "read")
        return typeof answer === "number" ? refuse(answer) : { permission: answer }
      }),
    },
  },
  paginate: async (call, args) => (await call(args)).data,
}
const core = {
  info: (line) => did.log.push(line),
  warning: (line) => did.log.push(line),
  setFailed: (line) => did.failures.push(line),
}

try {
  await new AsyncFunction("github", "context", "core", readFileSync(process.argv[2], "utf8"))(
    github, { repo: { owner: "tadasant", repo: "zimmer" } }, core)
} catch (error) {
  did.failures.push(error.message)
}
console.log(JSON.stringify(did))
