// Extension/background.js
// keeps a native port to mixer open, reports audible tabs & applies its mute/volume commands

// * must match BrowserSetup.hostName in Sources/Mixer/BrowserSetup.swift
const HOST = "com.ggfincke.mixer";
const SNAPSHOT_DELAY_MS = 100;
const RETRY_BASE_MS = 5000;
const RETRY_MAX_MS = 180000;
// a relay that can't reach mixer exits at once, so a port that outlives this was a real connection
const STABLE_CONNECTION_MS = 5000;

let port = null;
let snapshotTimer = null;
// multipliers applied per tab, keyed by tab id; a missing tab is at 1
let volumes = {};
// consecutive failed connections & the earliest time worth trying again
let reconnect = { failures: 0, retryAt: 0 };

// session storage survives service worker restarts, not browser restarts; read once per worker start
const loaded = chrome.storage.session.get(["volumes", "reconnect"]).then(
  (stored) => {
    volumes = stored.volumes ?? volumes;
    reconnect = stored.reconnect ?? reconnect;
  },
  () => {},
);

// * writes are chained so they land in order, each one carrying the state as of when it runs
let lastWrite = Promise.resolve();
function persist() {
  lastWrite = lastWrite.then(() => chrome.storage.session.set({ volumes, reconnect })).catch(() => {});
}

// ! call only after `loaded` resolves, or the stored map replaces this change
function setStoredVolume(tabId, volume) {
  if (volume === 1) delete volumes[tabId];
  else volumes[tabId] = volume;
  persist();
}

function host(url) {
  try {
    return new URL(url).hostname;
  } catch {
    return "";
  }
}

// mixer not running makes the relay exit immediately, so each failure doubles the wait up to the max
function scheduleRetry(lifetime) {
  const failures = lifetime < STABLE_CONNECTION_MS ? reconnect.failures + 1 : 0;
  reconnect = { failures, retryAt: Date.now() + Math.min(RETRY_BASE_MS * 2 ** failures, RETRY_MAX_MS) };
  persist();
}

async function ensureConnected() {
  await loaded;
  if (port || Date.now() < reconnect.retryAt) return;
  const openedAt = Date.now();
  const candidate = chrome.runtime.connectNative(HOST);
  candidate.onMessage.addListener(onCommand);
  candidate.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    if (port === candidate) port = null;
    scheduleRetry(Date.now() - openedAt);
  });
  port = candidate;
  scheduleSnapshot();
}

// bursts of tab events & volume commands collapse into one snapshot, sent after the delay
// so it carries the final state
function scheduleSnapshot() {
  if (snapshotTimer !== null) return;
  snapshotTimer = setTimeout(() => {
    snapshotTimer = null;
    sendSnapshot();
  }, SNAPSHOT_DELAY_MS);
}

// full list every time: audible tabs, plus ones we've muted or adjusted so they don't vanish
async function sendSnapshot() {
  await loaded;
  if (!port) return;
  const tabs = await chrome.tabs.query({});
  const listed = tabs.filter(
    (tab) =>
      tab.audible ||
      (tab.mutedInfo?.muted && tab.mutedInfo.extensionId === chrome.runtime.id) ||
      volumes[tab.id] !== undefined,
  );
  try {
    port?.postMessage({
      type: "tabs",
      tabs: listed.map((tab) => ({
        id: tab.id,
        title: tab.title ?? "",
        host: host(tab.url),
        favIconUrl: tab.favIconUrl ?? null,
        muted: Boolean(tab.mutedInfo?.muted),
        volume: volumes[tab.id] ?? 1,
        incognito: tab.incognito,
      })),
    });
  } catch {
    port = null;
  }
}

// pushes the tab's current multiplier into one frame, or every frame when frameId is omitted
async function applyVolume(tabId, frameId) {
  try {
    await chrome.scripting.executeScript({
      target: frameId === undefined ? { tabId, allFrames: true } : { tabId, frameIds: [frameId] },
      world: "MAIN",
      injectImmediately: true,
      // a frame that just committed may not have run inject.js yet, so the value is left
      // where inject.js looks for it on startup
      func: (value) => {
        if (window.__mixer) window.__mixer.setVolume(value);
        else Object.defineProperty(window, "__mixerPending", { value, configurable: true });
      },
      args: [volumes[tabId] ?? 1],
    });
  } catch {
    // chrome:// pages & the web store can't be scripted, & the frame may be gone already
  }
}

async function onCommand(message) {
  if (message.type === "mute") {
    try {
      await chrome.tabs.update(message.tabId, { muted: Boolean(message.muted) });
    } catch {
      // tab already closed
    }
  } else if (message.type === "volume") {
    await loaded;
    setStoredVolume(message.tabId, message.volume);
    applyVolume(message.tabId);
    scheduleSnapshot();
  }
}

chrome.tabs.onUpdated.addListener((tabId, change) => {
  const relevant = ["audible", "mutedInfo", "title", "url", "favIconUrl"].some((key) => key in change);
  if (!relevant && change.status !== "complete") return;
  ensureConnected();
  scheduleSnapshot();
});

// page scripts reset on navigation, so re-apply the tab's multiplier to each frame as soon as
// its new document commits, before early autoplay can start at full volume
chrome.webNavigation.onCommitted.addListener(async ({ tabId, frameId }) => {
  await loaded;
  if (volumes[tabId] !== undefined) applyVolume(tabId, frameId);
});

chrome.tabs.onRemoved.addListener(async (tabId) => {
  await loaded;
  setStoredVolume(tabId, 1);
  scheduleSnapshot();
});

// a prerendered or restored tab takes over under a new id; its multiplier follows it
chrome.tabs.onReplaced.addListener(async (addedTabId, removedTabId) => {
  await loaded;
  const volume = volumes[removedTabId];
  if (volume !== undefined) {
    setStoredVolume(removedTabId, 1);
    setStoredVolume(addedTabId, volume);
    applyVolume(addedTabId);
  }
  scheduleSnapshot();
});

// pages open before the extension loaded never got inject.js
chrome.runtime.onInstalled.addListener(async () => {
  for (const tab of await chrome.tabs.query({})) {
    try {
      await chrome.scripting.executeScript({ target: { tabId: tab.id, allFrames: true }, world: "MAIN", files: ["inject.js"] });
    } catch {
      // unscriptable page
    }
  }
});

chrome.alarms.create("reconnect", { periodInMinutes: 0.5 });
chrome.alarms.onAlarm.addListener(() => ensureConnected());
ensureConnected();
