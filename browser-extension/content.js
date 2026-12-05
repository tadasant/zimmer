// The pin and the composer, injected into the current tab when the toolbar
// icon is clicked or a shortcut pressed. Everything it draws lives in a shadow
// root on one host element, so the page's CSS cannot restyle it and it cannot
// restyle the page.
//
// Two ways in, chosen by the service worker's start message:
//
// - No pin (the icon, Alt+Shift+Z): the composer opens at once, with the whole
//   page as the context. Its "Drop a pin" button switches to the crosshair.
// - Pin (Alt+Shift+X): arm → the page gets a crosshair and a banner → one click
//   drops the pin and opens the composer. Enter while armed skips the pin.
//
// Either way, Send is optimistic: the payload is captured, the composer and pin
// clear at once, and a small card in the corner stands for the message while
// the service worker — the only part that talks to Zimmer — sends it. The human
// can open the composer again and write the next one straight away. Each card
// ends as a link to the new session, or, when the send failed, as the error
// with the message's text, a Retry and a Copy: a failed send is never silent.
// Esc backs out of any step and leaves the cards alone.
//
// The composer has two modes, switched in its header. Quick Router is all of
// the above. Interactive hands the same payload to the service worker instead,
// which opens the side panel: the conversation, and everything after the first
// message, happens there (sidepanel.js).
//
// Idempotent under re-injection: starting twice starts once.
(() => {
  if (window.__zimmerQuickRouter) {
    return;
  }

  const START_MESSAGE = "zimmer-quick-router:start";
  const SUBMIT_PORT = "zimmer-quick-router:submit";
  const INTERACTIVE_START_MESSAGE = "zimmer-interactive:start";
  const MODE_KEY = "composerMode";
  const QUICK = "quick";
  const INTERACTIVE = "interactive";
  const HOST_ID = "zimmer-quick-router-host";

  // How much of the page travels with the message, after the DOM is reduced
  // to markdown. The same cap as the in-app bubble; Zimmer cuts again at
  // 50,000. The pin's own fields have their own, separate caps below, so a
  // long page never truncates away the thing that was pinned.
  const PAGE_CONTEXT_MAX = 20000;
  const PIN_TEXT_MAX = 1000;
  const PIN_EXCERPT_MAX = 4000;
  const PIN_SELECTOR_MAX = 500;

  // ---- Markdown, ported from app/javascript/controllers/chat_bubble_controller.js ----

  function tableToMarkdown(table) {
    const rows = [];
    let separatorAdded = false;
    for (const row of table.querySelectorAll("tr")) {
      const cells = Array.from(row.querySelectorAll("th, td")).map((c) => inline(c));
      rows.push(`| ${cells.join(" | ")} |`);
      if (row.querySelector("th") && !separatorAdded) {
        rows.push(`| ${cells.map(() => "---").join(" | ")} |`);
        separatorAdded = true;
      }
    }
    return rows.join("\n");
  }

  // Elements that never contribute: machinery, our own UI, and form contents,
  // which are the human's and not the page's.
  const SKIPPED_TAGS = new Set(["script", "style", "link", "svg", "noscript", "template", "iframe", "textarea", "input", "select", "option"]);

  // Walked on the live DOM rather than a clone so that visibility can be
  // asked: an element hidden by CSS — display:none, off-screen, one pixel
  // tall — is text a reader of the page never saw, and text a page could use
  // to carry a payload the human did not. `checkVisibility` answers that on a
  // live element; on a clone it would answer "hidden" for everything.
  function skippedElement(node) {
    if (node.id === HOST_ID) return true;
    if (SKIPPED_TAGS.has(node.tagName.toLowerCase())) return true;
    if (node.hidden || node.getAttribute("aria-hidden") === "true") return true;
    if (!node.isConnected || typeof node.checkVisibility !== "function") return false;
    // display:none, visibility:hidden, opacity:0, content-visibility:hidden.
    if (!node.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return true;
    return renderedOutOfSight(node);
  }

  // Rendered, but where no reader sees it: positioned entirely above or left
  // of the page, or clipped to a pixel (the screen-reader-only pattern). Only
  // positioned or clipped boxes qualify, so an ordinary zero-height container
  // whose children overflow it visibly is still walked.
  function renderedOutOfSight(node) {
    const style = getComputedStyle(node);
    const rect = node.getBoundingClientRect();
    const positioned = style.position === "absolute" || style.position === "fixed";
    if (positioned && (rect.right + window.scrollX <= 0 || rect.bottom + window.scrollY <= 0)) return true;
    const clipped = style.overflow === "hidden" || style.overflow === "clip" || style.clip !== "auto" || style.clipPath !== "none";
    return clipped && (rect.width <= 1 || rect.height <= 1);
  }

  // `textContent` includes text from skipped descendants (a hidden span, a
  // <style> inside a <p>); this is the text of what remains.
  function visibleText(node) {
    if (node.nodeType === Node.TEXT_NODE) return node.textContent;
    if (node.nodeType !== Node.ELEMENT_NODE || skippedElement(node)) return "";
    let text = "";
    for (const child of node.childNodes) text += visibleText(child);
    return text;
  }
  const inline = (node) => visibleText(node).replace(/\s+/g, " ").trim();

  function htmlToMarkdown(element, maxLength) {
    const lines = [];
    let currentLength = 0;
    const push = (line) => {
      lines.push(line);
      currentLength += line.length + 1;
    };

    const walk = (node) => {
      if (currentLength > maxLength) return;

      if (node.nodeType === Node.TEXT_NODE) {
        const text = node.textContent.trim();
        if (text) push(text);
        return;
      }
      if (node.nodeType !== Node.ELEMENT_NODE || skippedElement(node)) return;

      const tag = node.tagName.toLowerCase();
      switch (tag) {
        case "h1":
        case "h2":
        case "h3":
        case "h4":
        case "h5":
        case "h6":
          push(`\n${"#".repeat(parseInt(tag[1], 10))} ${inline(node)}`);
          return;
        case "p":
          push(`\n${inline(node)}`);
          return;
        case "a": {
          const href = node.getAttribute("href");
          const text = inline(node);
          if (href && text) push(`[${text}](${href})`);
          else if (text) push(text);
          return;
        }
        case "li":
          push(`- ${inline(node)}`);
          return;
        case "strong":
        case "b":
          push(`**${inline(node)}**`);
          return;
        case "em":
        case "i":
          push(`*${inline(node)}*`);
          return;
        case "code":
          push(`\`${inline(node)}\``);
          return;
        case "pre":
          push(`\n\`\`\`\n${visibleText(node).trim()}\n\`\`\``);
          return;
        case "br":
          push("");
          return;
        case "hr":
          push("\n---");
          return;
        case "img":
          push(`[${node.getAttribute("alt") || "image"}]`);
          return;
        case "table":
          push(`\n${tableToMarkdown(node)}`);
          return;
        default:
          for (const child of node.childNodes) walk(child);
      }
    };

    walk(element);

    let result = lines.join("\n").replace(/\n{3,}/g, "\n\n").trim();
    if (result.length > maxLength) {
      result = `${result.substring(0, maxLength)}\n\n[...truncated]`;
    }
    return result;
  }

  function capturePageContext() {
    return htmlToMarkdown(document.body || document.documentElement, PAGE_CONTEXT_MAX);
  }

  // ---- The pin: the element under the click, described three ways ----

  // A selector that will find this element again in an unchanged page, and
  // reads as a path a human can follow in a changed one. Anchors on the
  // nearest id, since ids survive reflows and re-renders better than depth.
  function selectorFor(element) {
    const parts = [];
    let node = element;
    while (node && node.nodeType === Node.ELEMENT_NODE && node !== document.body && parts.length < 12) {
      const tag = node.tagName.toLowerCase();
      if (node.id && !/^\d/.test(node.id)) {
        parts.unshift(`#${CSS.escape(node.id)}`);
        break;
      }
      let part = tag;
      const parent = node.parentElement;
      if (parent) {
        const siblings = Array.from(parent.children).filter((c) => c.tagName === node.tagName);
        if (siblings.length > 1) part += `:nth-of-type(${siblings.indexOf(node) + 1})`;
      }
      parts.unshift(part);
      node = parent;
    }
    return parts.join(" > ").slice(0, PIN_SELECTOR_MAX);
  }

  // What a form field is, never what is typed in it: a pinned password box
  // must not send the password. Its label, placeholder or accessible name is
  // how the agent tells one field from another.
  function fieldDescription(element) {
    const label = element.labels?.[0]?.textContent || element.getAttribute("aria-label") || element.placeholder || element.name || "";
    return `${element.type || element.tagName.toLowerCase()} field${label ? ` "${label.trim()}"` : ""}`;
  }

  function ownText(element) {
    if (element instanceof HTMLInputElement || element instanceof HTMLTextAreaElement || element instanceof HTMLSelectElement) {
      return fieldDescription(element);
    }
    if (element instanceof HTMLImageElement) return element.alt || element.src || "";
    return inline(element);
  }

  // The smallest ancestor with enough text around the pin to read in isolation
  // — a comment, a list item, a table row, a paragraph with its neighbours.
  function excerptFor(element) {
    let node = element;
    let hops = 0;
    while (node && node !== document.body && hops < 6) {
      if (inline(node).length >= 120) break;
      node = node.parentElement;
      hops += 1;
    }
    if (!node || node === document.body) node = element;
    return htmlToMarkdown(node, PIN_EXCERPT_MAX);
  }

  function describePin(clientX, clientY, element) {
    return {
      x: Math.round(clientX + window.scrollX),
      y: Math.round(clientY + window.scrollY),
      viewport_width: window.innerWidth,
      viewport_height: window.innerHeight,
      selector: selectorFor(element),
      tag: element.tagName.toLowerCase(),
      text: ownText(element).slice(0, PIN_TEXT_MAX),
      excerpt: excerptFor(element)
    };
  }

  // ---- UI ----

  const STYLES = `
    :host { all: initial; }
    * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; }
    .overlay { position: fixed; inset: 0; z-index: 2147483646; cursor: crosshair; background: rgba(79, 70, 229, 0.04); }
    .banner { position: fixed; top: 16px; left: 50%; transform: translateX(-50%); z-index: 2147483647;
      background: #1f2937; color: #f9fafb; font-size: 13px; line-height: 1.4; padding: 8px 14px; border-radius: 9999px;
      box-shadow: 0 8px 24px rgba(0,0,0,0.25); white-space: nowrap; pointer-events: none; max-width: calc(100vw - 32px); overflow: hidden; text-overflow: ellipsis; }
    .banner kbd { font-family: inherit; background: #374151; padding: 1px 6px; border-radius: 4px; font-size: 12px; }
    .pin { position: absolute; width: 22px; height: 22px; margin: -11px 0 0 -11px; border-radius: 9999px 9999px 9999px 0;
      transform: rotate(-45deg); background: #4f46e5; border: 3px solid #fff; box-shadow: 0 2px 8px rgba(0,0,0,0.35); z-index: 2147483647; pointer-events: none; }
    .dock { position: fixed; right: 16px; bottom: 16px; width: 380px; max-width: calc(100vw - 32px); z-index: 2147483647;
      display: flex; flex-direction: column; gap: 8px; pointer-events: none; }
    .dock > * { pointer-events: auto; }
    .tray { display: flex; flex-direction: column; gap: 8px; max-height: 50vh; overflow-y: auto; padding: 16px; margin: -16px; pointer-events: none; }
    .tray > * { pointer-events: auto; }
    .tray:empty { display: none; }
    .composer { background: #fff; color: #111827; border: 1px solid #e5e7eb; border-radius: 12px; box-shadow: 0 16px 48px rgba(0,0,0,0.25); overflow: hidden; }
    .composer header { display: flex; align-items: center; justify-content: space-between; padding: 10px 14px; background: #4f46e5; color: #fff; font-size: 14px; font-weight: 600; }
    .composer header button { all: unset; cursor: pointer; font-size: 18px; line-height: 1; padding: 2px 6px; border-radius: 6px; }
    .composer header button:hover { background: rgba(255,255,255,0.15); }
    .composer header .modes { display: flex; gap: 2px; background: rgba(0,0,0,0.18); border-radius: 8px; padding: 2px; }
    .composer header .modes button { font-size: 12px; font-weight: 600; line-height: 1.3; padding: 4px 10px; border-radius: 6px; color: rgba(255,255,255,0.8); }
    .composer header .modes button[aria-pressed="true"] { background: #fff; color: #4338ca; }
    .anchor { font-size: 12px; color: #4b5563; padding: 8px 14px; background: #f9fafb; border-bottom: 1px solid #e5e7eb; display: flex; gap: 8px; align-items: baseline; }
    .anchor .tag { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; color: #4f46e5; flex: none; }
    .anchor .text { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .anchor button { all: unset; cursor: pointer; color: #4f46e5; font-size: 12px; flex: none; }
    .anchor button:hover { text-decoration: underline; }
    textarea { display: block; width: 100%; min-height: 96px; max-height: 40vh; resize: vertical; border: 0; outline: 0; padding: 12px 14px; font-size: 14px; line-height: 1.5; color: #111827; background: #fff; }
    textarea::placeholder { color: #9ca3af; }
    .actions { display: flex; align-items: center; justify-content: space-between; gap: 8px; padding: 10px 14px; border-top: 1px solid #e5e7eb; font-size: 12px; color: #6b7280; }
    .actions .hint { flex: 1; min-width: 0; }
    .send { all: unset; cursor: pointer; background: #4f46e5; color: #fff; font-size: 13px; font-weight: 600; padding: 7px 14px; border-radius: 8px; }
    .send:hover { background: #4338ca; }
    .send[disabled] { opacity: 0.6; cursor: default; }
    .item { font-size: 13px; line-height: 1.4; padding: 10px 14px; border-radius: 10px; box-shadow: 0 4px 10px rgba(0,0,0,0.22);
      display: flex; gap: 10px; align-items: center; flex: none; }
    .item button { all: unset; cursor: pointer; }
    .item .close { font-size: 16px; line-height: 1; padding: 0 4px; flex: none; }
    .pending { background: #1f2937; color: #f9fafb; }
    .pending .label { flex: none; }
    .pending .snippet { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; color: #9ca3af; }
    .spinner { width: 14px; height: 14px; flex: none; border-radius: 9999px; border: 2px solid rgba(255,255,255,0.25); border-top-color: #fff;
      animation: zimmer-spin 0.8s linear infinite; }
    @keyframes zimmer-spin { to { transform: rotate(360deg); } }
    .toast { background: #065f46; color: #ecfdf5; }
    .toast a { color: #fff; font-weight: 600; }
    .toast .label { flex: 1; }
    .failed { background: #fef2f2; color: #7f1d1d; border: 1px solid #fecaca; flex-direction: column; align-items: stretch; gap: 8px; }
    .failed .top { display: flex; gap: 10px; align-items: flex-start; }
    .failed .error { flex: 1; min-width: 0; font-size: 12px; overflow-wrap: anywhere; }
    .failed .error a { color: #991b1b; font-weight: 600; }
    .failed .origin { font-size: 11px; color: #991b1b; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .failed .message { background: #fff; color: #111827; border: 1px solid #fecaca; border-radius: 6px; padding: 6px 8px; font-size: 13px;
      white-space: pre-wrap; overflow-wrap: anywhere; max-height: 120px; overflow-y: auto; user-select: text; cursor: text; }
    .failed .buttons { display: flex; gap: 8px; justify-content: flex-end; }
    .failed .buttons button { font-size: 12px; font-weight: 600; padding: 5px 10px; border-radius: 6px; border: 1px solid #fecaca; color: #991b1b; background: #fff; }
    .failed .buttons button.retry { background: #4f46e5; border-color: #4f46e5; color: #fff; }
    @media (max-width: 480px) { .dock { right: 8px; left: 8px; bottom: 8px; width: auto; max-width: none; } }
  `;

  // `tray` holds one card per message sent from this page: in flight, sent, or
  // failed. It outlives the composer, so a send never holds the composer up.
  const state = { host: null, root: null, dock: null, tray: null, overlay: null, banner: null, pinEl: null, composer: null, pin: null, draft: "", mode: QUICK };

  // The mode last chosen, on any page. Until it is read the composer opens as
  // the Quick Router, which is also what an unreadable store leaves it as.
  chrome.storage.local.get(MODE_KEY).then((stored) => {
    if (stored[MODE_KEY] === INTERACTIVE) setMode(INTERACTIVE, { remember: false });
  }).catch(() => {});

  // Chrome closes a page's extension ports when it goes into the back/forward
  // cache, and the worker then treats the page as gone. A send whose port
  // closed while the page was away has an answer the page will never get.
  let leftPage = false;
  window.addEventListener("pagehide", () => { leftPage = true; });

  function mount() {
    if (state.host) return;
    const host = document.createElement("div");
    host.id = HOST_ID;
    host.style.cssText = "position:absolute;top:0;left:0;width:0;height:0;overflow:visible;z-index:2147483647;";
    const root = host.attachShadow({ mode: "open" });
    const style = document.createElement("style");
    style.textContent = STYLES;
    const dock = el("div", "dock");
    const tray = el("div", "tray");
    dock.append(tray);
    root.append(style, dock);
    document.documentElement.appendChild(host);
    Object.assign(state, { host, root, dock, tray });
    document.addEventListener("keydown", onKeydown, true);
  }

  function unmount() {
    document.removeEventListener("keydown", onKeydown, true);
    state.host?.remove();
    Object.assign(state, { host: null, root: null, dock: null, tray: null, overlay: null, banner: null, pinEl: null, composer: null, pin: null });
  }

  // The host goes once nothing is showing: no crosshair, no composer, and no
  // card. A card's own timer or close button ends only that card, so it never
  // tears down a composer opened in the meantime.
  function unmountIfIdle() {
    if (state.overlay || state.composer || state.tray?.childElementCount) return;
    unmount();
  }

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  }

  // Only an http(s) URL goes into an href.
  function isWebUrl(value) {
    try {
      const url = new URL(value);
      return url.protocol === "https:" || url.protocol === "http:";
    } catch {
      return false;
    }
  }

  function arm() {
    mount();
    if (state.overlay) return;

    state.overlay = el("div", "overlay");
    state.banner = el("div", "banner");
    state.banner.innerHTML = "Click where your feedback applies &nbsp;·&nbsp; <kbd>Enter</kbd> skips the pin &nbsp;·&nbsp; <kbd>Esc</kbd> cancels";
    state.overlay.addEventListener("click", onOverlayClick);
    state.root.append(state.overlay, state.banner);
  }

  function disarm() {
    state.overlay?.remove();
    state.banner?.remove();
    state.overlay = null;
    state.banner = null;
  }

  function onOverlayClick(event) {
    event.preventDefault();
    event.stopPropagation();
    const { clientX, clientY } = event;

    // Sample the page under the click, not our own overlay.
    state.host.style.display = "none";
    const target = document.elementFromPoint(clientX, clientY) || document.body;
    state.host.style.display = "";

    state.pin = describePin(clientX, clientY, target);
    disarm();
    dropPin(state.pin.x, state.pin.y);
    openComposer();
  }

  function dropPin(pageX, pageY) {
    state.pinEl?.remove();
    state.pinEl = el("div", "pin");
    state.pinEl.style.left = `${pageX}px`;
    state.pinEl.style.top = `${pageY}px`;
    state.root.appendChild(state.pinEl);
  }

  function openComposer() {
    state.composer?.remove();
    const composer = el("div", "composer");

    const header = el("header");
    const modes = el("div", "modes");
    modes.setAttribute("role", "group");
    modes.setAttribute("aria-label", "Mode");
    for (const [mode, label, title] of [
      [QUICK, "Quick Router", "Send it and carry on: a session picks it up, and a card links to it."],
      [INTERACTIVE, "Interactive", "Talk to the session in the side panel. It can use this page's WebMCP tools."]
    ]) {
      const button = el("button", null, label);
      button.dataset.mode = mode;
      button.title = title;
      button.addEventListener("click", () => setMode(mode));
      modes.append(button);
    }
    header.append(modes);
    const close = el("button", null, "×");
    close.title = "Cancel (Esc)";
    close.addEventListener("click", cancel);
    header.append(close);
    composer.append(header);

    const anchor = el("div", "anchor");
    if (state.pin) {
      anchor.append(el("span", "tag", `<${state.pin.tag}>`));
      anchor.append(el("span", "text", state.pin.text || "(no text)"));
      const move = el("button", null, "Move pin");
      move.addEventListener("click", repin);
      anchor.append(move);
    } else {
      anchor.append(el("span", "text", "No pin — the whole page is the context."));
      const addPin = el("button", null, "Drop a pin");
      addPin.addEventListener("click", repin);
      anchor.append(addPin);
    }
    composer.append(anchor);

    const textarea = el("textarea");
    textarea.value = state.draft;
    textarea.addEventListener("input", () => { state.draft = textarea.value; });
    textarea.addEventListener("keydown", (event) => {
      if ((event.metaKey || event.ctrlKey) && event.key === "Enter") {
        event.preventDefault();
        send();
      }
    });
    composer.append(textarea);

    const actions = el("div", "actions");
    actions.append(el("span", "hint", `${navigator.platform.startsWith("Mac") ? "⌘" : "Ctrl"}+Enter to send`));
    const sendButton = el("button", "send", "Send to Zimmer");
    sendButton.addEventListener("click", send);
    actions.append(sendButton);
    composer.append(actions);

    // Keystrokes stay in the composer. Past the shadow root they are retargeted
    // to the host element, which a page's single-key shortcuts do not take for a
    // text field: on GitHub, every `s` typed here focused its search instead.
    // Listeners on the composer's own elements run first, and Esc and Enter
    // still reach `onKeydown`, which listens in the capture phase.
    for (const type of ["keydown", "keypress", "keyup"]) {
      composer.addEventListener(type, (event) => event.stopPropagation());
    }

    state.dock.appendChild(composer);
    state.composer = composer;
    showMode();
    textarea.focus();
  }

  function setMode(mode, { remember = true } = {}) {
    state.mode = mode === INTERACTIVE ? INTERACTIVE : QUICK;
    if (remember) chrome.storage.local.set({ [MODE_KEY]: state.mode }).catch(() => {});
    showMode();
  }

  // What the open composer says about the mode it is in. The Quick Router's
  // wording is what it was before there were two.
  function showMode() {
    const composer = state.composer;
    if (!composer) return;
    const interactive = state.mode === INTERACTIVE;
    for (const button of composer.querySelectorAll(".modes button")) {
      button.setAttribute("aria-pressed", String(button.dataset.mode === state.mode));
    }
    composer.querySelector(".send").textContent = interactive ? "Start conversation" : "Send to Zimmer";
    const subject = state.pin ? "the page and the pin" : "the page";
    composer.querySelector("textarea").placeholder = interactive
      ? `What do you want to do here? The conversation opens in the side panel, with ${subject}, and the session can use this page's WebMCP tools.`
      : `What did you notice? An agent session picks this up with ${subject}.`;
  }

  // From the composer back to the crosshair. The draft lives in `state.draft`,
  // so it comes back with the composer the pin opens.
  function repin() {
    state.composer?.remove();
    state.composer = null;
    state.pinEl?.remove();
    state.pinEl = null;
    state.pin = null;
    arm();
  }

  // Send, optimistically. Everything the message needs is captured now — the
  // words, the page as it is at this moment, the pin — and then the composer
  // and the pin clear, so the next message can be started while this one is in
  // flight. The card that replaces the composer is this message's only record
  // until Zimmer answers, so it stays until it has said how the send ended.
  function send() {
    const textarea = state.composer?.querySelector("textarea");
    const prompt = (textarea?.value || "").trim();
    if (!prompt) {
      textarea?.focus();
      return;
    }

    const payload = {
      prompt,
      page_url: location.href,
      page_title: document.title,
      page_context: capturePageContext(),
      pin: state.pin
    };

    state.draft = "";
    state.composer.remove();
    state.composer = null;
    state.pinEl?.remove();
    state.pinEl = null;
    state.pin = null;

    if (state.mode === INTERACTIVE) {
      startInteractive(payload);
    } else {
      submit(addItem(payload));
    }
  }

  // Interactive mode's send. Called straight from the click or the keystroke,
  // with nothing awaited first: the worker opens the side panel on this
  // message, and Chrome lets it only while the gesture is still live. The
  // panel takes it from there. If it could not be opened, the message becomes
  // a failed card, so the words are not lost.
  function startInteractive(payload) {
    const failed = (error) => renderFailed(addItem(payload), { error, retry: false });
    try {
      chrome.runtime.sendMessage({ type: INTERACTIVE_START_MESSAGE, payload })
        .then((result) => {
          if (result?.ok) {
            unmountIfIdle();
          } else {
            failed(result?.error || "The conversation panel could not be opened.");
          }
        })
        .catch((error) => failed(`The extension could not start the conversation (${error?.message || error}). Reload the page and try again.`));
    } catch (error) {
      failed(`The extension could not start the conversation (${error?.message || error}). Reload the page and try again.`);
    }
  }

  function addItem(payload) {
    mount();
    const node = el("div", "item");
    state.tray.appendChild(node);
    return { payload, node, timer: null };
  }

  function removeItem(item) {
    clearTimeout(item.timer);
    item.node.remove();
    unmountIfIdle();
  }

  // One port per send. The worker answers on it once, and keeps the request
  // going if this page goes away first. A port that closes before an answer
  // means the extension itself stopped — reloaded or updated mid-send — so
  // whether the message arrived is unknown, and the card says so.
  function submit(item) {
    renderPending(item);
    let settled = false;
    let port = null;
    const settle = (result) => {
      if (settled) return;
      settled = true;
      try {
        port?.disconnect();
      } catch {
        // Already closed.
      }
      if (result?.ok) {
        renderSent(item, result.sessionUrl);
      } else {
        renderFailed(item, result || {});
      }
    };
    try {
      port = chrome.runtime.connect({ name: SUBMIT_PORT });
      port.onMessage.addListener(settle);
      port.onDisconnect.addListener(() => settle(leftPage
        ? {
            ok: false,
            retry: false,
            error: "You left the page before Zimmer answered. If it was sent, the session is in Zimmer; if not, the extension shows it again the next time you open it on this site."
          }
        : {
            ok: false,
            error: "The extension stopped before Zimmer answered, so this may or may not have arrived. Check Zimmer before you retry."
          }));
      port.postMessage({ payload: item.payload });
    } catch (error) {
      settle({ ok: false, error: `The extension could not send this (${error?.message || error}). Reload the page and try again.` });
    }
  }

  function renderPending(item) {
    clearTimeout(item.timer);
    item.node.className = "item pending";
    item.node.replaceChildren(el("span", "spinner"), el("span", "label", "Sending…"), el("span", "snippet", item.payload.prompt));
  }

  // Sent. A link to the session, gone on its own in a few seconds — the point
  // of the whole thing is not having to go anywhere.
  function renderSent(item, sessionUrl) {
    item.node.className = "item toast";
    item.node.replaceChildren(el("span", "label", "Sent to Zimmer."));
    if (isWebUrl(sessionUrl)) {
      const link = el("a", null, "Open session ↗");
      link.href = sessionUrl;
      link.target = "_blank";
      link.rel = "noopener";
      item.node.append(link);
    }
    const dismiss = el("button", "close", "×");
    dismiss.title = "Dismiss";
    dismiss.addEventListener("click", () => removeItem(item));
    item.node.append(dismiss);
    item.timer = setTimeout(() => removeItem(item), 8000);
  }

  // Not sent. The card keeps the reason, the words, and a way to send them
  // again, until the human dismisses it — it has no timer. Retry resends the
  // payload as captured, page and pin included. Copy is for when the fix is
  // not a resend. `signInUrl`, when the access proxy's sign-in is the fix: a
  // link that opens it in a new tab, so the human does not have to copy a URL
  // out of the text.
  // `retry: false` when a retry could duplicate a send that is still being
  // answered elsewhere; Copy stays.
  function renderFailed(item, { error, signInUrl, retry = true }) {
    clearTimeout(item.timer);
    item.node.className = "item failed";

    const top = el("div", "top");
    const reason = el("div", "error", `Not sent. ${error || "Zimmer did not accept the message."}`);
    if (isWebUrl(signInUrl)) {
      const link = el("a", null, "Sign in ↗");
      link.href = signInUrl;
      link.target = "_blank";
      link.rel = "noopener";
      reason.append(" ", link);
    }
    const dismiss = el("button", "close", "×");
    dismiss.title = "Discard this message";
    dismiss.addEventListener("click", () => removeItem(item));
    top.append(reason, dismiss);
    item.node.replaceChildren(top);

    // Sent from another page — the worker kept it after that page went away.
    if (item.payload.page_url && item.payload.page_url !== location.href) {
      item.node.append(el("div", "origin", `From ${item.payload.page_title || item.payload.page_url}`));
    }

    const message = el("div", "message", item.payload.prompt);
    item.node.append(message);

    const buttons = el("div", "buttons");
    const copy = el("button", "copy", "Copy");
    copy.addEventListener("click", () => copyText(message, copy));
    buttons.append(copy);
    if (retry) {
      const retryButton = el("button", "retry", "Retry");
      retryButton.addEventListener("click", () => submit(item));
      buttons.append(retryButton);
    }
    item.node.append(buttons);
  }

  // The clipboard API needs a secure page and focus; where it is refused, the
  // text is selected instead, so ⌘/Ctrl+C is one keystroke away.
  async function copyText(node, button) {
    try {
      await navigator.clipboard.writeText(node.textContent);
      button.textContent = "Copied";
    } catch {
      const range = document.createRange();
      range.selectNodeContents(node);
      const selection = window.getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
      button.textContent = "Selected — copy it";
    }
  }

  // Esc. The draft survives: Esc is also how the page's own dialogs close, and
  // a paragraph of feedback is not something to lose to a reflex. Starting
  // again brings it back; sending clears it.
  // The cards stay: a message in flight is still going, and a failed one is
  // still waiting to be retried or copied.
  function cancel() {
    disarm();
    state.composer?.remove();
    state.composer = null;
    state.pinEl?.remove();
    state.pinEl = null;
    state.pin = null;
    unmountIfIdle();
  }

  // Only while there is a crosshair or a composer to back out of. With only
  // cards showing, Esc and Enter belong to the page.
  function onKeydown(event) {
    if (!state.overlay && !state.composer) return;
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      cancel();
      return;
    }
    // Enter on a card's own button presses that button.
    if (event.key === "Enter" && state.overlay && !state.composer && !event.composedPath().includes(state.tray)) {
      event.preventDefault();
      event.stopPropagation();
      state.pin = null;
      disarm();
      openComposer();
    }
  }

  // Straight to the composer, no pin. An open composer is refocused rather than
  // rebuilt, so a pin already dropped stays; a crosshair already up is skipped
  // the way Enter skips it.
  function startComposer() {
    mount();
    if (state.composer) {
      state.composer.querySelector("textarea")?.focus();
      return;
    }
    state.pin = null;
    disarm();
    openComposer();
  }

  // The crosshair. With the composer open, this is the composer's own pin
  // button.
  function startPin() {
    if (state.composer) {
      repin();
      return;
    }
    arm();
  }

  chrome.runtime.onMessage.addListener((message) => {
    if (message?.type !== START_MESSAGE) return;
    if (message.pin) {
      startPin();
    } else {
      startComposer();
    }
    // Sends that failed after the page they were typed on had gone: the worker
    // kept them, and hands them to the next page on the same site the extension
    // opens on.
    for (const failure of message.undelivered || []) {
      renderFailed(addItem(failure.payload), failure);
    }
  });

  window.__zimmerQuickRouter = { version: 1 };
})();
