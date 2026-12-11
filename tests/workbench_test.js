'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const E = (tag, attrs, children) => ({ tag, attrs, children });
const realHs = new Function('baseclass', 'form', 'rpc', 'ui', 'poll', 'uqr', 'L', 'E', '_', 'document',
 fs.readFileSync(path.join(__dirname, '../htdocs/luci-static/resources/hybrid-subscription.js'), 'utf8'))(
 { extend: value => value }, {}, { declare: () => () => Promise.resolve({ ok: true }) }, {}, {}, {},
 { hasViewPermission: () => true, env: { lang: 'en' } }, E, value => value, {}
);
const hs = {
 table: (headers, rows) => ({ headers, rows }), button: label => ({ button: label }),
 time: value => value == null ? realHs.t('Unknown') : String(value),
	translateMessage: realHs.translateMessage,
	sourceSchedule: realHs.sourceSchedule,
	sourceUpdateSummary: changes => realHs.sourceUpdateSummary(changes)
};
const page = new Function('view','dom','poll','ui','hs','E','_','L',
 fs.readFileSync(path.join(__dirname,'../htdocs/luci-static/resources/view/hybrid-subscription/overview.js'),'utf8'))(
 {extend: value=>value},{},{},{},hs,E,realHs.t,{url:value=>'/'+value}
);
const owner = {config:{profiles:[]}};
function renderQuota(quota) {
 return JSON.stringify(page.statusContent.call(owner,{sources:[{id:'source',quota,quota_status:{},nodes:1}],profiles:[]}));
}

// Verify default English output
realHs.setLocale('en');
assert.match(renderQuota({upload:1073741824,total:10737418240}), /Used Unknown \/ 10\.00 GiB/);
assert.match(renderQuota({download:1073741824,total:10737418240}), /Used Unknown \/ 10\.00 GiB/);
assert.match(renderQuota({upload:0,download:0,total:10737418240,expire:0}), /Used 0\.00 GiB \/ 10\.00 GiB/);
assert.match(renderQuota({upload:0,download:0,expire:0}), /Never expires/);
assert.match(renderQuota({upload:0,download:0}), /Not provided by upstream/);
assert.match(renderQuota(null), /No quota data/);
const undated = page.statusContent.call(owner, {sources:[
 {id:'source',cached_at:'2026-10-15',quota:{total:100},quota_status:{stale:true,updated_at:null}}
]});
assert.match(JSON.stringify(undated), /Stale · Unknown/);
let workbench = JSON.stringify(page.statusContent.call({config:{profiles:[{id:'p',name:'Profile',formats:['mihomo']}]}},{profiles:[{id:'p',published_release:'r1',formats:['mihomo']}]}));
for (const action of ['Edit Profile','Build & Export','Download / QR Code','Release Management']) assert.ok(workbench.includes(action));

// Pending changes remain visible after refresh/reload without hiding the published download.
for (const [draft_status, message] of [
 ['changed', 'The draft has unpublished changes. Build and publish to update downloads and OpenClash.'],
 ['invalid', 'The current draft cannot generate all selected formats. Check the configuration and compatibility before publishing.']
]) {
 const content = JSON.stringify(page.statusContent.call({config:{profiles:[{id:'p',name:'Profile'}]}}, {
  profiles:[{id:'p',published_release:'r1',formats:['mihomo'],draft_status}]
 }));
 assert.ok(content.includes(message));
 assert.match(content, /Download \/ QR Code/);
 assert.match(content, /Build & Export/);
}
for (const draft_status of ['current', 'unpublished', undefined]) {
 const content = JSON.stringify(page.statusContent.call({config:{profiles:[{id:'p',name:'Profile'}]}}, {
  profiles:[{id:'p',draft_status}]
 }));
 assert.doesNotMatch(content, /alert-message warning/);
}
const last_refresh = {changed:false,initial:false,added:0,removed:0,updated:0,order_changed:false};
const refreshHistory = JSON.stringify(page.statusContent.call(owner, {
 sources:[{id:'source',nodes:2,last_refresh}],
 jobs:[{kind:'refresh',state:'completed',result:{changes:last_refresh}}]
}));
assert.equal(refreshHistory.split('Nodes unchanged').length - 1, 2, 'the saved cache summary and completed job both show the outcome');

const receipt = {
 at: '2026-12-01', origin: 'download', error: 'Connection timed out', changes: last_refresh,
 attempts: [{ route: 'proxy', outcome: 'failed', status: 502, reason: 'request', url: 'secret-url' }, { route: 'direct', outcome: 'redirect', status: 307, location: 'secret-location' }, { route: 'proxy', outcome: 'success', status: 200 }],
 profiles: { main: { state: 'published', release: 'r2', apply: 'applied', ticket: 'secret-ticket' }, backup: { state: 'retry', error: 'Out of space' } }
};
function renderReceipt(update) {
 return JSON.stringify(page.statusContent.call({ config: { profiles: [{ id: 'main', name: 'Primary Profile' }] } }, { sources: [{
  id: 'source', last_update: update, pending_drop: { token: 'secret-candidate' },
  schedule: { next_at: '2026-12-02T00:00:00Z', next_local: '2026-12-01T19:00:00-05:00', timezone: 'EST' }
 }] }));
}
let joined = renderReceipt(receipt);
for (const label of ['Subscription Download', '2026-12-01T19:00:00-05:00 · EST', 'Proxy Failed HTTP 502 Request failed → Direct Redirected HTTP 307 → Proxy Succeeded HTTP 200', 'Connection timed out', 'Nodes unchanged', 'Primary Profile · Published · r2 · OpenClash · Applied', 'backup · Retry Pending · Out of space', 'Review Node Drop']) assert.ok(joined.includes(label), label);
assert.doesNotMatch(joined, /secret-|2026-12-02T00/);
joined = renderReceipt({ origin: 'file', held: true, error: 'GET https://example.invalid/private', profiles: { main: { state: 'failed', error: 'Authorization: Bearer private' } } });
assert.match(joined, /File Import/); assert.match(joined, /held for confirmation/);
assert.doesNotMatch(joined, /private|example.invalid|HTTP 200/);
joined = renderReceipt({ origin: 'download', attempts: [
 { route: 'proxy', outcome: 'failed', reason: 'route' }, { route: 'direct', outcome: 'failed', status: 200, reason: 'content' },
 { route: 'proxy', outcome: 'failed', reason: 'secret-provider-text' }
] });
assert.match(joined, /Route setup failed → Direct Failed HTTP 200 Invalid subscription content/);
assert.doesNotMatch(joined, /secret-provider-text/);
assert.match(JSON.stringify(page.statusContent.call({config:{profiles:[{id:'p'}]}},{profiles:[{id:'p',retention_error:'Unsafe file in release directory.'}]})), /Release cleanup failed: Unsafe file in release directory/);

// Saved conversion drift is advisory and opens review for the existing target.
function renderCompatibility(state) {
 return page.statusContent.call({config:{profiles:[{id:'compatible_copy',name:'Surge copy'}]}}, {
  profiles:[{id:'compatible_copy',published_release:'r1',formats:['surge'],compatibility:state}]
 });
}
function elements(value) {
 if (Array.isArray(value)) return value.flatMap(elements);
 if (!value || typeof value !== 'object') return [];
 return [value].concat(elements(value.children));
}
const tracked = {source_profile:'main',format:'surge',source_changed:false,target_changed:false,source_missing:false,needs_review:false};
for (const state of [undefined, tracked]) {
 const content = JSON.stringify(renderCompatibility(state));
 assert.doesNotMatch(content, /Review Conversion|alert-message warning/, 'unchanged or independent drafts need no drift notice');
}
for (const [flags, message] of [
 [{source_changed:true}, 'Source profile changed. Review before updating this draft.'],
 [{target_changed:true}, 'Compatible draft has local changes. Review before updating.'],
 [{source_changed:true,target_changed:true}, 'Source and compatible draft changed. Review before updating.'],
 [{source_missing:true,source_changed:true,target_changed:true}, 'Source profile is missing. Review this compatible draft.'],
 [{}, 'Saved conversion needs review.']
]) {
 const rendered = renderCompatibility({...tracked,...flags,needs_review:true}), content = JSON.stringify(rendered);
 const alerts = elements(rendered).filter(node => node.attrs && node.attrs.class === 'alert-message warning');
 assert.equal(alerts.length, 1, 'show one compact notice for a compatible copy');
 assert.equal(alerts[0].children[0], message);
 const review = elements(alerts[0]).find(node => node.tag === 'a');
 assert.equal(review.children, 'Review Conversion');
 assert.equal(review.attrs.href, '/admin/services/hybrid-subscription/compatibility?profile=compatible_copy&review=1', 'review selects the existing target, even if its source is missing');
 assert.match(content, /Download \/ QR Code/, 'the notice does not hide the published download');
 assert.match(content, /Build & Export/, 'the notice does not silently replace existing publish actions');
}

// Verify Simplified Chinese (zh-cn / zh_Hans) output
realHs.setLocale('zh_Hans');
joined = renderReceipt(receipt);
assert.match(joined, /订阅下载/); assert.match(joined, /直连 重定向 HTTP 307/); assert.match(joined, /等待重试/);
assert.match(renderQuota({upload:1073741824,total:10737418240}), /已用 未知 \/ 10\.00 GiB/);
assert.match(renderQuota({download:1073741824,total:10737418240}), /已用 未知 \/ 10\.00 GiB/);
assert.match(renderQuota({upload:0,download:0,total:10737418240,expire:0}), /已用 0\.00 GiB \/ 10\.00 GiB/);
assert.match(renderQuota({upload:0,download:0,expire:0}), /长期有效/);
assert.match(renderQuota({upload:0,download:0}), /上游未提供/);
assert.match(renderQuota(null), /暂无流量数据/);
workbench = JSON.stringify(page.statusContent.call({config:{profiles:[{id:'p',name:'Profile',formats:['mihomo']}]}},{profiles:[{id:'p',published_release:'r1',formats:['mihomo']}]}));
for (const action of ['编辑配置','一键构建并导出','下载 / 二维码','版本管理']) assert.ok(workbench.includes(action));

console.log('Workbench actions, conversion drift notices, review links and partial quota/expiry display pass.');
