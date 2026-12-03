// Extension/background.js
// keeps a native port to mixer open, reports audible tabs & applies its mute/volume commands

const HOST = "com.ggfincke.mixer";
const RETRY_INTERVAL = 5000;

let port = null;
let lastAttempt = 0;

// multipliers applied per tab; session storage survives service worker restarts, not browser restarts
async function storedVolumes() {
  return (await chrome.storage.session.get("volumes")).volumes ?? {};
}

async function storeVolume(tabId, volume) {
  const volumes = await storedVolumes();
  if (volume === 1) delete volumes[tabId];
  else volumes[tabId] = volume;
  await chrome.storage.session.set({ volumes });
}

function host(url) {
  try {
    return new URL(url).hostname;
  } catch {
    return "";
  }
}

// mixer not running makes the relay exit immediately, so attempts are rate limited
function ensureConnected() {
  if (port || Date.now() - lastAttempt < RETRY_INTERVAL) return;
  lastAttempt = Date.now();
  const candidate = chrome.runtime.connectNative(HOST);
  candidate.onMessage.addListener(onCommand);
  candidate.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    if (port === candidate) port = null;
  });
  port = candidate;
  snapshot();
}

// full list every time: audible tabs, plus ones we've muted or adjusted so they don't vanish
async function snapshot() {
  if (!port) return;
  const volumes = await storedVolumes();
  const tabs = await chrome.tabs.query({});
  const listed = tabs.filter(
    (tab) =>
      tab.audible ||
      (tab.mutedInfo?.muted && tab.mutedInfo.extensionId === chrome.runtime.id) ||
      volumes[tab.id] !== undefined,
  );
  try {
    port.postMessage({
      type: "tabs",
      tabs: listed.map((tab) => ({
        id: tab.id,
        title: tab.title ?? "",
        host: host(tab.url),
        favIconUrl: tab.favIconUrl ?? null,
        audible: Boolean(tab.audible),
        muted: Boolean(tab.mutedInfo?.muted),
        volume: volumes[tab.id] ?? 1,
      })),
    });
  } catch {
    port = null;
  }
}

async function applyVolume(tabId, volume, frameIds) {
  try {
    await chrome.scripting.executeScript({
      target: frameIds ? { tabId, frameIds } : { tabId, allFrames: true },
      world: "MAIN",
      func: (value) => window.__mixer?.setVolume(value),
      args: [volume],
    });
  } catch {
    // chrome:// pages & the web store can't be scripted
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
    await storeVolume(message.tabId, message.volume);
    await applyVolume(message.tabId, message.volume);
    snapshot();
  }
}

chrome.tabs.onUpdated.addListener(async (tabId, change) => {
  const relevant = ["audible", "mutedInfo", "title", "url", "favIconUrl"].some((key) => key in change);
  if (!relevant && change.status !== "complete") return;
  ensureConnected();
  snapshot();
});

// page scripts reset on navigation, so re-apply the tab's multiplier to each frame as it finishes loading
chrome.webNavigation.onCompleted.addListener(async ({ tabId, frameId }) => {
  const volume = (await storedVolumes())[tabId];
  if (volume !== undefined) applyVolume(tabId, volume, [frameId]);
});

chrome.tabs.onRemoved.addListener(async (tabId) => {
  await storeVolume(tabId, 1);
  snapshot();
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
