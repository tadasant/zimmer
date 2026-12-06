// The options page: the Zimmer URL and the key, the one host-permission request
// that lets the extension reach that URL, and when interactive mode asks before
// running a page tool.
// settings.js shares this global scope, so its functions are reached through the
// namespace it publishes rather than re-declared here.
const Settings = globalThis.ZimmerSettings;

const form = document.getElementById("form");
const baseUrlInput = document.getElementById("baseUrl");
const apiKeyInput = document.getElementById("apiKey");
const keysLink = document.getElementById("keysLink");
const status = document.getElementById("status");
const reveal = document.getElementById("reveal");
const confirmSelect = document.getElementById("confirm");

// Read by the side panel, which also hears it change (sidepanel.js).
const CONFIRM_KEY = "confirmPageCalls";
chrome.storage.local.get(CONFIRM_KEY).then((stored) => { confirmSelect.value = stored[CONFIRM_KEY] || "writes"; });
confirmSelect.addEventListener("change", () => chrome.storage.local.set({ [CONFIRM_KEY]: confirmSelect.value }));

function setStatus(text, ok) {
  status.textContent = text;
  status.className = `status ${ok ? "ok" : "bad"}`;
}

// On the web UI, which can be a different host from the send URL: an API-only
// host answers /settings/api_keys with a 404.
async function pointKeysLinkAt(baseUrl) {
  keysLink.href = baseUrl ? `${await Settings.webUiUrlFor(baseUrl)}/settings/api_keys` : "#";
}

async function describeCurrent() {
  const { baseUrl, apiKey } = await Settings.loadSettings();
  baseUrlInput.value = baseUrl;
  apiKeyInput.value = apiKey;
  pointKeysLinkAt(baseUrl);
  if (!baseUrl || !apiKey) {
    setStatus("Not configured yet.", false);
    return;
  }
  const granted = await chrome.permissions.contains({ origins: [Settings.originPattern(baseUrl)] });
  setStatus(granted ? `Configured for ${baseUrl}.` : `Saved, but Chrome has not granted access to ${baseUrl} — save again.`, granted);
}

baseUrlInput.addEventListener("input", () => pointKeysLinkAt(Settings.normalizeBaseUrl(baseUrlInput.value)));

reveal.addEventListener("click", () => {
  const showing = apiKeyInput.type === "text";
  apiKeyInput.type = showing ? "password" : "text";
  reveal.textContent = showing ? "Show key" : "Hide key";
});

form.addEventListener("submit", async (event) => {
  event.preventDefault();

  const baseUrl = Settings.normalizeBaseUrl(baseUrlInput.value);
  const apiKey = apiKeyInput.value.trim();
  if (!baseUrl) {
    setStatus("That is not an http(s) URL.", false);
    return;
  }
  if (!apiKey) {
    setStatus("Paste the key.", false);
    return;
  }

  // Must run inside the click's user gesture, so it comes before any other await.
  const granted = await chrome.permissions.request({ origins: [Settings.originPattern(baseUrl)] });
  const previous = (await Settings.loadSettings()).baseUrl;
  await Settings.saveSettings({ baseUrl, apiKey });
  // A changed URL should not leave the extension holding access to the old one.
  if (previous && previous !== baseUrl) {
    await chrome.permissions.remove({ origins: [Settings.originPattern(previous)] }).catch(() => {});
  }
  baseUrlInput.value = baseUrl;
  pointKeysLinkAt(baseUrl);
  setStatus(granted ? `Saved. Configured for ${baseUrl}.` : `Saved, but without permission to reach ${baseUrl} the extension cannot send anything.`, granted);
});

describeCurrent();
