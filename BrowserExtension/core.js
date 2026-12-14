export const validDomain = domain => typeof domain === 'string' && domain.length <= 253 &&
  /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(domain);

export function effectiveRules(policy, now = Date.now() / 1000) {
  if (policy?.schemaVersion !== 1 || !Number.isFinite(policy.generatedAt) || !Number.isFinite(policy.heartbeatExpiresAt) ||
      policy.generatedAt > now + 5 || policy.heartbeatExpiresAt <= now || policy.heartbeatExpiresAt > policy.generatedAt + 30 || !Array.isArray(policy.rules)) return [];
  return policy.rules.filter(rule => validDomain(rule.domain) && Number.isFinite(rule.expiresAt) && rule.expiresAt > now);
}

export function matchingRule(url, rules) {
  try {
    const parsed = new URL(url);
    if (!['http:', 'https:'].includes(parsed.protocol)) return null;
    const host = parsed.hostname.toLowerCase().replace(/\.$/, '');
    if (host === 'api.slack.com' || /(^|\.)linkedin\.com$/.test(host) && parsed.pathname.startsWith('/campaignmanager')) return null; // work tools
    return rules.filter(rule => host === rule.domain || host.endsWith('.' + rule.domain))
      .sort((a, b) => b.expiresAt - a.expiresAt)[0] ?? null;
  } catch { return null; }
}

export function networkRules(rules, extensionURL) {
  const domains = [...new Set(rules.map(rule => rule.domain))].sort();
  if (!domains.length) return [];
  return [
    { id: 1, priority: 2, action: { type: 'redirect', redirect: { regexSubstitution: extensionURL + 'blocked.html#redirect=\\0' } },
      condition: { requestDomains: domains, excludedRequestDomains: ['api.slack.com'], regexFilter: '^https?://.*', resourceTypes: ['main_frame'] } },
    { id: 2, priority: 1, action: { type: 'block' },
      condition: { requestDomains: domains, excludedRequestDomains: ['api.slack.com'], excludedResourceTypes: ['main_frame'] } },
    { id: 3, priority: 3, action: { type: 'allowAllRequests' }, condition: { urlFilter: '||linkedin.com/campaignmanager', resourceTypes: ['main_frame'] } },
  ];
}

export function originalURL(hash) {
  try {
    const raw = hash.startsWith('#url=') ? decodeURIComponent(hash.slice(5)) : hash.startsWith('#redirect=') ? hash.slice(10) : '';
    const url = new URL(raw);
    // Block pages are publicly navigable: never turn their return button into a script launcher.
    return ['http:', 'https:'].includes(url.protocol) && !url.username && !url.password ? url.href : null;
  } catch { return null; }
}

// Keep in step with BlockingPreset in Sources/OrtusCore/BlockSelection.swift.
const siteNames = { 'mail.google.com':'Gmail', 'gmail.com':'Gmail', 'linkedin.com':'LinkedIn', 'slack.com':'Slack',
  'x.com':'X', 'twitter.com':'X', 'instagram.com':'Instagram', 'facebook.com':'Facebook', 'reddit.com':'Reddit',
  'tiktok.com':'TikTok', 'web.whatsapp.com':'WhatsApp' };
export const siteName = domain => siteNames[domain] || domain;

export function siteGroups(rules) {
  const groups = new Map();
  for (const rule of rules) {
    const name = siteName(rule.domain);
    const key = name + ':' + rule.expiresAt;
    if (!groups.has(key)) groups.set(key, { name, expiresAt:rule.expiresAt });
  }
  return [...groups.values()].sort((a,b) => a.name.localeCompare(b.name));
}
export function connectionMessage(error) {
  if (/forbidden|not allowed|permission/i.test(error || '')) return 'Turn on the Ortus extension for this browser profile, then reconnect.';
  return 'Open Ortus, go to Settings → Website blocking, then reconnect.';
}
// The preview companion only talks to Ortus Preview. Name it, so a profile still loading
// the preview folder doesn't read as "Ortus is down" while the release app runs.
export function offlineMessage(host) {
  if (host.endsWith('.preview')) return { title: 'Ortus Preview isn’t running',
    status: 'This profile uses the preview extension. Open Ortus Preview, or load the Ortus Browser folder here instead.' };
  return { title: 'Ortus isn’t running', status: 'Open Ortus to keep your sessions going.' };
}
// "48 minutes", "1 hour 5 minutes". Rounds up, so it agrees with the end time on the clock
// and never says zero while a site is still closed.
export function timeLeft(seconds) {
  const minutes = Math.max(1, Math.ceil(seconds / 60));
  const count = (n, unit) => `${n} ${unit}${n === 1 ? '' : 's'}`;
  if (minutes < 60) return count(minutes, 'minute');
  const hours = Math.floor(minutes / 60), rest = minutes % 60;
  return rest ? `${count(hours, 'hour')} ${count(rest, 'minute')}` : count(hours, 'hour');
}
// Ortus opens ortusmode.com/extension-off with a countdown when this extension is off or not allowed
// in incognito. Once Ortus hears from it again, that countdown is called off: the same page with ok=1
// says so. Returns null for any other page, or one already saying so.
export function fixedWarningURL(url) {
  try {
    const page = new URL(url);
    if (page.pathname !== '/extension-off' || !['ortusmode.com', 'localhost'].includes(page.hostname) || page.searchParams.has('ok')) return null;
    page.searchParams.set('ok', '1');
    return page.href;
  } catch { return null; }
}
