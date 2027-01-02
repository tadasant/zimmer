// What runs around a script trigger's TypeScript, inside the sandbox process that
// ScriptRuns::Sandbox starts. Zimmer talks to it over stdin and stdout, one JSON
// object per line.
//
// Nothing here is a security boundary. It runs in the same process as the script, so
// everything it sends is treated as the script's own word. The process has no
// permissions, and Zimmer checks each tool call against the declared list.

const encoder = new TextEncoder();
// Cutting a string can split an emoji, and half of one is not text Zimmer can read or store.
const wellFormed = (_key, value) => typeof value === "string" ? value.toWellFormed() : value;
const send = (message) => {
  const bytes = encoder.encode(JSON.stringify(message, wellFormed) + "\n");
  for (let at = 0; at < bytes.length;) at += Deno.stdout.writeSync(bytes.subarray(at));
};

async function* readLines() {
  let buffered = "";
  for await (const chunk of Deno.stdin.readable.pipeThrough(new TextDecoderStream())) {
    const lines = (buffered + chunk).split("\n");
    buffered = lines.pop();
    yield* lines;
  }
}

const show = (value) => typeof value === "string" ? value : Deno.inspect(value, { depth: 6 });
for (const level of ["log", "info", "debug", "warn", "error"]) {
  console[level] = (...args) => send({ type: "log", level, text: args.map(show).join(" ") });
}

class ToolError extends Error {
  // `calledAt` is the stack where the script made the call. The answer arrives later,
  // on a stack that says nothing about the script.
  constructor(message, tool, calledAt = "") {
    super(message);
    this.name = "ToolError";
    this.tool = tool;
    this.stack = [`ToolError: ${message}`, ...calledAt.split("\n").slice(1)].join("\n");
  }
}
globalThis.ToolError = ToolError;

const input = readLines();
const { source, params, event, previous } = JSON.parse((await input.next()).value);

const waiting = new Map();
let nextId = 0;
const callTool = (tool, args = {}) =>
  new Promise((resolve, reject) => {
    const id = ++nextId;
    waiting.set(id, { tool, resolve, reject, calledAt: new Error().stack });
    send({ type: "call", id, tool: String(tool), arguments: args });
  });

// Zimmer's answers. When it goes away, so does this process.
(async () => {
  for await (const line of input) {
    const answer = JSON.parse(line);
    const call = waiting.get(answer.id);
    waiting.delete(answer.id);
    if (answer.error !== undefined) call?.reject(new ToolError(answer.error, call.tool, call.calledAt));
    else call?.resolve({ text: answer.text, data: answer.data });
  }
  Deno.exit(1);
})();

// The script is loaded by dynamic import, which is held to the process's permissions.
// Named in stack traces by the URL below, which Zimmer rewrites to script.ts.
const url = URL.createObjectURL(new Blob([source], { type: "application/typescript" }));
const fail = (error) => {
  const text = error instanceof Error ? error.stack ?? String(error) : `Thrown: ${show(error)}`;
  send({ type: "error", error: text });
};
globalThis.addEventListener("unhandledrejection", (rejection) => {
  rejection.preventDefault();
  fail(rejection.reason);
});

try {
  const script = await import(url);
  if (typeof script.default !== "function") throw new TypeError("The script's default export is not a function");
  const value = await script.default({ params, event, previous, callTool });
  send({ type: "done", result: value === undefined ? null : value });
} catch (error) {
  fail(error);
}
