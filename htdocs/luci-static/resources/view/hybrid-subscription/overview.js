'use strict';
'require view';
'require dom';
'require poll';
'require ui';
'require hybrid-subscription as hs';

function trMsg(text) { return hs && hs.translateMessage ? hs.translateMessage(text) : text; }
function link(page, label, profile) {
	return E('a', { 'class': 'cbi-button cbi-button-action', href: L.url('admin/services/hybrid-subscription/' + page) + (profile ? '?profile=' + encodeURIComponent(profile) : '') }, label);
}
function bytes(value) { return value == null ? _('Unknown') : (Number(value) / 1073741824).toFixed(2) + ' GiB'; }
function statusMessage(message) {
	if (!message) return '';
	if (/:\/\/|\b(?:authorization|cookie|password|passwd|token|secret|api[-_]?key)\s*[:=]|\bbearer\s+\S/i.test(message))
		return _('Details hidden because the message contains a URL or credentials.');
	return trMsg(message);
}
function conversionLink(profile) {
	return E('a', { 'class': 'cbi-button cbi-button-action',
		href: L.url('admin/services/hybrid-subscription/compatibility') + '?profile=' + encodeURIComponent(profile.id) + '&review=1'
	}, _('Review Conversion'));
}
function compatibilityNotice(profile, current) {
	const state = current.compatibility;
	if (!state || !(state.needs_review || state.source_changed || state.target_changed || state.source_missing)) return '';
	const message = state.source_missing ? _('Source profile is missing. Review this compatible draft.') :
		state.source_changed && state.target_changed ? _('Source and compatible draft changed. Review before updating.') :
		state.source_changed ? _('Source profile changed. Review before updating this draft.') :
		state.target_changed ? _('Compatible draft has local changes. Review before updating.') : _('Saved conversion needs review.');
	return E('p', { 'class': 'alert-message warning' }, [message, ' ', conversionLink(profile)]);
}
function finishApply(result, done) {
	if (!(result.result || result).openclash_stopped || !L.hasViewPermission()) return done();
	function finish() { ui.hideModal(); return done(); }
	ui.showModal(_('OpenClash was left stopped.'), [
		hs.openClashStartChoice(finish), E('div', { 'class': 'right' }, hs.button(_('Not Now'), finish))
	]);
}
function finishPublication(result, label, done) {
	function proceed() {
		ui.hideModal();
		return Promise.resolve(result.job ? hs.waitJob(result.job, label) : result).then(function(job) { return finishApply(job, done); });
	}
	if (!result.retention_error) return proceed();
	ui.showModal(_('Release Cleanup'), [
		E('p', {}, _('Release cleanup failed: %s').format(statusMessage(result.retention_error))),
		E('div', { 'class': 'right' }, hs.button(_('Done'), proceed))
	]);
}
function confirmPublish(release, done, exporting) {
	const reused = release.reused_warnings || [];
	const checks = (release.warnings || []).map(function(w) { return { warning: w, reused: reused.indexOf(w.code) >= 0, field: new ui.Checkbox(reused.indexOf(w.code) >= 0 ? '1' : '0') }; });
	function publish(all, automatic) {
		if (!automatic && !all && checks.some(function(c) { return !c.field.isChecked(); })) throw new Error(_('Please confirm all compatibility differences, or return to modify the configuration.'));
		return hs.api('publish', { release: release.id, accepted_warnings: automatic ? [] : checks.map(function(c) { return c.warning.code; }) }).then(function(result) {
			return finishPublication(result, _('Apply to OpenClash'), done);
		});
	}
	if (exporting && checks.every(function(c) { return c.reused; })) return publish(false, true);
	checks.sort(function(a, b) { return Number(a.reused) - Number(b.reused); });
	const rows = checks.map(function(item) {
		const field = item.field.render(), input = field.querySelector('input[type="checkbox"]');
		return E('p', {}, [field, ' ', E('label', { 'for': input.id }, '[' + (item.warning.target || item.warning.code) + '] ' + trMsg(item.warning.message))]);
	});
	ui.showModal(_('Confirm Publication'), [
		E('p', {}, _('Validation and build succeeded. Publishing makes this release available via the download link without re-fetching upstream sources.')),
		E('p', {}, checks.length ? _('Review the compatibility differences below. You can confirm them individually or accept all and continue.') : _('No compatibility differences require confirmation.')),
		checks.some(function(c) { return c.reused; }) ? E('p', { 'class': 'cbi-section-descr' }, _('Unchanged differences from the last published version of this template are already confirmed.')) : '',
		E('div', {}, rows.slice(0, 10)),
		rows.length > 10 ? E('details', {}, [E('summary', {}, _('Show %s More Differences').format(rows.length - 10))].concat(rows.slice(10))) : '',
		E('div', { 'class': 'right' }, [hs.button(_('Not Now'), ui.hideModal), ' ',
			hs.button(exporting ? _('Confirm & Export') : _('Confirm Publication'), function() { return publish(false); }, 'cbi-button-positive', true), ' ',
			checks.length ? hs.button(exporting ? _('Accept All & Export') : _('Accept All & Publish'), function() { return publish(true); }, 'cbi-button-positive', true) : ''])
	]);
}
function buildProfile(profile, exporting) {
	return hs.runJob('build', { profile: profile.id }, _('Validate and Build Release')).then(function(job) {
		const result = job.result || {};
		if (!result.release) throw new Error(_('No release ID was returned. Please check the job status.'));
		return confirmPublish({ id: result.release, warnings: result.warnings || [], reused_warnings: result.reused_warnings || [] },
			function() { return exporting ? hs.download(profile.id) : window.location.reload(); }, exporting);
	});
}
function publicationNotice(profile, review) {
	if (!review) return '';
	let action;
	if (review.kind === 'warnings') action = hs.button(_('Review Warnings'), function() { return buildProfile(profile, false); }, null, true);
	else if (review.kind === 'conversion') action = conversionLink(profile);
	else if (review.kind === 'validation') action = link('profiles', _('Edit Profile'), profile.id);
	else return '';
	return E('div', { 'class': 'alert-message warning' }, [
		E('p', {}, [_('Automatic publication needs review.'), ' ', statusMessage(review.message)]),
		_('Automatic publication resumes when the inputs change.'), ' ', action
	]);
}
function lastUpdate(update, profiles) {
	if (!update) return '—';
	const routes = { direct: _('Direct'), proxy: _('Proxy') };
	const outcomes = { success: _('Succeeded'), failed: _('Failed'), redirect: _('Redirected') };
	const reasons = { route: _('Route setup failed'), request: _('Request failed'), content: _('Invalid subscription content') };
	const states = { manual: _('Manual Only'), unchanged: _('Unchanged'), queued: _('Queued'), published: _('Published'), review: _('Needs Review'), failed: _('Failed'), skipped: _('Skipped'), retry: _('Retry Pending') };
	const apply = { queued: _('Queued'), applied: _('Applied'), stopped: _('Stopped'), failed: _('Failed'), skipped: _('Skipped') };
	const attempts = (update.attempts || []).map(function(a) {
		return [routes[a.route], outcomes[a.outcome], Number.isInteger(a.status) ? 'HTTP ' + a.status : '',
			a.outcome === 'failed' && Object.prototype.hasOwnProperty.call(reasons, a.reason) ? reasons[a.reason] : ''].filter(Boolean).join(' ');
	});
	return E('div', {}, [
		E('div', {}, [hs.time(update.at), update.origin === 'file' ? _('File Import') : _('Subscription Download')].join(' · ')),
		attempts.length ? E('div', {}, attempts.join(' → ')) : '',
		update.error ? E('div', {}, statusMessage(update.error)) : '',
		update.held ? E('div', {}, _('Node update held for confirmation.')) : '',
		update.changes ? E('div', {}, hs.sourceUpdateSummary(update.changes)) : '',
		E('ul', {}, Object.keys(update.profiles || {}).map(function(id) {
			const p = update.profiles[id], profile = profiles.find(function(row) { return row.id === id; });
			return E('li', {}, [profile && profile.name || id, states[p.state] || _('Unknown'), p.release,
				apply[p.apply] ? 'OpenClash · ' + apply[p.apply] : '', statusMessage(p.error),
				p.retention_error ? _('Release cleanup failed: %s').format(statusMessage(p.retention_error)) : ''].filter(Boolean).join(' · '));
		}))
	]);
}

function retentionControl(profile) {
	const keep = E('input', { type: 'number', min: 1, max: 100, step: 1, 'class': 'cbi-input-text',
		value: Number(profile.release_keep) > 0 ? profile.release_keep : '', placeholder: '1–100', 'aria-label': _('Previous Published Releases to Keep') });
	return E('div', {}, [
		E('p', {}, Number(profile.release_keep) > 0 ? _('Future publications keep the active release and %s previous published releases.').format(profile.release_keep) : _('Automatic cleanup is off. Choose how many previous published releases to keep for this cleanup.')),
		E('label', {}, [_('Previous Published Releases to Keep'), ' ', keep]), ' ',
		hs.button(_('Preview Cleanup'), function() {
			const limit = Number(keep.value);
			if (!Number.isInteger(limit) || limit < 1 || limit > 100) throw new Error(_('Enter a whole number from 1 to 100.'));
			return hs.api('retention_preview', { profile: profile.id, keep: limit }).then(function(preview) {
				ui.showModal(_('Release Cleanup'), [
					E('p', {}, _('Keep the active release and %s previous published releases.').format(limit)),
					E('p', {}, _('Releases to remove: %s (%s bytes).').format(preview.count, preview.bytes)),
					E('div', { 'class': 'right' }, [hs.button(_('Cancel'), ui.hideModal), ' ',
						preview.count > 0 && preview.token ? hs.button(_('Confirm Cleanup'), function() {
							return hs.api('prune_releases', { profile: profile.id, keep: limit, token: preview.token }).then(function() { window.location.reload(); });
						}, 'cbi-button-negative', true) : ''])
				]);
			});
		}, null, true)
	]);
}
function quotaCell(s) {
	const q = s.quota || {}, state = s.quota_status || {};
	const has = Object.keys(q).length > 0;
	return E('div', {}, [
		E('div', {}, has ? _('Used ') + bytes(q.upload == null || q.download == null ? null : Number(q.upload || 0) + Number(q.download || 0)) + ' / ' + bytes(q.total) : _('No quota data')),
		E('div', { 'class': 'cbi-section-descr' }, has ? _('Expires: ') + (q.expire == null ? _('Not provided by upstream') : q.expire === 0 ? _('Never expires') : hs.time(q.expire)) : state.can_refresh ? _('Click "Refresh Quota" to fetch the latest data.') : _('Quota query is not configured. Configure it under Subscription Sources.')),
		has ? E('div', { 'class': 'cbi-section-descr' }, (state.stale ? _('Stale · ') : '') + hs.time(state.updated_at || s.cached_at)) : '',
		state.error ? E('div', { 'class': 'cbi-section-descr' }, trMsg(state.error)) : ''
	]);
}

return view.extend({
	load: function() { return Promise.all([hs.api('get_config'), hs.api('status')]); },
	preview: function(profile) {
		const format = E('select', { 'class': 'cbi-input-select', 'aria-label': _('Preview Client Format') }, (profile.formats || []).map(function(f) { return E('option', { value: f }, f); }));
		const output = E('pre', {}, _('Select a format to generate a preview. Sensitive node credentials will be redacted.')), messages = E('p');
		ui.showModal(_('Preview: ') + profile.name, [E('p', {}, [format, ' ', hs.button(_('Generate Preview'), function() {
			return hs.api('preview', { profile: profile.id, format: format.value }).then(function(result) {
				output.textContent = result.content || _('No content available to display.');
				messages.textContent = [].concat(result.errors || [], (result.warnings || []).map(function(w) { return w.message; })).map(function(e) { return trMsg(typeof e === 'string' ? e : e.message); }).join('\n');
			});
		})]), messages, output, E('div', { 'class': 'right' }, hs.button(_('Close'), ui.hideModal))]);
	},
	manage: function(profile, current, data) {
		const self = this;
		ui.showModal(_('Release Management: ') + profile.name, [
			E('p', {}, [hs.button(_('Validate Draft'), function() { return hs.api('validate', { profile: profile.id }).then(function(result) { hs.report(_('Validation Result'), result); }); }), ' ', hs.button(_('View Preview'), function() { self.preview(profile); }), ' ', link('rules', _('Edit Routing Rules'), profile.id)]),
			E('h4', {}, _('Release History')),
			retentionControl(profile),
			hs.table([_('Created At'), _('Release ID'), _('Status'), _('Actions')], (data.releases || []).filter(function(r) { return r.profile === profile.id; }).map(function(r) {
				return [hs.time(r.created_at), r.id, r.published ? _('Published') : r.ever_published ? _('Previously Published') : _('Unpublished'), r.published ? '—' : hs.button(r.ever_published ? _('Roll Back') : _('Publish'), function() {
					if (!r.ever_published) return confirmPublish(r, function() { window.location.reload(); });
					ui.showModal(_('Roll Back Release'), [E('p', {}, _('Rolling back restores the download link to this release. If auto-apply is enabled, OpenClash will also be updated.')), E('div', { 'class': 'right' }, [hs.button(_('Cancel'), ui.hideModal), ' ', hs.button(_('Confirm Rollback'), function() {
						return hs.api('rollback', { release: r.id }).then(function(result) { return finishPublication(result, _('Roll Back OpenClash'), function() { window.location.reload(); }); });
					}, 'cbi-button-positive', true)])]);
				}, null, true)];
			})),
			current.published_release ? E('details', {}, [E('summary', {}, _('OpenClash & Download Management')), E('p', {}, [
				data.openclash && data.openclash.installed && (current.formats || []).indexOf('mihomo') >= 0 ? hs.button(_('Apply Published Release to OpenClash'), function() {
					ui.showModal(_('Apply to OpenClash'), [E('p', {}, _('This will back up and switch the active OpenClash configuration, which may briefly interrupt proxy connections.')), E('div', { 'class': 'right' }, [hs.button(_('Cancel'), ui.hideModal), ' ', hs.button(_('Apply'), function() { return hs.runJob('apply_openclash', { profile: profile.id }, _('Apply to OpenClash')).then(function(result) { return finishApply(result, function() { window.location.reload(); }); }); }, 'cbi-button-positive', true)])]);
				}, null, true) : '', ' ',
				hs.button(_('Rotate Download Token'), function() {
					ui.showModal(_('Rotate Download Token'), [E('p', {}, _('Existing download links and QR codes will be invalidated immediately. Clients must re-import the new subscription URL.')), E('div', { 'class': 'right' }, [hs.button(_('Cancel'), ui.hideModal), ' ', hs.button(_('Confirm Rotation'), function() { return hs.api('rotate_token', { profile: profile.id }).then(function() { return hs.download(profile.id); }); }, 'cbi-button-negative', true)])]);
				}, null, true), ' ',
				hs.button(_('Unpublish'), function() {
					ui.showModal(_('Unpublish'), [E('p', {}, _('Revokes download links while retaining release history and the active OpenClash configuration.')), profile.auto_publish ? E('p', {}, _('Unpublishing also turns off automatic publication for this profile.')) : '', E('div', { 'class': 'right' }, [hs.button(_('Cancel'), ui.hideModal), ' ', hs.button(_('Confirm Unpublish'), function() { return hs.api('unpublish', { profile: profile.id }).then(function() { window.location.reload(); }); }, 'cbi-button-negative', true)])]);
				}, 'cbi-button-negative', true)
			])]) : '',
			E('div', { 'class': 'right' }, hs.button(_('Close'), ui.hideModal))
		]);
	},
	statusContent: function(data) {
		const self = this, state = {};
		(data.profiles || []).forEach(function(p) { state[p.id] = p; });
		return E('div', {}, [
			E('h3', {}, _('Subscription Profiles')),
			(this.config.profiles || []).length ? E('div', {}, this.config.profiles.map(function(p) {
				const current = state[p.id] || {};
				return E('div', { 'class': 'cbi-section' }, [
					E('h4', {}, p.name || p.id),
					E('p', {}, current.published_release ? _('Published · ') + (current.formats || []).join(' / ') + ' · ' + hs.time(current.generated_at) : _('Draft · Unpublished')),
					current.draft_status === 'changed' ? E('p', { 'class': 'alert-message warning' }, _('The draft has unpublished changes. Build and publish to update downloads and OpenClash.')) :
					current.draft_status === 'invalid' ? E('p', { 'class': 'alert-message warning' }, _('The current draft cannot generate all selected formats. Check the configuration and compatibility before publishing.')) : '',
					publicationNotice(p, current.publication_review),
					current.retention_error ? E('p', { 'class': 'alert-message warning' }, _('Release cleanup failed: %s').format(statusMessage(current.retention_error))) : '',
					current.publication_review && current.publication_review.kind === 'conversion' ? '' : compatibilityNotice(p, current),
					E('p', {}, [link('profiles', _('Edit Profile'), p.id), ' ', link('compatibility', _('Compatibility'), p.id), ' ', hs.button(_('Build & Export'), function() {
						return buildProfile(p, true);
					}, 'cbi-button-positive', true), ' ', current.published_release ? hs.button(_('Download / QR Code'), function() { return hs.download(p.id); }) : '', ' ', hs.button(_('Release Management'), function() { self.manage(p, current, data); })])
				]);
			})) : E('p', {}, [_('Add subscription sources first, then create a subscription profile.'), ' ', link('profiles', _('Create Subscription Profile'))]),
			E('h3', {}, _('Subscription Source Status')),
			data.openclash && data.openclash.service_state === 'stopped' && L.hasViewPermission() && (data.sources || []).some(function(s) { return s.cached_at; }) ? hs.openClashStartChoice() : '',
			hs.table([_('Source'), _('Node Cache'), _('Last Node Update'), _('Quota / Expiration'), _('Actions')], (data.sources || []).map(function(s) {
				const names = Object.keys(s.regions || {});
				return [E('div', {}, [E('strong', {}, s.name || s.id), s.schedule ? E('div', {}, hs.sourceSchedule(s.schedule)) : '']),
					E('div', {}, [E('div', {}, s.cached_at ? String(s.nodes || 0) + _(' nodes') : _('Not cached')), E('div', { 'class': 'cbi-section-descr' }, s.error ? statusMessage(s.error) : hs.time(s.cached_at)), s.last_refresh && !s.last_update ? E('div', { 'class': 'cbi-section-descr' }, hs.sourceUpdateSummary(s.last_refresh)) : '', names.length ? E('div', { 'class': 'cbi-section-descr' }, String(names.length) + _(' regions matched')) : '']),
					lastUpdate(s.last_update, self.config.profiles || []), quotaCell(s), E('div', {}, [
					s.pending_drop ? hs.button(_('Review Node Drop'), function() { hs.sourceUpdateResult(s, { pending_drop: s.pending_drop }, ui.hideModal); }) : '', ' ',
					s.quota_status && s.quota_status.can_refresh ? hs.button(_('Refresh Quota'), function() { return hs.runJob('refresh_quota', { source: s.id }, _('Refresh Quota Status')).then(function() { window.location.reload(); }); }, null, true) : '', ' ', link('sources', _('Manage Sources'))
				])];
			})),
			E('details', {}, [E('summary', {}, _('Components & Recent Jobs')), hs.table([_('Component'), _('Status')], [
				['OpenClash', data.openclash && data.openclash.installed ? [data.openclash.service_state === 'stopped' ? _('Stopped') : '', data.openclash.active_config || _('Installed')].filter(Boolean).join(' · ') : _('Not installed')],
				['subconverter', data.converter && data.converter.available ? (data.converter.version || _('Available')) : _('Unavailable')]
			]), hs.table([_('Time'), _('Operation'), _('Status'), _('Details')], (data.jobs || []).slice(0, 8).map(function(j) {
				const result = j.result || {};
				let detail = trMsg(j.error || j.message) || '';
				if (j.kind === 'refresh' && result.changes) detail = hs.sourceUpdateSummary(result.changes);
				if (result.skipped) detail = _('Skipped');
				if (j.kind === 'auto_publish') {
					if (result.unchanged) detail = _('Published output is current.');
					if (result.retry_job) detail = _('Queued');
					if (j.retry_at) detail += ' · ' + _('Retry after %s').format(hs.time(j.retry_at));
					detail = [j.value, result.release || detail].filter(Boolean).join(' · ');
				}
				if (result.openclash_stopped) detail = [detail, _('OpenClash was left stopped.')].filter(Boolean).join(' · ');
				return [hs.time(j.created_at), { refresh: _('Update Nodes'), refresh_quota: _('Refresh Quota'), build: _('Build Release'), auto_publish: _('Automatic Publication'), apply: _('Apply to OpenClash'), start_openclash: _('Start OpenClash'), compare: _('Compatibility Audit') }[j.kind] || j.kind, { queued: _('Queued'), running: _('Running'), completed: _('Completed'), failed: _('Failed') }[j.state] || j.state, detail || '—'];
			}))])
		]);
	},
	render: function(payload) {
		this.config = payload[0].config;
		const self = this, content = E('div', {}, this.statusContent(payload[1]));
		let failures = 0;
		poll.add(function() { return hs.api('status').then(function(data) {
			failures = 0;
			// Keep the user's focus and expanded diagnostics stable while they read or act.
			if (!content.contains(document.activeElement) && !content.querySelector('details[open]')) dom.content(content, self.statusContent(data));
		}).catch(function(error) { if (++failures === 1) hs.notify(error); }); }, 15);
		return content;
	},
	handleSave: null, handleSaveApply: null, handleReset: null
});
