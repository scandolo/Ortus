import { NATIVE_HOST } from './config.js';
import { effectiveRules, matchingRule, networkRules, fixedWarningURL } from './core.js';

let port;
let connecting = false;
let policy = null;
let updateQueue = Promise.resolve();
let retryTimer;
// Ortus hears from this extension and it's allowed in incognito, so Ortus won't close the browser.
let fixed = false;
const blockedPage = chrome.runtime.getURL('blocked.html');

async function protectOpenTabs(rules) {
  for (const tab of await chrome.tabs.query({})) {
    const url = tab.pendingUrl || tab.url;
    if (tab.id !== undefined && url && matchingRule(url, rules)) {
      await chrome.tabs.update(tab.id, { url: blockedPage + '#url=' + encodeURIComponent(url) }).catch(() => {});
    }
  }
}

// The countdown page Ortus opened is stale once Ortus hears from this extension: it switches to
// saying so. Tabs still loading have their address in pendingUrl.
async function markWarningTabsFixed(tabs) {
  for (const tab of tabs || await chrome.tabs.query({})) {
    const url = fixedWarningURL(tab.pendingUrl || tab.url);
    if (tab.id !== undefined && url) await chrome.tabs.update(tab.id, { url }).catch(() => {});
  }
}

// Chrome keeps running the background code it loaded, even after Ortus updates this folder,
// so fixed rules never reach the browser until it restarts. Reload once the files change.
async function reloadIfUpdated() {
  const files = ['manifest.json', 'background.js', 'core.js', 'config.js'];
  const code = (await Promise.all(files.map(file => fetch(file, { cache: 'no-store' }).then(response => response.text())))).join('\n');
  // Session storage starts empty on every load, so the first copy is the code that's running.
  const { loadedCode } = await chrome.storage.session.get('loadedCode');
  if (!loadedCode) await chrome.storage.session.set({ loadedCode: code });
  else if (loadedCode !== code) chrome.runtime.reload();
}

function apply(nextPolicy, connected, error = null) {
  // Serialize rule replacement, storage, and tab redirects. Rapid start/end messages
  // must never leave a stale start applied after a newer stop.
  updateQueue = updateQueue.catch(() => {}).then(async () => {
    policy = nextPolicy;
    const rules = effectiveRules(policy);
    const existing = await chrome.declarativeNetRequest.getSessionRules();
    const next = networkRules(rules, chrome.runtime.getURL(''));
    if (JSON.stringify(existing) !== JSON.stringify(next)) {
      await chrome.declarativeNetRequest.updateSessionRules({ removeRuleIds: existing.map(rule => rule.id), addRules: next });
    }
    await chrome.storage.local.set({ connection: { connected, error, updatedAt: Date.now() } });
    await chrome.storage.session.set({ policy });
    await chrome.alarms.clear('expire');
    if (rules.length) {
      const expires = Math.min(policy.heartbeatExpiresAt, ...rules.map(rule => rule.expiresAt));
      await chrome.alarms.create('expire', { when: Math.max(Date.now() + 50, expires * 1000) });
      await protectOpenTabs(rules);
    }
    await chrome.action.setBadgeText({ text: error ? '!' : rules.length ? String(new Set(rules.map(r => r.domain)).size) : '' });
    // First Light: Persimmon badge with ink text, for both the count and the problem mark.
    await chrome.action.setBadgeBackgroundColor({ color: '#FE701C' });
    await chrome.action.setBadgeTextColor?.({ color: '#1C1C19' })?.catch(() => {});
    port?.postMessage({ type: 'status', state: 'ready' });
  }).catch(async error => {
    // Report enforcement errors instead of claiming that the browser is protected.
    await chrome.storage.local.set({ connection: { connected: false, error: error.message, updatedAt: Date.now() } });
    await chrome.action.setBadgeText({ text: '!' });
    port?.postMessage({ type: 'status', state: 'error' });
  });
  return updateQueue;
}

async function connect() {
  if (port || connecting) return;
  connecting = true;
  clearTimeout(retryTimer);
  try {
    const saved = await chrome.storage.local.get(['clientID', 'browserName']);
    const clientID = saved.clientID || crypto.randomUUID();
    await chrome.storage.local.set({ clientID });
    // Chromium user agents don't reliably identify Arc; the companion popup lets a
    // user label that connection without collecting their profile or account name.
    const browser = saved.browserName || (/Edg\//.test(navigator.userAgent) ? 'Edge' : 'Chrome');
    // Ortus closes the browser during focus if blocked sites stay open in incognito.
    const incognito = await chrome.extension.isAllowedIncognitoAccess();
    const connection = chrome.runtime.connectNative(NATIVE_HOST);
    port = connection;
    connection.onMessage.addListener(message => {
      if (port !== connection) return;
      apply(message, true);
      if (incognito && !fixed) { fixed = true; markWarningTabsFixed().catch(() => {}); }
    });
    connection.onDisconnect.addListener(() => {
      const error = chrome.runtime.lastError?.message || 'Ortus connection closed.';
      if (port !== connection) return;
      port = null;
      fixed = false;
      apply(null, false, error);
      retryTimer = setTimeout(connect, 3000);
    });
    connection.postMessage({ type: 'hello', clientID, browser, incognito });
  } catch (error) {
    port = null;
    apply(null, false, error.message);
    retryTimer = setTimeout(connect, 3000);
  } finally { connecting = false; }
}

chrome.tabs.onUpdated.addListener((_id, change, tab) => {
  if (fixed && change.url) markWarningTabsFixed([tab]).catch(() => {});
  if (change.url || change.status === 'complete') {
    const rules = effectiveRules(policy);
    if (rules.length) protectOpenTabs(rules).catch(() => {});
  }
});
chrome.alarms.onAlarm.addListener(alarm => {
  if (alarm.name === 'expire') apply(policy, Boolean(port));
  if (alarm.name === 'reconnect') { connect(); reloadIfUpdated().catch(() => {}); }
});
chrome.runtime.onMessage.addListener((message, _sender, reply) => {
  if (message?.type === 'open-ortus') {
    if (port) { port.postMessage({ type: 'open', destination: message.destination === 'browser' ? 'browser' : 'focus' }); reply({ ok: true }); }
    else { reply({ ok: false }); connect(); }
    return;
  }
  if (message?.type === 'reconnect') {
    const old = port;
    port = null;
    fixed = false;
    old?.disconnect();
    connect();
  }
});
// The warning page on ortusmode.com can't open the browser's extension pages; this extension
// can open its own Details page, where Allow in Incognito is.
chrome.runtime.onMessageExternal.addListener((message, sender, reply) => {
  if (message?.type !== 'open-incognito-setting') return;
  const beside = sender.tab ? { windowId: sender.tab.windowId, index: sender.tab.index + 1 } : {};
  chrome.tabs.create({ url: `chrome://extensions/?id=${chrome.runtime.id}`, ...beside })
    .then(() => reply({ ok: true }), () => reply({ ok: false }));
  return true;
});
chrome.runtime.onStartup.addListener(() => ready.then(connect));
chrome.runtime.onInstalled.addListener(() => ready.then(connect));
// Session rules survive service-worker suspension, but expire using the saved
// heartbeat before a fresh native handshake can arrive.
async function boot() {
  const saved = await chrome.storage.session.get('policy');
  await apply(saved.policy || null, false);
  await reloadIfUpdated().catch(() => {});
  await chrome.alarms.create('reconnect', { periodInMinutes: 0.5 });
  await connect();
}
const ready = boot();
