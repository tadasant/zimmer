// Interactive mode: the conversation with a Zimmer session, in Chrome's side
// panel, for one tab — and the relay that lets that session use the tab's page:
// call the WebMCP tools it offers, read it, and click and type in it.
//
// This page is the whole of interactive mode after the composer's Send. It is
// an extension page, so it can do both halves of the relay itself:
//
// - to Zimmer, over the REST surface at /api/v1/browser_sessions (api.js): start
//   the session, then one `sync` a second or so that reports the page's tools
//   and brings back the conversation and any tool calls waiting;
// - to the page, with chrome.scripting.executeScript on the one tab it was
//   opened for: list the page's tools (document.modelContext.getTools) and run
//   one (executeTool); and, for a page with no tool for the job, read the DOM
//   into text with numbered references and click or type by reference. Either
//   way the page changes in front of the human as the session works.
//
// It is the relay rather than the service worker because Chrome stops an idle
// worker after thirty seconds and this page lives exactly as long as it is
// open. That gives the rule a person can hold in their head: a session can use
// the tab while this panel is open, and not otherwise.
//
// Nothing the page says is trusted here either. A tool's name, description and
// result, and the page's own text, are the page's words: they are shown as
// text, never as markup. A call to a tool that is not read-only, and an action
// on the page, wait for a click in this panel — which the page cannot reach,
// because the panel is not in the page.
const Settings = globalThis.ZimmerSettings;
const Api = globalThis.ZimmerApi;

const query = new URLSearchParams(location.search);
const TAB_ID = Number(query.get("tabId"));
const IN_WINDOW = query.has("window");

const START_KEY = `interactive:start:${TAB_ID}`;
const TAB_KEY = `interactive:tab:${TAB_ID}`;
const REATTACH_KEY = `interactive:reattach:${TAB_ID}`;

// When to ask before running a page tool: "writes" (anything not marked
// read-only, or marked consequential), "always", or "never". Set on the
// options page.
const CONFIRM_KEY = "confirmPageCalls";
const DEFAULT_CONFIRM = "writes";

const SYNC_ACTIVE_MS = 1000;
const SYNC_IDLE_MS = 2500;
const SYNC_BACKOFF_MAX_MS = 15000;
const SELF_TOOL = /zimmer-browser-page|^(call_page_tool|list_page_tools|read_page|act_on_page)$/;

const $ = (id) => document.getElementById(id);
const ui = {
  title: $("title"), link: $("sessionLink"), end: $("end"), dot: $("dot"), status: $("statusText"),
  page: $("page"), timeline: $("timeline"), empty: $("empty"), footer: $("footer"), input: $("input"), send: $("send"), separate: $("separate"), separateRow: $("separateRow")
};

const state = {
  sessionId: null,
  sessionUrl: null,
  status: null,
  after: null,
  transcriptTag: null,
  // Origins the human approved for this conversation, and what they chose to
  // stop being asked about: `tool:<origin>\n<name>` for one page tool,
  // `act:<origin>` for actions on a site. Two prefixes, so a page cannot name a
  // tool into the other's key.
  approved: new Set(),
  allowed: new Set(),
  policy: DEFAULT_CONFIRM,
  page: null,
  lastPage: {},
  sentDigest: null,
  pageLine: null,
  calls: new Map(),
  pendingUser: [],
  startPayload: null,
  ended: false,
  timer: null,
  syncing: false,
  failures: 0,
  syncError: null
};

// ---- In the page ----
//
// The functions below are injected into the tab, so each is self-contained:
// nothing outside its own body exists where it runs.

// List the page's WebMCP tools, and (in the isolated world only) keep the
// indicator chip alive. Resolves to `{ url, title, origin, available, tools }`.
async function pageTools(chip) {
  if (chip) {
    const store = window;
    let indicator = store.__zimmerIndicator;
    if (chip.remove) {
      indicator?.host.remove();
      clearInterval(indicator?.timer);
      store.__zimmerIndicator = null;
    } else {
      if (!indicator || !indicator.host.isConnected) {
        const host = document.createElement("div");
        host.id = "zimmer-interactive-indicator";
        host.style.cssText = "position:fixed;left:12px;bottom:12px;z-index:2147483646;pointer-events:none;";
        const root = host.attachShadow({ mode: "closed" });
        const style = document.createElement("style");
        style.textContent = `
          .chip { all: initial; display: inline-flex; align-items: center; gap: 6px; padding: 5px 10px; border-radius: 9999px;
            font: 500 12px/1.3 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
            background: #1f2937; color: #f9fafb; box-shadow: 0 4px 12px rgba(0,0,0,0.3); opacity: 0.92; }
          .dot { width: 8px; height: 8px; border-radius: 9999px; background: #34d399; }
          .chip.flash { background: #4f46e5; opacity: 1; }
          .chip.flash .dot { background: #fff; }`;
        const chipNode = document.createElement("div");
        chipNode.className = "chip";
        const dot = document.createElement("span");
        dot.className = "dot";
        const label = document.createElement("span");
        chipNode.append(dot, label);
        root.append(style, chipNode);
        document.documentElement.appendChild(host);
        clearInterval(indicator?.timer);
        indicator = store.__zimmerIndicator = { host, chipNode, label, seen: Date.now(), flashTimer: null };
        // The panel refreshes this every sync. When it stops, the chip goes.
        indicator.timer = setInterval(() => {
          if (Date.now() - indicator.seen < 6000) return;
          indicator.host.remove();
          clearInterval(indicator.timer);
          if (store.__zimmerIndicator === indicator) store.__zimmerIndicator = null;
        }, 1000);
      }
      indicator.seen = Date.now();
      indicator.label.textContent = chip.text;
      if (chip.flash) {
        indicator.chipNode.classList.add("flash");
        clearTimeout(indicator.flashTimer);
        indicator.flashTimer = setTimeout(() => indicator.chipNode.classList.remove("flash"), 2500);
      }
    }
  }

  const page = { url: location.href, title: document.title, origin: location.origin, available: false, tools: [] };
  const context = document.modelContext;
  if (!context || typeof context.getTools !== "function") return page;

  page.available = true;
  const tools = Array.from(await context.getTools());
  // A Tool does not survive JSON.stringify or structuredClone, so its fields
  // are copied one by one. Before Chrome 155 the schema was a JSON string.
  // Cut here to what Zimmer keeps (BrowserLink's caps), so a page that
  // registers something enormous cannot push a sync over the body limit.
  page.tools = tools.filter((tool) => String(tool.name).length <= 128).slice(0, 64).map((tool) => {
    let schema = tool.inputSchema;
    if (typeof schema === "string") {
      try {
        schema = JSON.parse(schema);
      } catch {
        schema = null;
      }
    }
    if (!schema || typeof schema !== "object" || JSON.stringify(schema).length > 8000) schema = null;
    const hints = tool.annotations || {};
    return {
      name: String(tool.name),
      title: tool.title ? String(tool.title).slice(0, 1000) : "",
      description: String(tool.description || "").slice(0, 1000),
      input_schema: schema,
      annotations: {
        readOnlyHint: hints.readOnlyHint === true,
        consequentialHint: hints.consequentialHint === true,
        untrustedContentHint: hints.untrustedContentHint === true,
        debugging: hints.debugging === true
      }
    };
  });
  return page;
}

// Run one tool, as a browser-native WebMCP call. Resolves to
// `{ ok: true, result }` (the result as the JSON string the browser gives),
// `{ ok: false, missing: true }` or `{ ok: false, error }`.
//
// `expectedOrigin` is the site the human approved, checked again here, in the
// document about to be touched: the tab may have moved since the panel looked.
async function pageCall(name, input, expectedOrigin) {
  if (location.origin !== expectedOrigin) return { ok: false, moved: location.origin };
  const context = document.modelContext;
  if (!context || typeof context.getTools !== "function") return { ok: false, missing: true };
  const tool = Array.from(await context.getTools()).find((candidate) => candidate.name === name);
  if (!tool) return { ok: false, missing: true };
  try {
    // Before Chrome 155 executeTool took its input as a JSON string; that is
    // the same build in which the schema was one.
    const legacy = typeof tool.inputSchema === "string";
    const output = await context.executeTool(tool, legacy ? JSON.stringify(input) : input);
    if (output === null || output === undefined) return { ok: true, result: "" };
    return { ok: true, result: typeof output === "string" ? output : JSON.stringify(output) };
  } catch (error) {
    return { ok: false, error: String(error?.message || error) };
  }
}

// The page as text, for a session that has to work through the DOM: headings,
// paragraphs and list items in document order, and a numbered reference on
// everything that can be clicked or typed into — `[12] button "Add to cart"`.
// The numbers live in this (isolated) world, one per element for as long as
// the document does, so `pageAct` can find the element again and the page's
// own scripts cannot see or forge them.
//
// Only what is rendered counts, as in the Quick Router's capture: nothing
// hidden, no scripts or styles. What is typed in a field is never returned,
// only whether it is filled.
function pageRead(mode, maxChars, expectedOrigin) {
  if (location.origin !== expectedOrigin) return { ok: false, moved: location.origin };
  const store = window.__zimmerRefs || (window.__zimmerRefs = { next: 1, byElement: new WeakMap(), byRef: new Map() });
  const refFor = (element) => {
    let ref = store.byElement.get(element);
    if (!ref) {
      ref = store.next++;
      store.byElement.set(element, ref);
      store.byRef.set(ref, new WeakRef(element));
    }
    return ref;
  };
  const clean = (text, limit) => {
    const flat = String(text || "").replace(/\s+/g, " ").trim();
    return flat.length > limit ? `${flat.slice(0, limit)}…` : flat;
  };
  const SKIP = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "SVG", "IFRAME", "OBJECT", "EMBED", "HEAD", "LINK", "META"]);
  const BLOCK = new Set(["P", "DIV", "SECTION", "ARTICLE", "MAIN", "HEADER", "FOOTER", "NAV", "ASIDE", "UL", "OL", "LI", "TABLE", "TR", "FORM", "FIELDSET", "BLOCKQUOTE", "PRE", "DL", "DT", "DD", "H1", "H2", "H3", "H4", "H5", "H6", "HR", "BR", "DETAILS", "LABEL"]);
  const ROLES = new Set(["button", "link", "tab", "menuitem", "menuitemcheckbox", "menuitemradio", "checkbox", "radio", "switch", "option", "combobox", "textbox", "searchbox", "slider", "treeitem"]);

  const hidden = (element) => {
    if (element.hidden || element.getAttribute("aria-hidden") === "true") return true;
    const style = getComputedStyle(element);
    return style.display === "none" || style.visibility === "hidden" || style.opacity === "0";
  };
  const drawn = (element) => {
    const box = element.getBoundingClientRect();
    return box.width > 0 && box.height > 0;
  };
  // What kind of thing this is to act on, or null.
  const roleOf = (element) => {
    const tag = element.tagName;
    const role = (element.getAttribute("role") || "").toLowerCase();
    if (tag === "A" && element.hasAttribute("href")) return "link";
    if (tag === "BUTTON" || tag === "SUMMARY") return "button";
    if (tag === "SELECT") return "dropdown";
    if (tag === "TEXTAREA") return "textbox";
    if (tag === "INPUT") {
      const type = (element.getAttribute("type") || "text").toLowerCase();
      if (type === "hidden") return null;
      if (["button", "submit", "reset", "image"].includes(type)) return "button";
      if (type === "checkbox" || type === "radio") return type;
      if (type === "password") return "password field";
      if (type === "file") return "file picker";
      return type === "text" ? "textbox" : `${type} field`;
    }
    if (element.isContentEditable && !element.parentElement?.isContentEditable) return "textbox";
    if (ROLES.has(role)) return role;
    if (element.hasAttribute("onclick")) return "clickable";
    // A div made clickable by script: the outermost element showing a pointer.
    if (getComputedStyle(element).cursor === "pointer" && element.parentElement && getComputedStyle(element.parentElement).cursor !== "pointer"
        && !element.querySelector("a[href], button, input, select, textarea")) return "clickable";
    return null;
  };
  const nameOf = (element) => {
    const labelled = element.getAttribute("aria-labelledby");
    const byId = labelled ? labelled.split(/\s+/).map((id) => document.getElementById(id)?.innerText || "").join(" ") : "";
    const label = element.labels && element.labels[0] ? element.labels[0].innerText : "";
    const tag = element.tagName;
    // Never the text of something a person types into: that is their words,
    // not the control's name.
    const typedInto = element.isContentEditable || ["textbox", "searchbox", "combobox"].includes((element.getAttribute("role") || "").toLowerCase());
    const own = tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || typedInto
      ? (tag === "INPUT" && ["button", "submit", "reset"].includes(element.type) ? element.value : "")
      : element.innerText;
    return clean(element.getAttribute("aria-label") || byId || label || own || element.getAttribute("placeholder")
      || element.getAttribute("title") || element.querySelector("img[alt]")?.getAttribute("alt") || element.getAttribute("name") || "", 100);
  };
  const describe = (element, role) => {
    let line = `[${refFor(element)}] ${role} "${nameOf(element)}"`;
    const tag = element.tagName;
    if (role === "link") {
      const href = element.getAttribute("href") || "";
      if (href && !href.startsWith("javascript:")) line += ` → ${clean(href, 120)}`;
    } else if (role === "checkbox" || role === "radio" || role === "switch") {
      const checked = tag === "INPUT" ? element.checked : element.getAttribute("aria-checked") === "true";
      line += checked ? " (checked)" : " (not checked)";
    } else if (tag === "SELECT") {
      const options = Array.from(element.options).slice(0, 25).map((option) => `"${clean(option.label || option.text, 40)}"`);
      line += ` (options: ${options.join(", ")}${element.options.length > 25 ? ", …" : ""})`;
    } else if (tag === "INPUT" || tag === "TEXTAREA") {
      line += element.value ? " (filled)" : " (empty)";
    } else if (element.isContentEditable || role === "textbox" || role === "searchbox" || role === "combobox") {
      line += element.innerText.trim() ? " (filled)" : " (empty)";
    }
    if (element.disabled || element.getAttribute("aria-disabled") === "true") line += " (disabled)";
    return line;
  };

  const lines = [];
  let buffer = "";
  const flush = (prefix = "") => {
    const text = buffer.replace(/\s+/g, " ").trim();
    buffer = "";
    if (text && mode !== "interactive") lines.push(prefix + text);
  };
  const walk = (node) => {
    if (node.nodeType === Node.TEXT_NODE) {
      buffer += node.nodeValue;
      return;
    }
    if (node.nodeType !== Node.ELEMENT_NODE) return;
    const tag = node.tagName.toUpperCase();
    if (SKIP.has(tag) || node.id === "zimmer-interactive-indicator" || node.id === "zimmer-quick-router-host") return;
    if (hidden(node)) return;

    const role = roleOf(node);
    if (role && (drawn(node) || tag === "OPTION")) {
      flush();
      lines.push(describe(node, role));
      return;
    }
    // A field that is not drawn is still a field: what is in it is not page text.
    if (tag === "TEXTAREA" || tag === "SELECT" || tag === "INPUT" || node.isContentEditable) return;
    const heading = tag.match(/^H([1-6])$/);
    const block = BLOCK.has(tag);
    if (block) flush();
    if (tag === "IMG") {
      const alt = node.getAttribute("alt");
      if (alt) buffer += ` [image: ${alt}] `;
      return;
    }
    for (const child of node.childNodes) walk(child);
    if (node.shadowRoot) for (const child of node.shadowRoot.childNodes) walk(child);
    if (heading) {
      flush(`${"#".repeat(Number(heading[1]))} `);
    } else if (tag === "LI") {
      flush("- ");
    } else if (block) {
      flush();
    }
  };
  walk(document.body || document.documentElement);
  flush();

  const total = document.documentElement.scrollHeight - window.innerHeight;
  const position = total <= 0 ? "the whole page fits on screen" : `scrolled ${Math.round((window.scrollY / total) * 100)}% down`;
  const header = `URL: ${location.href}\nTitle: ${document.title}\nView: ${position}\n\n`;
  let body = lines.join("\n");
  if (!body) body = mode === "interactive" ? "(nothing on this page can be clicked or typed into)" : "(the page shows no text)";
  const room = Math.max(500, maxChars - header.length);
  if (body.length > room) {
    body = `${body.slice(0, room)}\n[cut at ${room} of ${body.length} characters — ask for mode "interactive" for a shorter page]`;
  }
  return { ok: true, result: header + body, origin: location.origin };
}

// One action on an element `pageRead` numbered. `describeOnly` answers what the
// element is without touching it, for the question the panel asks first.
// Resolves to `{ ok: true, description, result }` or `{ ok: false, error }`.
//
// These are synthetic events: scripted, so `isTrusted` is false on them. Most
// pages do not care; one that checks will ignore them.
async function pageAct(action, input, describeOnly, expectedOrigin) {
  if (location.origin !== expectedOrigin) return { ok: false, moved: location.origin };
  const store = window.__zimmerRefs;
  const clean = (text) => String(text || "").replace(/\s+/g, " ").trim().slice(0, 100);
  let element = null;
  if (input.ref !== undefined && input.ref !== null) {
    element = store?.byRef.get(Number(input.ref))?.deref() || null;
    if (!element || !element.isConnected) {
      return { ok: false, error: `No element with reference ${input.ref} on this page now. References do not survive a navigation or a redraw: read the page again.` };
    }
  }
  const label = (target) => {
    if (!target) return "the page";
    const name = clean(target.getAttribute("aria-label") || (target.labels && target.labels[0] ? target.labels[0].innerText : "")
      || (["INPUT", "TEXTAREA", "SELECT"].includes(target.tagName) ? "" : target.innerText)
      || target.getAttribute("placeholder") || target.getAttribute("title") || target.getAttribute("name") || "");
    const kind = target.tagName === "A" ? "link" : target.tagName === "INPUT" ? `${target.type || "text"} field` : target.tagName.toLowerCase();
    return `${kind} "${name}"`;
  };
  const description = label(element);
  const fire = (target, type, init = {}) => target.dispatchEvent(new (init.key !== undefined ? KeyboardEvent : Event)(type, { bubbles: true, cancelable: true, composed: true, ...init }));
  const setValue = (target, value) => {
    const proto = target.tagName === "TEXTAREA" ? HTMLTextAreaElement.prototype : target.tagName === "SELECT" ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
    Object.getOwnPropertyDescriptor(proto, "value").set.call(target, value);
    target.dispatchEvent(new InputEvent("input", { bubbles: true, composed: true }));
    fire(target, "change");
  };
  const pressEnter = (target) => {
    const proceed = fire(target, "keydown", { key: "Enter", code: "Enter" });
    fire(target, "keypress", { key: "Enter", code: "Enter" });
    fire(target, "keyup", { key: "Enter", code: "Enter" });
    // What a browser does: Enter submits from a single-line field, and nowhere
    // else. After this function has answered, since a submit can replace the
    // document.
    const singleLine = target.tagName === "INPUT" && !["checkbox", "radio", "button", "submit", "reset", "file", "image", "range", "color"].includes(target.type);
    if (proceed && singleLine && target.form) setTimeout(() => target.form.requestSubmit(), 0);
  };

  switch (action) {
    case "click": {
      if (describeOnly) return { ok: true, description };
      if (element.disabled) return { ok: false, error: `${description} is disabled.` };
      element.scrollIntoView({ block: "center", inline: "nearest" });
      const box = element.getBoundingClientRect();
      const at = { bubbles: true, cancelable: true, composed: true, view: window, clientX: box.left + box.width / 2, clientY: box.top + box.height / 2, button: 0 };
      // The click itself goes after the answer: it can navigate, and a document
      // that is gone cannot answer.
      setTimeout(() => {
        element.dispatchEvent(new PointerEvent("pointerdown", at));
        element.dispatchEvent(new MouseEvent("mousedown", at));
        if (typeof element.focus === "function") element.focus({ preventScroll: true });
        element.dispatchEvent(new PointerEvent("pointerup", at));
        element.dispatchEvent(new MouseEvent("mouseup", at));
        element.click();
      }, 0);
      return { ok: true, description, result: `Clicked ${description}.` };
    }
    case "type": {
      const tag = element.tagName;
      if (tag === "INPUT" && element.type === "password") {
        return { ok: false, error: "That is a password field. Zimmer does not type passwords: ask the user to type it." };
      }
      const editable = element.isContentEditable;
      if (!editable && tag !== "TEXTAREA" && !(tag === "INPUT" && !["checkbox", "radio", "button", "submit", "reset", "file", "image", "hidden"].includes(element.type))) {
        return { ok: false, error: `${description} is not something text can be typed into.` };
      }
      if (describeOnly) return { ok: true, description };
      if (element.disabled || element.readOnly) return { ok: false, error: `${description} cannot be edited.` };
      element.scrollIntoView({ block: "center", inline: "nearest" });
      element.focus();
      if (editable) {
        document.getSelection().selectAllChildren(element);
        document.execCommand("insertText", false, String(input.text));
      } else {
        setValue(element, String(input.text));
      }
      if (input.submit) pressEnter(element);
      return { ok: true, description, result: `Typed into ${description}${input.submit ? " and pressed Enter" : ""}.` };
    }
    case "select_option": {
      if (element.tagName !== "SELECT") return { ok: false, error: `${description} is not a dropdown.` };
      const wanted = String(input.value).trim().toLowerCase();
      const option = Array.from(element.options).find((candidate) => candidate.value.toLowerCase() === wanted || (candidate.label || candidate.text).trim().toLowerCase() === wanted);
      if (!option) return { ok: false, error: `${description} has no option "${input.value}".` };
      if (describeOnly) return { ok: true, description };
      setValue(element, option.value);
      return { ok: true, description, result: `Chose "${clean(option.label || option.text)}" in ${description}.` };
    }
    case "press_key": {
      const target = element || document.activeElement || document.body;
      if (describeOnly) return { ok: true, description: label(element || (document.activeElement !== document.body ? document.activeElement : null)) };
      const key = String(input.key);
      if (key === "Enter") {
        pressEnter(target);
      } else {
        fire(target, "keydown", { key, code: key });
        fire(target, "keyup", { key, code: key });
      }
      return { ok: true, description, result: `Pressed ${key} on ${label(element || (target !== document.body ? target : null))}.` };
    }
    case "scroll": {
      if (describeOnly) return { ok: true, description };
      if (element) {
        element.scrollIntoView({ block: "center", inline: "nearest" });
      } else if (input.direction === "top") {
        window.scrollTo({ top: 0 });
      } else if (input.direction === "bottom") {
        window.scrollTo({ top: document.documentElement.scrollHeight });
      } else {
        window.scrollBy({ top: (input.direction === "up" ? -0.8 : 0.8) * window.innerHeight });
      }
      return { ok: true, description, result: element ? `Scrolled ${description} into view.` : `Scrolled ${input.direction}.` };
    }
    default:
      return { ok: false, error: `Unknown action ${action}.` };
  }
}

// ---- Reaching the page ----

function chipFor(extra = {}) {
  if (!state.sessionId || state.ended) return { remove: true };
  return { text: `Zimmer session #${state.sessionId} can use this page`, ...extra };
}

const INJECT_TIMEOUT_MS = 8000;

// Run one function in the tab. Bounded: a page's polyfill can hand back a
// promise that never settles, and an open alert() stalls every script in the
// tab, and neither may freeze the panel. `timeoutMs` is longer only for a
// page's own tool, which is allowed to take its time.
async function inject(world, func, args, timeoutMs = INJECT_TIMEOUT_MS) {
  let timer;
  const timedOut = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("the page did not answer in time")), timeoutMs);
  });
  try {
    const [frame] = await Promise.race([chrome.scripting.executeScript({ target: { tabId: TAB_ID }, world, func, args }), timedOut]);
    return frame?.result;
  } finally {
    clearTimeout(timer);
  }
}

// The page as it is now. Native WebMCP is in the isolated world, where the
// built-ins this leans on are the extension's own. Only when it is not there
// is the page's own world asked, which is where a polyfill lives.
async function probe(chipExtra) {
  let info;
  try {
    info = await inject("ISOLATED", pageTools, [chipFor(chipExtra)]);
  } catch (error) {
    return { access: false, error: error?.message || String(error) };
  }
  if (!info) return { access: false, error: "The page did not answer." };
  // A sandboxed or file: document has no origin to approve.
  if (!originOf(info.origin)) return { access: false, error: "This page has no web origin." };

  let world = "ISOLATED";
  if (!info.available) {
    try {
      const main = await inject("MAIN", pageTools, [null]);
      if (main?.available) {
        info = main;
        world = "MAIN";
      }
    } catch {
      // The page's own world refused; the isolated answer stands.
    }
  }
  // `debugging` tools are for developers; the spec has end-user agents leave them out.
  const tools = (info.tools || []).filter((tool) => !tool.annotations.debugging);
  return { access: true, world, url: info.url, title: info.title, origin: info.origin, available: info.available, tools };
}

function blockReason(page) {
  if (!page.access) return "no_page_access";
  return state.approved.has(page.origin) ? null : "origin_not_approved";
}

// ---- Zimmer ----

function path(suffix = "") {
  return `/api/v1/browser_sessions/${state.sessionId}${suffix}`;
}

async function saveBinding() {
  if (!state.sessionId || state.ended) return;
  await chrome.storage.session.set({
    [TAB_KEY]: { sessionId: state.sessionId, sessionUrl: state.sessionUrl, approved: [...state.approved], allowed: [...state.allowed] }
  });
}

function originOf(url) {
  try {
    const parsed = new URL(url);
    return parsed.protocol === "http:" || parsed.protocol === "https:" ? parsed.origin : null;
  } catch {
    return null;
  }
}

// Start a conversation from the composer's payload: the words, the page, the pin.
async function start(payload) {
  resetConversation();
  state.startPayload = payload;
  const origin = originOf(payload.page_url);
  if (origin) state.approved.add(origin);
  addPendingUser(payload.prompt);
  setStatus("working", "Starting a session…");

  const result = await Api.request("POST", "/api/v1/browser_sessions", payload);
  if (!result.ok) {
    dropPendingUser();
    setStatus("over", "Not started");
    // Zimmer's own 401 answers in JSON; an access proxy's refusal has its own wording.
    const aboutKey = result.status === 401 && result.body?.message;
    addNote(aboutKey
      ? "Zimmer refused the key for interactive mode. It needs a Browser interactive key: mint one on Settings → API keys in Zimmer and paste it in the extension's options. A Quick Router key cannot read a conversation back, so it cannot hold one."
      : `Not started. ${result.error}`, { error: true, signInUrl: result.signInUrl });
    ui.input.value = payload.prompt;
    showFooter();
    return;
  }

  const { baseUrl } = await Settings.loadSettings();
  state.sessionId = result.body.session_id;
  state.sessionUrl = webUrl(result.body.session_url) || `${baseUrl}/sessions/${state.sessionId}`;
  state.startPayload = null;
  Settings.saveWebUiUrl(baseUrl, result.body.session_url).catch(() => {});
  await saveBinding();
  showSession();
  syncNow();
}

function resume(binding) {
  resetConversation();
  state.sessionId = binding.sessionId;
  state.sessionUrl = webUrl(binding.sessionUrl);
  state.approved = new Set(binding.approved || []);
  state.allowed = new Set(binding.allowed || []);
  showSession();
  setStatus("working", "Reconnecting…");
  syncNow();
}

function webUrl(value) {
  return originOf(value) ? value : null;
}

function schedule(delay) {
  clearTimeout(state.timer);
  if (state.ended || !state.sessionId) return;
  state.timer = setTimeout(sync, delay);
}

function syncNow() {
  schedule(0);
}

// One tick: look at the page, tell Zimmer, take what came back.
async function sync() {
  if (state.syncing || state.ended || !state.sessionId) return;
  state.syncing = true;
  try {
    const page = await probe();
    state.page = page;
    const blocked = blockReason(page);
    // Of a site the human has not approved, the session is told the origin and
    // nothing else: a URL or a title can be the private part.
    if (page.access) state.lastPage = blocked ? { origin: page.origin } : { url: page.url, title: page.title, origin: page.origin };
    const tools = blocked ? [] : page.tools;
    renderPageLine(page, blocked);

    const body = {
      after: state.after,
      transcript_tag: state.transcriptTag,
      page: { ...state.lastPage, webmcp_available: !blocked && page.available === true, block_reason: blocked }
    };
    const digest = JSON.stringify([blocked, tools]);
    if (digest !== state.sentDigest) body.tools = tools;

    const sessionId = state.sessionId;
    const result = await Api.request("POST", path("/sync"), body);
    // A conversation that replaced this one mid-request starts its own loop.
    if (state.sessionId !== sessionId || state.ended) return schedule(0);

    if (!result.ok) {
      state.failures += 1;
      // Gone for good: the key was revoked or changed, or the link is not this key's.
      if (result.status === 401 || result.status === 404) {
        addNote(result.status === 401
          ? "Zimmer no longer accepts this key, so the conversation is disconnected here. Check the key in the extension's options."
          : "Zimmer has no conversation for this tab under this key any more.", { error: true });
        return end({ tellZimmer: false, statusText: "Disconnected" });
      }
      showSyncError(result);
      return schedule(Math.min(SYNC_BACKOFF_MAX_MS, SYNC_IDLE_MS * 2 ** Math.min(state.failures, 3)));
    }

    state.failures = 0;
    clearSyncError();
    if (body.tools) state.sentDigest = digest;
    applySync(result.body);
    schedule(isActive() ? SYNC_ACTIVE_MS : SYNC_IDLE_MS);
  } catch (error) {
    // Whatever went wrong, the loop goes on: a panel that silently stops
    // syncing looks connected and is not.
    state.failures += 1;
    showSyncError({ error: `The panel hit an error (${error?.message || error}).` });
    schedule(SYNC_IDLE_MS * 2);
  } finally {
    state.syncing = false;
  }
}

function isActive() {
  if (["running", "waiting"].includes(state.status)) return true;
  if (state.pendingUser.length) return true;
  return [...state.calls.values()].some((card) => !card.settled);
}

function applySync(body) {
  const session = body.session || {};
  state.status = session.status || state.status;
  if (session.title) ui.title.textContent = session.title;
  state.transcriptTag = body.transcript_tag ?? state.transcriptTag;
  showStatus();

  for (const message of body.messages || []) {
    if (state.after !== null && message.index <= state.after) continue;
    state.after = message.index;
    addMessage(message);
  }
  for (const call of body.tool_calls || []) {
    if (!state.calls.has(call.call_id)) handleCall(call);
  }
}

function showStatus() {
  const [kind, text] = {
    running: ["working", "Working…"],
    waiting: ["working", "Starting…"],
    needs_input: ["idle", "Waiting for you"],
    archived: ["over", "Archived — the conversation is over"],
    failed: ["over", "The session failed"]
  }[state.status] || ["", "Connected"];
  setStatus(kind, text);
  // Only a message queued behind a turn has one to join.
  ui.separateRow.hidden = !["running", "waiting"].includes(state.status);
}

// ---- Tool calls ----

function needsConfirmation(tool, origin) {
  if (state.policy === "never") return false;
  if (state.allowed.has(`tool:${origin}\n${tool.name}`)) return false;
  if (state.policy === "always") return true;
  // The hints are the page's own claim. A page that lies about them can
  // already run any script it likes on its own origin; the question protects
  // an honest site from a session that was misled.
  return !(tool.annotations.readOnlyHint && !tool.annotations.consequentialHint);
}

async function report(call, status, extra = {}) {
  return Api.request("POST", path(`/tool_calls/${encodeURIComponent(call.call_id)}/result`), { status, ...extra });
}

// A call the session made, from arrival to answer. Every exit reports to
// Zimmer or was refused by it; nothing is left for the session to time out on
// except a human who has not answered.
async function handleCall(call) {
  if (call.kind === "read") return handleRead(call);
  if (call.kind === "act") return handleAct(call);

  const card = addCallCard(call);
  state.calls.set(call.call_id, card);

  const refuse = async (reason) => {
    card.finish("bad", "Not run", reason);
    await report(call, "cancelled", { error: reason });
  };

  const page = await probe();
  if (!page.access) return refuse("The extension cannot reach the page in this tab any more.");
  if (!state.approved.has(page.origin)) return refuse(`The tab is on ${page.origin}, which has not been approved for this conversation.`);
  const tool = page.tools.find((candidate) => candidate.name === call.name);
  if (!tool) return refuse(`The page no longer offers a tool named ${call.name}.`);
  card.setOrigin(page.origin);

  if (needsConfirmation(tool, page.origin)) {
    const kind = tool.annotations.readOnlyHint ? "reads from" : "may change things on";
    const answer = await card.ask({
      question: `The session wants to run this tool, which ${kind} this page as you. ${tool.description ? `The page describes it as: “${tool.description}”` : ""}`,
      choices: [["once", "Allow once", "allow"], ["always", "Always allow this tool here", ""], ["deny", "Deny", "deny"]]
    }, new Date(call.expires_at).getTime());
    if (answer === "expired") return card.finish("bad", "Expired", "Zimmer stopped waiting before this was approved. It did not run.");
    if (answer === "deny") {
      card.finish("bad", "Declined", "You declined this call. It did not run.");
      await report(call, "denied");
      return;
    }
    if (answer === "always") {
      state.allowed.add(`tool:${page.origin}\n${tool.name}`);
      saveBinding();
    }
  }

  if (state.ended) return;
  // Before the page is touched: only a call Zimmer still holds as pending may
  // run, so one the session was told had timed out never runs late.
  const claim = await Api.request("POST", path(`/tool_calls/${encodeURIComponent(call.call_id)}/claim`), { page_origin: page.origin });
  if (!claim.ok) {
    return card.finish("bad", "Not run", claim.status === 409
      ? "Zimmer had already stopped waiting for this call. It did not run."
      : `Zimmer could not be told the call was starting (${claim.error}). It did not run.`);
  }

  card.running();
  let outcome;
  try {
    await inject("ISOLATED", pageTools, [chipFor({ flash: true })]).catch(() => {});
    outcome = await inject(page.world, pageCall, [call.name, call.arguments || {}, page.origin], TOOL_TIMEOUT_MS);
  } catch (error) {
    outcome = { ok: false, error: `The page went away or did not answer while the tool was running (${error?.message || error}). It may have taken effect.` };
  }

  if (outcome?.ok) {
    const result = cut(outcome.result);
    card.finish("done", "Done", result || "(no result)");
    await report(call, "completed", { result });
  } else {
    const error = outcome?.moved ? movedMessage(outcome.moved)
      : outcome?.missing ? `The page no longer offers a tool named ${call.name}.` : (outcome?.error || "The tool failed.");
    card.finish("bad", "Failed", error);
    await report(call, "failed", { error });
  }
  syncNow();
}

// The page, read for the session. No question is asked: the human approved the
// site, and reading changes nothing. It is still claimed, like every call.
async function handleRead(call) {
  const line = el("div", "used", "reading the page…");
  append(line);
  const card = { settled: false, finish() { card.settled = true; } };
  state.calls.set(call.call_id, card);
  const fail = async (status, reason) => {
    card.settled = true;
    line.textContent = `could not read the page: ${reason}`;
    await report(call, status, { error: reason });
  };

  const page = await probe();
  if (!page.access) return fail("cancelled", "the extension cannot reach the page in this tab any more.");
  if (!state.approved.has(page.origin)) return fail("cancelled", `the tab is on ${page.origin}, which has not been approved for this conversation.`);

  if (state.ended) return;
  const claim = await Api.request("POST", path(`/tool_calls/${encodeURIComponent(call.call_id)}/claim`), { page_origin: page.origin });
  if (!claim.ok) {
    card.settled = true;
    line.textContent = "did not read the page: Zimmer had stopped waiting.";
    return;
  }
  let outcome;
  try {
    outcome = await inject("ISOLATED", pageRead, [call.arguments?.mode || "all", Math.min(RESULT_MAX, Number(call.arguments?.max_chars) || 20000), page.origin]);
  } catch (error) {
    outcome = { ok: false, error: `the page went away (${error?.message || error}).` };
  }
  card.settled = true;
  if (outcome?.ok) {
    line.textContent = `read the page (${outcome.result.length.toLocaleString()} characters)`;
    await report(call, "completed", { result: cut(outcome.result) });
  } else {
    const error = outcome?.moved ? movedMessage(outcome.moved) : (outcome?.error || "The page did not answer.");
    line.textContent = `could not read the page: ${error}`;
    await report(call, "failed", { error });
  }
  syncNow();
}

const QUIET_ACTIONS = new Set(["scroll", "wait"]);
const SETTLE_MS = 600;
const NAVIGATION_WAIT_MS = 10000;

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function waitForLoad() {
  const deadline = Date.now() + NAVIGATION_WAIT_MS;
  await sleep(300);
  while (Date.now() < deadline) {
    const tab = await chrome.tabs.get(TAB_ID).catch(() => null);
    if (!tab || tab.status === "complete") return;
    await sleep(200);
  }
}

// Whether an action waits for the human. Scrolling and waiting change nothing.
// Everything else is asked once per site, with "allow on this site" for the
// rest of the conversation — a question per click would be no assistant at all.
function actionNeedsConfirmation(action, origin) {
  if (QUIET_ACTIONS.has(action) || state.policy === "never") return false;
  return !state.allowed.has(`act:${origin}`);
}

// One action on the page through the DOM: click, type, choose, press, scroll,
// or leave for another URL.
async function handleAct(call) {
  const input = call.arguments || {};
  const action = call.name;
  const card = addCallCard({ ...call, arguments: input });
  state.calls.set(call.call_id, card);
  const refuse = async (reason) => {
    card.finish("bad", "Not run", reason);
    await report(call, "cancelled", { error: reason });
  };
  const expiresAt = new Date(call.expires_at).getTime();

  const page = await probe();
  if (!page.access) return refuse("The extension cannot reach the page in this tab any more.");
  if (!state.approved.has(page.origin)) return refuse(`The tab is on ${page.origin}, which has not been approved for this conversation.`);
  card.setOrigin(page.origin);

  const inPage = !["navigate", "go_back", "wait"].includes(action);
  let description = "";
  if (inPage) {
    // What it is aimed at, before anything is touched — and whether it can be done at all.
    let aim;
    try {
      aim = await inject("ISOLATED", pageAct, [action, input, true, page.origin]);
    } catch (error) {
      aim = { ok: false, error: `The page went away (${error?.message || error}).` };
    }
    if (!aim?.ok) {
      const error = aim?.moved ? movedMessage(aim.moved) : (aim?.error || "The page did not answer.");
      card.finish("bad", "Failed", error);
      await report(call, "cancelled", { error });
      return;
    }
    description = aim.description;
    card.setTarget(description);
  }

  // Leaving for a site the human has not approved is always asked: a URL can
  // carry what the session has read to somewhere else.
  const destination = action === "navigate" ? originOf(input.url) : null;
  if (action === "navigate" && !destination) return refuse("That is not an http(s) URL.");
  const leaving = destination && !state.approved.has(destination);

  if (leaving || actionNeedsConfirmation(action, page.origin)) {
    const host = new URL(page.origin).host;
    const answer = await card.ask({
      question: leaving
        ? `The session wants to take this tab to ${destination}, a site that is not part of this conversation yet.`
        : `The session wants to ${describeAction(action, input, description)} on this page, as you.`,
      choices: leaving
        // Access to that one site is asked of Chrome in the same click: the
        // tab is about to leave the site `activeTab` covers.
        ? [["always", `Go, and allow ${new URL(destination).host}`, "allow", () => chrome.permissions.request({ origins: [`${destination}/*`] }).catch(() => false)], ["deny", "Deny", "deny"]]
        : [["once", "Allow once", "allow"], ["always", `Allow actions on ${host}`, ""], ["deny", "Deny", "deny"]]
    }, expiresAt);
    if (answer === "expired") return card.finish("bad", "Expired", "Zimmer stopped waiting before this was approved. It did not run.");
    if (answer === "deny") {
      card.finish("bad", "Declined", "You declined this. It did not run.");
      await report(call, "denied");
      return;
    }
    if (answer === "always") {
      if (leaving) {
        state.approved.add(destination);
      } else {
        state.allowed.add(`act:${page.origin}`);
      }
      saveBinding();
    }
  }

  if (state.ended) return;
  const claim = await Api.request("POST", path(`/tool_calls/${encodeURIComponent(call.call_id)}/claim`), { page_origin: page.origin });
  if (!claim.ok) {
    return card.finish("bad", "Not run", claim.status === 409
      ? "Zimmer had already stopped waiting for this. It did not run."
      : `Zimmer could not be told this was starting (${claim.error}). It did not run.`);
  }

  card.running();
  let outcome;
  try {
    if (action === "navigate") {
      await chrome.tabs.update(TAB_ID, { url: input.url });
      await waitForLoad();
      outcome = { ok: true, result: `Went to ${input.url}.` };
    } else if (action === "go_back") {
      await chrome.tabs.goBack(TAB_ID);
      await waitForLoad();
      outcome = { ok: true, result: "Went back." };
    } else if (action === "wait") {
      const seconds = Math.min(10, Math.max(0, Number(input.seconds) || 1));
      await sleep(seconds * 1000);
      outcome = { ok: true, result: `Waited ${seconds} seconds.` };
    } else {
      await inject("ISOLATED", pageTools, [chipFor({ flash: true })]).catch(() => {});
      outcome = await inject("ISOLATED", pageAct, [action, input, false, page.origin]);
      // A click or a submit may be starting a navigation.
      await sleep(SETTLE_MS);
      const tab = await chrome.tabs.get(TAB_ID).catch(() => null);
      if (tab?.status === "loading") await waitForLoad();
    }
  } catch (error) {
    outcome = { ok: false, error: `It could not be done (${error?.message || error}).` };
  }

  if (!outcome?.ok) {
    const error = outcome?.moved ? movedMessage(outcome.moved) : (outcome?.error || "The action failed.");
    card.finish("bad", "Failed", error);
    await report(call, "failed", { error });
    return syncNow();
  }

  // Where the tab is afterwards, which is the session's cue to read again.
  const after = await probe();
  let where = "";
  if (!after.access) {
    where = "\nThe extension can no longer reach the page in this tab.";
  } else {
    where = `\nThe tab is on ${after.url} — "${after.title}".`;
    if (!state.approved.has(after.origin)) {
      where = `\nThe tab left for ${after.origin}, which is not approved for this conversation, so the page there is withheld until the user approves it in the panel.`;
      addNote(`That took the tab to ${after.origin}, which is not part of this conversation. The session cannot read or act on it unless you allow it above.`);
    }
    if (state.approved.has(after.origin) && after.url !== page.url) where += " The page changed: read it again before acting.";
  }
  card.finish("done", "Done", outcome.result);
  await report(call, "completed", { result: outcome.result + where });
  syncNow();
}

function describeAction(action, input, description) {
  switch (action) {
    case "click": return `click the ${description}`;
    case "type": {
      const text = String(input.text);
      const shown = text.length > 200 ? `${text.slice(0, 200)}…” (${text.length} characters in all)` : `${text}”`;
      return `type “${shown} into the ${description}${input.submit ? " and press Enter" : ""}`;
    }
    case "select_option": return `choose “${input.value}” in the ${description}`;
    case "press_key": return `press ${input.key} on ${description}`;
    case "navigate": return `go to ${input.url}`;
    case "go_back": return "go back";
    default: return action;
  }
}

// A page's own tool may take its time; Zimmer stops waiting at 90 seconds anyway.
const TOOL_TIMEOUT_MS = 95000;
// What Zimmer keeps of a result (BrowserToolCall::RESULT_MAX). Cut here, so a
// huge one is reported short rather than refused whole for its size.
const RESULT_MAX = 30000;

function cut(text) {
  const value = String(text ?? "");
  return value.length > RESULT_MAX ? `${value.slice(0, RESULT_MAX)}\n[cut at ${RESULT_MAX} of ${value.length} characters]` : value;
}

function movedMessage(origin) {
  return `The tab had moved to ${origin} by the time this was about to run, which is not the site it was approved for. Nothing was done there.`;
}

function addCallCard(call) {
  const node = el("div", "call");
  const head = el("div", "head");
  const stateNode = el("span", "state", "Checking the page…");
  head.append(el("span", null, call.kind === "act" ? "➜" : "⚙"), el("span", "name", call.name), stateNode);
  const where = el("div", "where");
  const target = el("div", "where");
  const args = el("pre", null, JSON.stringify(call.arguments || {}, null, 2));
  node.append(head, where, target, args);
  append(node);

  const card = {
    settled: false,
    setOrigin(origin) {
      where.textContent = `on ${origin}`;
    },
    setTarget(description) {
      target.textContent = description;
    },
    running() {
      node.className = "call";
      node.querySelector(".question")?.remove();
      node.querySelector(".buttons")?.remove();
      stateNode.textContent = "Running in the page…";
    },
    finish(kind, label, detail) {
      card.settled = true;
      node.className = `call ${kind}`;
      node.querySelector(".question")?.remove();
      node.querySelector(".buttons")?.remove();
      stateNode.textContent = label;
      if (detail) node.append(el("pre", "result", detail));
      scrollDown();
    },
    // Resolves to one of the choices' answers, or "expired".
    ask({ question: text, choices }, expiresAt) {
      node.className = "call ask";
      stateNode.textContent = "Needs your OK";
      const question = el("div", "question", text);
      const buttons = el("div", "buttons");
      node.append(question, buttons);
      return new Promise((resolve) => {
        const timer = setTimeout(() => resolve("expired"), Math.max(0, expiresAt - Date.now()));
        // `inClick` runs inside the click itself, for what Chrome allows only
        // during a user gesture.
        for (const [answer, label, className, inClick] of choices) {
          const button = el("button", className, label);
          button.addEventListener("click", () => {
            clearTimeout(timer);
            if (inClick) inClick();
            resolve(answer);
          });
          buttons.append(button);
        }
        // With the buttons in: the question is no use scrolled out of sight.
        node.scrollIntoView({ block: "end" });
      });
    }
  };
  return card;
}

// ---- The conversation ----

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function nearBottom() {
  return ui.timeline.scrollHeight - ui.timeline.scrollTop - ui.timeline.clientHeight < 80;
}

function scrollDown() {
  ui.timeline.scrollTop = ui.timeline.scrollHeight;
}

function append(node) {
  const stick = nearBottom();
  ui.empty.hidden = true;
  // Messages still on their way stay last.
  const firstPending = state.pendingUser[0]?.node;
  if (firstPending?.isConnected && node !== firstPending && !node.classList.contains("pending")) {
    ui.timeline.insertBefore(node, firstPending);
  } else {
    ui.timeline.appendChild(node);
  }
  if (stick) scrollDown();
}

function addPendingUser(text) {
  const node = el("div", "msg user pending", text);
  state.pendingUser.push({ text, node });
  append(node);
  scrollDown();
}

function dropPendingUser(text) {
  const index = text === undefined ? state.pendingUser.length - 1 : state.pendingUser.findIndex((pending) => pending.text === text);
  if (index < 0) return;
  state.pendingUser.splice(index, 1)[0].node.remove();
}

function addMessage(message) {
  if (message.role === "user") {
    dropPendingUser(message.text.trim());
    // Messages queued during a turn arrive as one, separated by a rule.
    for (const part of message.text.split("\n\n---\n\n")) dropPendingUser(part.trim());
    append(el("div", "msg user", message.text));
    return;
  }
  if (message.text) {
    const node = el("div", "msg assistant");
    node.append(renderMarkdown(message.text));
    append(node);
  }
  // Page-tool calls have their own cards; the rest are named in a line.
  const others = (message.tools || []).filter((name) => !SELF_TOOL.test(name));
  // `mcp__server__tool` reads as `tool`.
  const names = [...new Set(others.map((name) => name.replace(/^mcp__.+?__/, "")))];
  if (names.length) append(el("div", "used", `used ${names.join(", ")}`));
}

function addNote(text, { error = false, signInUrl = null } = {}) {
  const node = el("div", error ? "note error" : "note", text);
  if (webUrl(signInUrl)) {
    const link = el("a", null, "Sign in ↗");
    link.href = signInUrl;
    link.target = "_blank";
    link.rel = "noopener";
    node.append(" ", link);
  }
  append(node);
  return node;
}

function showSyncError(result) {
  const text = `Zimmer is not answering: ${result.error} Trying again.`;
  if (state.syncError) {
    state.syncError.firstChild.textContent = text;
  } else {
    state.syncError = addNote(text, { error: true, signInUrl: result.signInUrl });
  }
  setStatus("over", "Not connected");
}

function clearSyncError() {
  state.syncError?.remove();
  state.syncError = null;
}

// A session's reply, as nodes. The text is the model's, and can quote a page,
// so nothing here goes through innerHTML: paragraphs, lists, fenced and inline
// code, bold, headings, and http(s) links only.
function renderMarkdown(text) {
  const fragment = document.createDocumentFragment();
  const blocks = text.replace(/\r\n/g, "\n").split(/(```[\s\S]*?(?:```|$))/);
  for (const block of blocks) {
    if (block.startsWith("```")) {
      const code = block.replace(/^```[^\n]*\n?/, "").replace(/```$/, "");
      const pre = el("pre");
      pre.append(el("code", null, code.replace(/\n$/, "")));
      fragment.append(pre);
      continue;
    }
    for (const paragraph of block.split(/\n{2,}/)) {
      const lines = paragraph.split("\n").filter((line) => line.trim() !== "");
      if (!lines.length) continue;
      if (lines.every((line) => /^\s*([-*]|\d+\.)\s+/.test(line))) {
        const list = el("ul");
        for (const line of lines) {
          const item = el("li");
          inline(item, line.replace(/^\s*([-*]|\d+\.)\s+/, ""));
          list.append(item);
        }
        fragment.append(list);
        continue;
      }
      const heading = lines.length === 1 && lines[0].match(/^#{1,6}\s+(.*)$/);
      const node = el(heading ? "h4" : "p");
      if (heading) {
        inline(node, heading[1]);
      } else {
        lines.forEach((line, index) => {
          if (index) node.append(el("br"));
          inline(node, line);
        });
      }
      fragment.append(node);
    }
  }
  return fragment;
}

function inline(parent, text) {
  const pattern = /(`[^`]+`)|(\*\*[^*]+\*\*)|\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)|(https?:\/\/[^\s<>)]+)/g;
  let last = 0;
  for (const match of text.matchAll(pattern)) {
    parent.append(text.slice(last, match.index));
    last = match.index + match[0].length;
    if (match[1]) {
      parent.append(el("code", null, match[1].slice(1, -1)));
    } else if (match[2]) {
      parent.append(el("strong", null, match[2].slice(2, -2)));
    } else {
      const href = match[4] || match[5];
      const link = el("a", null, match[3] || href);
      link.href = href;
      link.target = "_blank";
      link.rel = "noopener";
      parent.append(link);
    }
  }
  parent.append(text.slice(last));
}

// ---- Chrome ----

function setStatus(kind, text) {
  ui.dot.className = `dot ${kind}`;
  ui.status.textContent = text;
}

function showFooter() {
  ui.footer.hidden = false;
  ui.input.focus();
}

function showSession() {
  ui.title.textContent = `Session #${state.sessionId}`;
  if (state.sessionUrl) {
    ui.link.href = state.sessionUrl;
    ui.link.hidden = false;
  }
  ui.end.hidden = false;
  showFooter();
}

function resetConversation() {
  clearTimeout(state.timer);
  Object.assign(state, {
    sessionId: null, sessionUrl: null, status: null, after: null, transcriptTag: null, approved: new Set(), allowed: new Set(),
    page: null, lastPage: {}, sentDigest: null, pageLine: null, calls: new Map(), pendingUser: [], startPayload: null,
    ended: false, failures: 0, syncError: null
  });
  ui.timeline.replaceChildren(ui.empty);
  ui.empty.hidden = true;
  ui.title.textContent = "Zimmer";
  ui.link.hidden = true;
  ui.end.hidden = true;
  ui.page.hidden = true;
  ui.footer.hidden = true;
  ui.input.value = "";
}

// The line under the header: what the session can reach on this tab, and why
// not when it cannot. Redrawn only when it changes, so an open tool list stays open.
function renderPageLine(page, blocked) {
  const digest = JSON.stringify([blocked, page.access && page.origin, page.available, page.access ? page.tools : null]);
  if (digest === state.pageLine) return;
  state.pageLine = digest;
  ui.page.hidden = false;
  ui.page.replaceChildren();

  if (blocked === "no_page_access") {
    ui.page.className = "page blocked";
    ui.page.append(el("span", "text", "Zimmer cannot reach this tab's page now: it moved to another site, or to a page extensions cannot run on. Press the Zimmer icon on the tab to attach it again."));
    return;
  }
  if (blocked === "origin_not_approved") {
    ui.page.className = "page blocked";
    ui.page.append(el("span", "text", `This tab is now on ${page.origin}. The page is withheld from the conversation.`));
    const allow = el("button", null, `Allow ${new URL(page.origin).host}`);
    allow.addEventListener("click", () => approve(page.origin, { askChrome: true }));
    ui.page.append(allow);
    return;
  }
  if (!page.available || !page.tools.length) {
    ui.page.className = "page none";
    ui.page.append(el("span", "text", page.available
      ? "This page supports WebMCP and has registered no tools. The session can read and act on it."
      : "No WebMCP tools on this page. The session can read and act on it."));
    return;
  }

  ui.page.className = "page";
  const details = el("details");
  const host = new URL(page.origin).host;
  details.append(el("summary", null, `${page.tools.length} WebMCP ${page.tools.length === 1 ? "tool" : "tools"} on ${host} — the session uses ${page.tools.length === 1 ? "it" : "them"} first`));
  const list = el("ul");
  for (const tool of page.tools) {
    const item = el("li");
    const readOnly = tool.annotations.readOnlyHint && !tool.annotations.consequentialHint;
    item.append(el("code", null, tool.name), " ", el("span", `hint ${readOnly ? "read" : "write"}`, readOnly ? "read-only" : "can change things"));
    if (tool.description) item.append(` ${tool.description}`);
    list.append(item);
  }
  details.append(list);
  ui.page.append(details);
}

// Approve a site for this conversation. Called from a click where it can be,
// and then Chrome is also asked for access to that one site: `activeTab` lapses
// whenever the tab leaves a site, and without access of its own the extension
// could not follow the conversation back to it. Declining that leaves the site
// approved for as long as `activeTab` lasts.
async function approve(origin, { askChrome = false } = {}) {
  if (askChrome) await chrome.permissions.request({ origins: [`${origin}/*`] }).catch(() => false);
  state.approved.add(origin);
  await saveBinding();
  syncNow();
}

// Disconnect this tab. The session is Zimmer's and keeps going there.
async function end({ tellZimmer = true, statusText = "Ended here — the session keeps going in Zimmer" } = {}) {
  if (!state.sessionId || state.ended) return;
  clearTimeout(state.timer);
  const ending = path();
  state.ended = true;
  for (const card of state.calls.values()) {
    if (!card.settled) card.finish("bad", "Not run", "The conversation was disconnected from this tab.");
  }
  ui.footer.hidden = true;
  ui.end.hidden = true;
  ui.page.hidden = true;
  setStatus("over", statusText);
  await chrome.storage.session.remove(TAB_KEY);
  inject("ISOLATED", pageTools, [{ remove: true }]).catch(() => {});
  if (tellZimmer) await Api.request("DELETE", ending);
}

async function sendFollowUp() {
  const text = ui.input.value.trim();
  if (!text) return;

  // The first message never reached Zimmer: this is that send, again.
  if (!state.sessionId && state.startPayload) {
    return start({ ...state.startPayload, prompt: text });
  }
  if (!state.sessionId || state.ended) return;

  ui.input.value = "";
  resizeInput();
  addPendingUser(text);
  // By default a message sent during a turn joins the one already queued.
  const separate = !ui.separateRow.hidden && ui.separate.checked;
  ui.separate.checked = false;
  const result = await Api.request("POST", path("/messages"), separate ? { prompt: text, separate } : { prompt: text });
  if (!result.ok) {
    dropPendingUser(text);
    addNote(`Not sent. ${result.error}`, { error: true, signInUrl: result.signInUrl });
    if (!ui.input.value) ui.input.value = text;
    return;
  }
  syncNow();
}

function resizeInput() {
  ui.input.style.height = "auto";
  ui.input.style.height = `${Math.min(ui.input.scrollHeight, 160)}px`;
}

ui.send.addEventListener("click", sendFollowUp);
ui.input.addEventListener("input", resizeInput);
ui.input.addEventListener("keydown", (event) => {
  if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
    event.preventDefault();
    sendFollowUp();
  }
});
ui.end.addEventListener("click", () => end());

// Closing the panel disconnects the tab at once, rather than leaving Zimmer to
// notice the silence. The binding stays, so reopening the panel picks the
// conversation up again.
window.addEventListener("pagehide", () => {
  if (state.sessionId && !state.ended) Api.request("DELETE", path(), undefined, { keepalive: true });
});

chrome.tabs.onRemoved.addListener((tabId) => {
  if (tabId === TAB_ID && IN_WINDOW) window.close();
});

// A new first message for this tab — the composer's Send — and the icon pressed
// on a tab that has a conversation. Both reach here through `storage.session`,
// which the page's scripts cannot read or write.
let lastStartTaken = null;
async function takeStart(entry) {
  // Seen twice when it lands between this page's first read and its listener.
  if (!entry?.payload?.prompt || entry.at === lastStartTaken) return;
  lastStartTaken = entry.at;
  await chrome.storage.session.remove(START_KEY);
  if (state.sessionId && !state.ended) await end({ statusText: "Replaced by a new conversation" });
  start(entry.payload);
}

chrome.storage.session.onChanged.addListener(async (changes) => {
  if (changes[START_KEY]?.newValue) takeStart(changes[START_KEY].newValue);
  if (changes[REATTACH_KEY]?.newValue && state.sessionId && !state.ended) {
    // The gesture on the tab is the approval of whatever site it is on now.
    const page = await probe();
    if (page.access) await approve(page.origin);
  }
});

chrome.storage.local.onChanged.addListener((changes) => {
  if (changes[CONFIRM_KEY]) state.policy = changes[CONFIRM_KEY].newValue || DEFAULT_CONFIRM;
});

(async () => {
  if (!Number.isInteger(TAB_ID) || TAB_ID <= 0) {
    ui.status.textContent = "Opened without a tab";
    return;
  }
  state.policy = (await chrome.storage.local.get(CONFIRM_KEY))[CONFIRM_KEY] || DEFAULT_CONFIRM;
  const stored = await chrome.storage.session.get([START_KEY, TAB_KEY]);
  if (stored[START_KEY]) {
    takeStart(stored[START_KEY]);
  } else if (stored[TAB_KEY]?.sessionId) {
    resume(stored[TAB_KEY]);
  }
})();
