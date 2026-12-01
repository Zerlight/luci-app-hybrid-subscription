'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
String.prototype.format = function(...values) { let i = 0; return this.replace(/%s/g, () => String(values[i++])); };
const E = (tag, attrs = {}, children = []) => ({ tag, attrs, children: Array.isArray(children) ? children : [children] });
const nodes = value => value && typeof value === 'object' ? [value, ...(value.children || []).flatMap(nodes)] : [];
let modal, build, downloads = [], jobs = [], requests = [], checks = [], failPublish = false, writable = true, publishResult = {};
const ui = {
 showModal(title, children) { modal = E('modal', { title }, children); },
 hideModal() { modal = undefined; },
 Checkbox: class {
  constructor(value) { this.checked = value === '1'; this.id = 'check-' + checks.length; checks.push(this); }
  render() { this.rendered = true; return { tag: 'checkbox', querySelector: () => ({ id: this.id }) }; }
  isChecked() { assert.ok(this.rendered, 'LuCI checkbox state requires rendering'); return this.checked; }
 }
};
const hs = {
 time: x => x, table: () => E('table'), translateMessage: x => x,
 button: (label, action) => E('button', { action }, label),
 runJob: async (method, args) => { jobs.push({ method, args }); return { result: build }; },
 api: async (method, args) => { requests.push({ method, args }); if (failPublish) throw new Error('stale build'); return publishResult; },
 openClashStartChoice: done => E('button', { action: done }, 'Start OpenClash'),
 download: async id => downloads.push(id)
};
const overview = new Function('view', 'dom', 'poll', 'ui', 'hs', 'E', '_', 'L', 'window', fs.readFileSync(path.join(__dirname, '../htdocs/luci-static/resources/view/hybrid-subscription/overview.js'), 'utf8'))(
 { extend: x => x }, {}, {}, ui, hs, E, x => x, { url: x => x, hasViewPermission: () => writable }, { location: { reload() {} } }
);
overview.config = { profiles: [{ id: 'surge', name: 'Surge' }] };
const button = (root, label) => { const found = nodes(root).find(n => n.tag === 'button' && n.children[0] === label); assert.ok(found, label); return found.attrs.action; };
const start = () => button(overview.statusContent({}), 'Build & Export')();
const warnings = Array.from({ length: 25 }, (_, i) => ({ code: 'surge:' + i, message: 'Difference ' + i, target: 'surge' }));
(async () => {
 build = { release: 'r1', warnings };
 await start();
 assert.equal(requests.length, 0);
 const list = modal.children.find(n => n.tag === 'div' && !n.attrs.class);
 assert.equal(list.children.length, 10);
 const extra = nodes(modal).find(n => n.tag === 'details');
 assert.equal(extra.children.length, 16);
 assert.equal(extra.attrs.open, undefined);
 assert.throws(button(modal, 'Confirm & Export'), /confirm all/);
 await button(modal, 'Accept All & Export')();
 assert.deepEqual(requests.at(-1), { method: 'publish', args: { release: 'r1', accepted_warnings: warnings.map(w => w.code) } });
 assert.deepEqual(downloads, ['surge']);

 checks = []; requests = []; downloads = [];
 build = { release: 'r2', warnings, reused_warnings: warnings.map(w => w.code) };
 await start();
 assert.equal(modal, undefined, 'reused warnings do not reopen the confirmation dialog');
 assert.deepEqual(requests[0].args.accepted_warnings, [], 'server revalidates automatic reuse');
 assert.deepEqual(downloads, ['surge']);

 checks = []; requests = [];
 build = { release: 'r3', warnings, reused_warnings: warnings.slice(0, 24).map(w => w.code) };
 await start();
 assert.equal(requests.length, 0, 'a new difference requires confirmation');
 assert.equal(checks.filter(c => c.checked).length, 24);
 assert.match(JSON.stringify(modal.children.find(n => n.tag === 'div' && !n.attrs.class).children[0]), /Difference 24/);
 checks[24].checked = true;
 await button(modal, 'Confirm & Export')();
 assert.equal(requests.length, 1);

 downloads = []; failPublish = true;
 build = { release: 'stale', warnings: [], reused_warnings: [] };
 await assert.rejects(start(), /stale build/);
 assert.deepEqual(downloads, [], 'failed publication never exposes an export as successful');
 failPublish = false;
 publishResult = { openclash_stopped: true };
 await start();
 assert.equal(modal.attrs.title, 'OpenClash was left stopped.');
 await button(modal, 'Not Now')();
 assert.deepEqual(downloads, ['surge'], 'keeping OpenClash stopped still completes the export');
 publishResult = { retention_error: 'Retained rollback release failed its integrity check.' };
 downloads = [];
 await start();
 assert.equal(modal.attrs.title, 'Release Cleanup');
 assert.match(JSON.stringify(modal), /Retained rollback release failed/);
 assert.deepEqual(downloads, []);
 await button(modal, 'Done')();
 assert.deepEqual(downloads, ['surge']);
 publishResult = {};
 const data = { openclash: { installed: true, service_state: 'stopped' }, sources: [{ cached_at: 'today' }] };
 const offersStart = () => nodes(overview.statusContent(data)).some(n => n.tag === 'button' && n.children[0] === 'Start OpenClash');
 assert.ok(offersStart(), 'background updates remain actionable after leaving the Sources page');
 writable = false;
 assert.equal(offersStart(), false);
 writable = true;
 data.openclash.service_state = 'running';
 assert.equal(offersStart(), false);
 data.openclash = { installed: false, service_state: 'unavailable' };
 assert.equal(offersStart(), false);

 const profile = overview.config.profiles[0];
 const review = kind => overview.statusContent({ profiles: [{ id: profile.id, publication_review: { kind, message: 'Review reason' } }] });
 for (const warnings of [[], [{ code: 'known', message: 'Known difference' }], [{ code: 'new', message: 'New difference' }]]) {
  checks = []; requests = []; jobs = []; downloads = []; publishResult = {};
  build = { release: 'review-build', warnings, reused_warnings: ['known'] };
  const content = review('warnings');
  assert.match(JSON.stringify(content), /Review reason/);
  await button(content, 'Review Warnings')();
  assert.deepEqual(jobs, [{ method: 'build', args: { profile: 'surge' } }]);
  assert.deepEqual(requests, [], 'opening review never publishes, even with zero new warnings');
  assert.equal(modal.attrs.title, 'Confirm Publication');
  if (warnings[0]?.code === 'new') {
   assert.throws(button(modal, 'Confirm Publication'), /confirm all/);
   checks[0].checked = true;
  }
  await button(modal, 'Confirm Publication')();
  assert.deepEqual(requests, [{ method: 'publish', args: { release: 'review-build', accepted_warnings: warnings.map(w => w.code) } }]);
  assert.deepEqual(downloads, []);
 }
 for (const [kind, url] of [['conversion', 'compatibility?profile=surge&review=1'], ['validation', 'profiles?profile=surge']]) {
  const notice = nodes(review(kind)).find(n => n.attrs.class === 'alert-message warning');
  assert.equal(nodes(notice).find(n => n.tag === 'a').attrs.href, 'admin/services/hybrid-subscription/' + url);
 }

 requests = [];
 overview.manage(profile, {}, {});
 const input = nodes(modal).find(n => n.tag === 'input'), preview = button(modal, 'Preview Cleanup');
 assert.equal(input.attrs.value, '');
 for (const invalid of ['', '0', '1.5', '101']) {
  input.value = invalid;
  assert.throws(preview, /whole number/);
 }
 assert.deepEqual(requests, []);
 input.value = '3';
 publishResult = { count: 2, bytes: 717, token: 'captured-preview' };
 await preview();
 assert.deepEqual(requests, [{ method: 'retention_preview', args: { profile: 'surge', keep: 3 } }]);
 assert.match(JSON.stringify(modal), /Releases to remove: 2 \(717 bytes\)/);
 assert.doesNotMatch(JSON.stringify(modal), /captured-preview/);
 input.value = '5';
 await button(modal, 'Confirm Cleanup')();
 assert.deepEqual(requests.at(-1), { method: 'prune_releases', args: { profile: 'surge', keep: 3, token: 'captured-preview' } });
 overview.manage({ ...profile, release_keep: 8 }, {}, {});
 assert.match(JSON.stringify(modal), /Future publications keep the active release and 8/);
 const savedKeep = nodes(modal).find(n => n.tag === 'input');
 assert.equal(savedKeep.attrs.value, 8);
 savedKeep.value = '8'; publishResult = { count: 0, bytes: 0, token: 'empty-preview' };
 await button(modal, 'Preview Cleanup')();
 assert.doesNotMatch(JSON.stringify(modal), /Confirm Cleanup/);
 console.log('Overview export checks passed');
})().catch(error => { console.error(error); process.exitCode = 1; });
