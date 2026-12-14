import { test } from 'node:test';
import assert from 'node:assert/strict';
import { effectiveRules, matchingRule, networkRules, originalURL, validDomain, siteGroups, connectionMessage, offlineMessage, timeLeft, fixedWarningURL } from '../core.js';
import { glyph } from '../glyphs.js';

const policy = { schemaVersion: 1, generatedAt: 100, heartbeatExpiresAt: 120, rules: [{ domain: 'linkedin.com', expiresAt: 150 }] };
test('rules expire on either the session deadline or the app heartbeat', () => {
  assert.equal(effectiveRules(policy, 119).length, 1);
  assert.equal(effectiveRules(policy, 120).length, 0);
  assert.equal(effectiveRules({ ...policy, heartbeatExpiresAt: 180 }, 110).length, 0);
  assert.equal(effectiveRules({ ...policy, rules: [{ domain: 'linkedin.com', expiresAt: 105 }] }, 106).length, 0);
  for (const bad of [null, {}, { ...policy, schemaVersion: 2 }, { ...policy, generatedAt: Infinity }, { ...policy, rules: [{}] }]) {
    assert.deepEqual(effectiveRules(bad, 110), []);
  }
});
test('host boundaries block subdomains without blocking lookalike or unrelated sites', () => {
  const rules = effectiveRules(policy, 110);
  for (const url of ['https://linkedin.com/feed', 'https://www.linkedin.com/feed', 'https://uk.linkedin.com/']) assert.ok(matchingRule(url, rules));
  for (const url of ['https://notlinkedin.com/', 'https://linkedin.com.evil.test/', 'https://google.com/', 'file:///linkedin.com', 'garbage']) assert.equal(matchingRule(url, rules), null);
  assert.equal(matchingRule('https://docs.google.com', [{domain:'mail.google.com',expiresAt:150}]), null);
  assert.equal(matchingRule('https://api.slack.com/apps', [{domain:'slack.com',expiresAt:150}]), null);
});
test('LinkedIn ads stay open while LinkedIn is blocked', () => {
  const rules = effectiveRules(policy, 110);
  for (const url of ['https://www.linkedin.com/campaignmanager', 'https://www.linkedin.com/campaignmanager/accounts/123/campaigns?x=1', 'https://business.linkedin.com/marketing-solutions/ads']) {
    assert.equal(matchingRule(url, rules), null, url);
  }
  for (const url of ['https://www.linkedin.com/feed/', 'https://www.linkedin.com/campaignmanagerx', 'https://www.linkedin.com/in/someone/campaignmanager', 'https://evil.test/campaignmanager']) {
    assert.equal(Boolean(matchingRule(url, [...rules, { domain: 'evil.test', expiresAt: 150 }])), true, url);
  }
  const [, , open] = networkRules(rules, 'chrome-extension://example/');
  assert.equal(open.action.type, 'allowAllRequests');
  assert.ok(open.priority > 2);
  const pattern = new RegExp(open.condition.regexFilter);
  assert.ok(pattern.test('https://www.linkedin.com/campaignmanager/accounts'));
  assert.ok(!pattern.test('https://www.linkedin.com/feed/') && !pattern.test('https://www.linkedin.com/campaignmanagerx'));
  assert.deepEqual(networkRules([{ domain: 'x.com', expiresAt: 150 }], 'chrome-extension://example/').map(rule => rule.id), [1, 2]);
  assert.equal(networkRules([{ domain: 'www.linkedin.com', expiresAt: 150 }], 'chrome-extension://example/')[2]?.action.type, 'allowAllRequests');
  assert.equal(matchingRule('https://www.linkedin.com/campaignmanager', [{ domain: 'www.linkedin.com', expiresAt: 150 }]), null);
});
test('network rules redirect pages and block background requests with deduplicated domains', () => {
  const rules = networkRules([...policy.rules, ...policy.rules], 'chrome-extension://example/');
  assert.equal(rules.length, 3); // plus LinkedIn ads, which stay open
  assert.deepEqual(rules[0].condition.requestDomains, ['linkedin.com']);
  assert.deepEqual(rules[0].condition.resourceTypes, ['main_frame']);
  assert.equal(rules[0].action.redirect.regexSubstitution, 'chrome-extension://example/blocked.html#redirect=\\0');
  assert.equal(rules[1].action.type, 'block');
  assert.deepEqual(networkRules([], 'chrome-extension://example/'), []);
});
test('blocked page return URLs cannot execute scripts or navigate to privileged protocols', () => {
  const url = 'https://mail.google.com/mail/u/0/#inbox';
  assert.equal(originalURL('#url=' + encodeURIComponent(url)), url);
  assert.equal(originalURL('#redirect=' + url), url);
  for (const input of ['#url=javascript%3Aalert(1)', '#redirect=file:///etc/passwd', '#redirect=https://user:password@example.com', '#url=%invalid']) assert.equal(originalURL(input), null);
});
test('domain validator rejects rule injection and malformed names', () => {
  for (const input of ['*.com', '-a.com', 'a..com', 'foo.com/path', 'google.com|.*', null, 'foo.com\n']) assert.equal(validDomain(input), false);
  assert.equal(validDomain('xn--bcher-kva.de'), true);
});

test('site summaries group service aliases while preserving different deadlines', () => {
  assert.deepEqual(siteGroups([{domain:'gmail.com',expiresAt:120},{domain:'mail.google.com',expiresAt:120}]), [{name:'Gmail',expiresAt:120}]);
  assert.equal(siteGroups([{domain:'gmail.com',expiresAt:120},{domain:'mail.google.com',expiresAt:150}]).length,2);
});
test('transport errors become actionable recovery instructions', () => {
  const message = connectionMessage('Specified native messaging host not found.');
  assert.ok(message.includes('Website blocking'));
  assert.ok(!message.includes('native messaging'));
  assert.ok(connectionMessage('Access forbidden').includes('profile'));
});
test('a quiet app is named after the build this extension is paired with', () => {
  assert.equal(offlineMessage('com.ortus.browser').title, 'Ortus isn’t running');
  const preview = offlineMessage('com.ortus.browser.preview');
  assert.equal(preview.title, 'Ortus Preview isn’t running');
  assert.ok(preview.status.includes('Ortus Browser folder'));
});

test('custom website glyphs recognize services, subdomains and aliases without lookalike matches', () => {
  for (const [name, domain] of [['YouTube','youtube.com'], ['Twitch','twitch.tv'], ['Netflix','netflix.com'],
    ['Spotify','spotify.com'], ['Discord','discord.com'], ['Telegram','telegram.org']]) {
    assert.ok(glyph(name).startsWith('<svg'));
    assert.equal(glyph('www.' + domain), glyph(name));
    assert.equal(glyph(domain.toUpperCase() + '.'), glyph(name));
    assert.equal(glyph('not' + domain), '');
    assert.equal(glyph(domain + '.example.com'), '');
  }
  assert.equal(glyph('youtu.be'), glyph('YouTube'));
  assert.equal(glyph('discord.gg'), glyph('Discord'));
  assert.equal(glyph('t.me'), glyph('Telegram'));
  for (const unknown of ['example.com', 'constructor', '__proto__', null]) assert.equal(glyph(unknown), '');
});

test('time left rounds up to whole minutes and never reads zero', () => {
  assert.equal(timeLeft(48 * 60), '48 minutes');
  assert.equal(timeLeft(47 * 60 + 1), '48 minutes');
  assert.equal(timeLeft(20), '1 minute');
  assert.equal(timeLeft(-5), '1 minute');
  assert.equal(timeLeft(60 * 60), '1 hour');
  assert.equal(timeLeft(125 * 60), '2 hours 5 minutes');
});
test('a countdown page Ortus called off says so, keeping what it knew', () => {
  assert.equal(fixedWarningURL('https://ortusmode.com/extension-off?browser=Dia&closes=1797001148&reason=incognito'),
    'https://ortusmode.com/extension-off?browser=Dia&closes=1797001148&reason=incognito&ok=1');
  assert.equal(fixedWarningURL('http://localhost:8765/extension-off?browser=Arc'), 'http://localhost:8765/extension-off?browser=Arc&ok=1');
  for (const url of ['https://ortusmode.com/extension-off?browser=Dia&ok=1', 'https://ortusmode.com/', 'https://evil.test/extension-off', '', undefined, 'chrome://newtab/']) {
    assert.equal(fixedWarningURL(url), null);
  }
});
