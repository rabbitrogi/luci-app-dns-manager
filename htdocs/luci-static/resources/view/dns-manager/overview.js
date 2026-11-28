'use strict';
'require form';
'require poll';
'require rpc';
'require ui';
'require uci';
'require view';

var callStatus     = rpc.declare({ object: 'dns-manager', method: 'status' });
var callGetCustom  = rpc.declare({ object: 'dns-manager', method: 'get_local_list' });
var callSaveCustom = rpc.declare({ object: 'dns-manager', method: 'save_local_list', params: ['data'] });
var callGenerate   = rpc.declare({ object: 'dns-manager', method: 'generate_rules', params: ['skip_download'] });
var callExtract    = rpc.declare({ object: 'dns-manager', method: 'extract_domains', params: ['count'] });
var callWarmup     = rpc.declare({ object: 'dns-manager', method: 'warmup' });
var callRestartDnp = rpc.declare({ object: 'dns-manager', method: 'restart_dnp' });
var callRestartAgh = rpc.declare({ object: 'dns-manager', method: 'restart_agh' });
var callGetAghCreds = rpc.declare({ object: 'dns-manager', method: 'get_agh_credentials' });

var asText = function(s) {
	return [ String(s == null ? '' : s) ];
};

var isIPv4 = function(s) {
	return /^\d{1,3}(\.\d{1,3}){3}$/.test(s) && s.split('.').every(function(n) { return parseInt(n, 10) <= 255; });
};

var isIPv6 = function(s) {
	return /^[0-9A-Fa-f:.]+$/.test(s) && s.indexOf(':') >= 0;
};

var isPort = function(s) {
	return /^\d{1,5}$/.test(s) && parseInt(s, 10) >= 1 && parseInt(s, 10) <= 65535;
};

// Mirrors dm_parse_resolver in common.sh: IPv4, IPv4:port, bare IPv6, [IPv6] or [IPv6]:port.
var validateResolvers = function(section_id, value) {
	var parts, i, item, host, port, idx;

	if (!value)
		return _('Expecting one or more IP[:port] entries, e.g. 223.5.5.5:53, 223.6.6.6:53');

	parts = String(value).split(',');
	for (i = 0; i < parts.length; i++) {
		item = parts[i].trim();
		if (item === '')
			continue;

		if (item.charAt(0) === '[') {
			if (!/^\[[0-9A-Fa-f:.]+\](:\d{1,5})?$/.test(item))
				return _('Invalid IPv6 address: %s').format(item);

			idx = item.indexOf(']');
			host = item.slice(1, idx);
			port = item.slice(idx + 1).replace(/^:/, '');
			if (!isIPv6(host))
				return _('Invalid IPv6 address: %s').format(item);
			if (port !== '' && !isPort(port))
				return _('Invalid port: %s').format(item);
			continue;
		}

		idx = item.indexOf(':');
		host = (idx < 0) ? item : item.slice(0, idx);
		port = (idx < 0) ? '' : item.slice(idx + 1);
		if (isIPv4(host)) {
			if (port !== '' && !isPort(port))
				return _('Invalid port: %s').format(item);
		}
		else if (!isIPv6(item)) {
			return _('Invalid IP address: %s').format(item);
		}
	}

	return true;
};

var validateUrl = function(section_id, value) {
	if (!value || !/^https?:\/\/\S+$/.test(value))
		return _('Enter a http:// or https:// URL');

	return true;
};

var validateRange = function(max) {
	return function(section_id, value) {
		var n = parseInt(value, 10);
		if (isNaN(n) || n < 1 || n > max)
			return _('Expecting a number between 1 and %d').format(max);

		return true;
	};
};

return view.extend({
	load: function() {
		return Promise.all([
			uci.load('dns-manager'),
			L.resolveDefault(callGetCustom(), { data: '' })
		]);
	},

	render: function(data) {
		var self = this;
		this.customContent = (data[1] && data[1].data) || '';
		this._orig = {
			china_dns: uci.get('dns-manager', 'main', 'china_dns') || '',
			chinalist_url: uci.get('dns-manager', 'main', 'chinalist_url') || ''
		};
		this.topCount = uci.get('dns-manager', 'main', 'top_domains_count') || '300';

		var m = new form.Map('dns-manager', _('DNS Manager'),
			_('dnscrypt-proxy forwarding + AdGuardHome + cache warmup'));

		var s = m.section(form.NamedSection, 'main', 'dns-manager', _('Basic Settings'));
		s.anonymous = true;
		s.addremove = false;

		var o;

		o = s.option(form.Value, 'china_dns', _('China DNS'),
			_('Comma separated IP[:port] list. Queries for domains in the China list go there. ISP-assigned DNS (from PPPoE/DHCP) is never used unless you list it here on purpose; carriers often drop non-A queries (TXT, HTTPS/TYPE65). AdGuardHome reaches dnscrypt-proxy over TCP, so forwarded queries use TCP too: every server must answer on TCP/53 (119.29.29.29 does not from many networks).'));
		o.validate = validateResolvers;

		o = s.option(form.Value, 'chinalist_url', _('Chinalist URL'));
		o.validate = validateUrl;

		o = s.option(form.Value, 'top_domains_count', _('Top Domains Count'));
		o.datatype = 'uinteger';
		o.validate = validateRange(5000);

		o = s.option(form.Value, 'warmup_batch', _('Warmup Batch Size'));
		o.datatype = 'uinteger';
		o.validate = validateRange(500);

		s.option(form.Flag, 'warmup_enabled', _('Enable Boot Warmup'));

		s.option(form.Flag, 'local_names', _('Resolve LAN Host Names'),
			_('AdGuardHome answers for this router, its DHCP clients and /etc/hosts. Unknown names under the local domain stay inside the LAN.'));

		return Promise.resolve(m.render()).then(function(mapEl) {
			var statusEl = self.buildStatus();
			var actionEl = self.buildActions(self.topCount);
			var customEl = self.buildCustomDomains(self.customContent);

			self.pollFn = function() {
				if (!document.body.contains(statusEl)) {
					// Only stop once the view had been mounted: LuCI starts polling synchronously,
					// before the returned element tree is attached to the document.
					if (self._statusMounted)
						poll.remove(self.pollFn);
					return Promise.resolve();
				}
				self._statusMounted = true;
				return callStatus().then(function(res) {
					self.setDot('dm-dnp', res.dnp);
					self.setDot('dm-agh', res.agh);
					self.setRules(res);
				}).catch(function() {});
			};
			setTimeout(function() { poll.add(self.pollFn, 5); }, 0);

			return E('div', {}, [statusEl, actionEl, customEl, mapEl]);
		});
	},

	buildCustomDomains: function(content) {
		var wrap = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, asText(_('Custom China Domains'))),
			E('div', { 'class': 'cbi-section-descr' },
				asText(_('One domain per line. Merged with the downloaded chinalist on update.'))),
			E('p', {}, E('textarea', {
				'id': 'sys-custom-domains',
				'class': 'cbi-input-textarea',
				'style': 'width:100%',
				'rows': 10,
				'spellcheck': 'false',
				'wrap': 'off'
			}, asText(content || '')))
		]);

		var saveStatus = E('span', { 'style': 'margin-left:8px;font-size:13px' });
		var saveBtn = E('button', {
			'class': 'cbi-button cbi-button-save',
			'style': 'margin-bottom:10px',
			'click': function(ev) {
				var b = ev.currentTarget;
				var ta = document.getElementById('sys-custom-domains');
				if (!ta)
					return;

				var value = (ta.value || '').replace(/\r\n/g, '\n');
				b.disabled = true;
				b.textContent = _('Saving...');
				callSaveCustom(value).then(function(res) {
					var code = (res && res.code != null) ? res.code : 0;
					var notes = ((res && res.stdout) || '').split('\n').filter(function(l) {
						return /^(Warning|Error):/.test(l);
					}).join(' ');

					var msg = code === 0 ? (_('Saved') + (notes ? ' - ' + notes : '')) : (_('Error: ') + (notes || _('failed')));

					b.disabled = false;
					b.textContent = _('Save Custom Domains');
					ta.value = value;
					saveStatus.innerHTML = '';
					saveStatus.appendChild(E('span', { 'style': 'color:' + (code === 0 ? 'green' : 'red') }, asText(msg)));
					setTimeout(function() { saveStatus.innerHTML = ''; }, 15000);
				}).catch(function(err) {
					b.disabled = false;
					b.textContent = _('Save Custom Domains');
					saveStatus.innerHTML = '';
					saveStatus.appendChild(E('span', { 'style': 'color:red' },
						asText(_('Error: ') + (err.message || err))));
				});
			}
		}, asText(_('Save Custom Domains')));

		wrap.insertBefore(E('p', { 'style': 'margin-bottom:0' }, [saveBtn, saveStatus]),
			wrap.lastChild);
		return wrap;
	},

	handleSave: function(ev) {
		var tasks = [];
		document.querySelectorAll('.cbi-map').forEach(function(map) {
			tasks.push(DOM.callClassMethod(map, 'save'));
		});
		return Promise.all(tasks);
	},

	handleSaveApply: function(ev, mode) {
		var self = this;
		return this.handleSave(ev).then(function() {
			return ui.changes.apply(mode == '0');
		}).then(function() {
			var keys = ['china_dns', 'chinalist_url'];
			var changed = keys.some(function(k) {
				return (uci.get('dns-manager', 'main', k) || '') !== (self._orig[k] || '');
			});
			if (!changed)
				return;

			ui.addTimeLimitedNotification(null,
				E('p', {}, asText(_('DNS settings changed - regenerating forwarding rules from cached domain list...'))),
				4000, 'info');

			return callGenerate(1).then(function(res) {
				var msg = ((res && res.stdout) || _('Done')).trim().replace(/\n/g, ' | ');
				ui.addTimeLimitedNotification(null, E('p', {}, asText(msg)), 8000,
					(res && res.code === 0) ? 'info' : 'warning');
				keys.forEach(function(k) { self._orig[k] = uci.get('dns-manager', 'main', k) || ''; });
			}).catch(function(err) {
				ui.addTimeLimitedNotification(null,
					E('p', {}, asText(_('Rule regeneration failed: ') + (err.message || err))), 8000, 'error');
			});
		});
	},

	handleReset: function(ev) {
		var tasks = [];
		document.querySelectorAll('.cbi-map').forEach(function(map) {
			tasks.push(DOM.callClassMethod(map, 'reset'));
		});
		var ta = document.getElementById('sys-custom-domains');
		if (ta)
			ta.value = this.customContent || '';
		return Promise.all(tasks);
	},

	setDot: function(id, running) {
		var e = document.getElementById(id);
		if (!e)
			return;
		e.innerHTML = '';
		e.appendChild(E('span', { 'class': 'dm-d ' + (running ? 'dm-g' : 'dm-r') }));
		e.appendChild(E('b', {}, asText(running ? 'RUNNING' : 'STOPPED')));
	},

	setRules: function(res) {
		var e = document.getElementById('dm-rules');
		if (e) {
			e.innerHTML = '';
			e.appendChild(E('b', {}, asText(res.rules || 0)));
			e.appendChild(document.createTextNode(' ' + _('rules')));
		}

		var norm = function(s) { return String(s || '').replace(/\s+/g, ''); };
		var applied = String(res.rules_dns || '');
		var cur = uci.get('dns-manager', 'main', 'china_dns') || '';
		var e2 = document.getElementById('dm-rules-dns');
		if (e2) {
			e2.innerHTML = '';
			e2.appendChild(E('span', { 'style': 'font-size:12px;word-break:break-all' },
				asText(_('Upstream: ') + (applied || '—'))));
			if (applied && cur && norm(applied) !== norm(cur))
				e2.appendChild(E('div', { 'style': 'color:#f44336;font-size:12px' },
					asText(_('Differs from saved China DNS - Save & Apply regenerates the rules.'))));
		}

		var box = document.getElementById('dm-check');
		if (box) {
			box.innerHTML = '';
			String(res.check_details || '').split('|').forEach(function(line) {
				if (!line)
					return;
				var bad = line.indexOf('[FAIL]') === 0;
				box.appendChild(E('div', { 'style': 'font-size:12px;color:' + (bad ? '#f44336' : '#ff9800') },
					asText(line)));
			});
			if (res.check_fail === 0 && res.check_warn === 0)
				box.appendChild(E('div', { 'style': 'font-size:12px;color:green' }, asText(_('All checks passed'))));
		}

		var hint = document.getElementById('dm-agh-pass');
		if (hint) {
			hint.innerHTML = '';
			if (res.agh_password_stored)
				hint.appendChild(E('p', { 'style': 'font-size:12px' },
					asText(_('AdGuardHome admin password is stored in /etc/dns-manager/agh.password (readable by root only).'))));
		}
	},

	buildStatus: function() {
		var el = E('div', { 'class': 'cbi-section' });
		el.appendChild(E('style',
			'.dm-s{display:flex;gap:12px;flex-wrap:wrap;margin:8px 0}' +
			'.dm-c{border:1px solid #ccc;border-radius:4px;padding:8px 16px;min-width:160px}' +
			'.dm-c h4{margin:0 0 3px}' +
			'.dm-d{display:inline-block;width:10px;height:10px;border-radius:50%;margin-right:4px}' +
			'.dm-g{background:#4caf50}.dm-r{background:#f44336}' +
			'.dm-b{margin:10px 0;display:flex;gap:8px;flex-wrap:wrap}' +
			'.dm-cred{display:flex;flex-wrap:wrap;align-items:center;gap:4px 16px;margin:0 0 9px}' +
			'.dm-cred label{display:inline-flex;align-items:center;gap:6px}' +
			'.dm-cred input{font-family:var(--font-mono,monospace)}' +
			'@media screen and (max-device-width:600px){.dm-cred label{flex:1 1 100%;flex-direction:column;align-items:stretch;gap:0}.dm-cred input{width:auto;min-width:0}}'));
		el.appendChild(E('h3', {}, asText(_('Service Status'))));
		el.appendChild(E('div', { 'class': 'dm-s' }, [
			E('div', { 'class': 'dm-c' }, [
				E('h4', {}, asText('dnscrypt-proxy')),
				E('p', { 'id': 'dm-dnp' }, [E('em', {}, asText(_('Loading...')))])
			]),
			E('div', { 'class': 'dm-c' }, [
				E('h4', {}, asText('AdGuardHome')),
				E('p', { 'id': 'dm-agh' }, [E('em', {}, asText(_('Loading...')))])
			]),
			E('div', { 'class': 'dm-c' }, [
				E('h4', {}, asText(_('Forwarding Rules'))),
				E('p', { 'id': 'dm-rules' }, [E('em', {}, asText(_('Loading...')))]),
				E('p', { 'id': 'dm-rules-dns', 'style': 'margin:0' }, [])
			])
		]));
		var row = E('div', { 'class': 'dm-b' });
		row.appendChild(this.rpcBtn(_('Restart dnscrypt-proxy'), callRestartDnp));
		row.appendChild(this.rpcBtn(_('Restart AdGuardHome'), callRestartAgh));
		el.appendChild(row);
		el.appendChild(E('h4', { 'style': 'margin:12px 0 2px' }, asText(_('Self-check'))));
		el.appendChild(E('div', { 'id': 'dm-check' }, [E('em', {}, asText(_('Loading...')))]));
		el.appendChild(E('div', { 'id': 'dm-agh-pass' }, []));
		return el;
	},

	buildActions: function(topCount) {
		var el = E('div', { 'class': 'cbi-section' });
		el.appendChild(E('h3', {}, asText(_('Domain List & Cache'))));
		var row = E('div', { 'class': 'dm-b' });
		row.appendChild(this.rpcBtn(_('Update Domain List'), callGenerate));
		row.appendChild(this.rpcBtn(_('Extract Top Domains'), function() { return callExtract(topCount); }));
		row.appendChild(this.rpcBtn(_('Warmup Cache Now'), callWarmup));
		el.appendChild(row);

		var host = window.location.hostname;
		var url = 'http://' + host + ':3000';
		var secure = window.location.protocol === 'https:';
		el.appendChild(E('h3', {}, asText(_('AdGuardHome'))));
		var linkEl = E('p', {}, [E('span', {}, asText(_('Web UI: '))), E('a', { href: url, target: '_blank' }, asText(url))]);
		el.appendChild(linkEl);
		this.loadCredentials(el, linkEl);
		if (secure) {
			el.appendChild(E('p', { 'style': 'font-size:12px;color:#ff9800' },
				asText(_('LuCI is served over HTTPS: the embedded AdGuardHome view (plain HTTP) is blocked by the browser, use the link above.'))));
		}
		else {
			var frame = E('iframe', {
				'id': 'dm-agh-frame',
				'data-src': url,
				'style': 'width:100%;height:600px;border:1px solid #ccc;display:none;margin-top:6px'
			});
			el.appendChild(E('button', {
				'class': 'cbi-button cbi-button-action',
				'click': function() {
					if (!frame.hasAttribute('src'))
						frame.src = frame.getAttribute('data-src');
					frame.style.display = frame.style.display === 'none' ? 'block' : 'none';
				}
			}, asText(_('Toggle Embedded View'))));
			el.appendChild(frame);
		}
		return el;
	},

	// Write-only RPC, fetched once (never polled): the row is rendered only for sessions it is granted to.
	loadCredentials: function(section, after) {
		callGetAghCreds().then(function(res) {
			if (res == null || typeof res != 'object')
				return;

			var user = res.username, pass = res.password;
			if (typeof user != 'string' || typeof pass != 'string' || !user || !pass)
				return;

			var field = function(id, label, value) {
				return E('label', {}, [ asText(label), E('input', {
					'id': id,
					'type': 'text',
					'class': 'cbi-input-text',
					'readonly': 'readonly',
					'value': value,
					'click': function(ev) { ev.currentTarget.select(); }
				}) ]);
			};

			section.insertBefore(E('div', { 'id': 'dm-agh-cred', 'class': 'dm-cred' }, [
				field('dm-agh-user', _('Username'), user),
				field('dm-agh-passwd', _('Password'), pass)
			]), after.nextSibling);
		}).catch(function() {});
	},

	rpcBtn: function(label, fn) {
		var status = E('span', { 'style': 'margin-left:8px;font-size:13px' });
		var btn = E('button', {
			'class': 'cbi-button cbi-button-positive',
			'click': function(ev) {
				var b = ev.currentTarget;
				b.disabled = true;
				b.textContent = _('Running...');
				status.innerHTML = '';
				status.appendChild(E('em', { 'style': 'color:#888' }, asText(_('Please wait...'))));
				fn().then(function(res) {
					var msg = ((res && res.stdout) || '').trim() || _('Done');
					var code = (res && res.code != null) ? res.code : 0;
					b.disabled = false;
					b.textContent = label;
					status.innerHTML = '';
					status.appendChild(E('span', { 'style': 'color:' + (code === 0 ? 'green' : 'red') },
						asText(msg.replace(/\n/g, ' '))));
					setTimeout(function() { status.innerHTML = ''; }, 15000);
				}).catch(function(err) {
					b.disabled = false;
					b.textContent = label;
					status.innerHTML = '';
					status.appendChild(E('span', { 'style': 'color:red' },
						asText(_('Error: ') + (err.message || err))));
				});
			}
		}, asText(label));
		var wrap = E('span', { 'style': 'white-space:nowrap' });
		wrap.appendChild(btn);
		wrap.appendChild(status);
		return wrap;
	}
});
