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
var callSetup      = rpc.declare({ object: 'dns-manager', method: 'setup' });

var MODE_AGH = 'agh';
var MODE_SPLIT = 'dnssplitter-ng';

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
			chinalist_url: uci.get('dns-manager', 'main', 'chinalist_url') || '',
			split_mode: uci.get('dns-manager', 'main', 'split_mode') || MODE_SPLIT
		};
		this.topCount = uci.get('dns-manager', 'main', 'top_domains_count') || '300';
		this.splitMode = this._orig.split_mode;

		var m = new form.Map('dns-manager', _('DNS Manager'),
			_('AdGuardHome split routing + dnscrypt-proxy encrypted upstream + cache warmup'));

		var s = m.section(form.NamedSection, 'main', 'dns-manager', _('Basic Settings'));
		s.anonymous = true;
		s.addremove = false;

		var o;

		o = s.option(form.ListOption, 'split_mode', _('Routing Mode'),
			_('Who does the China split. AdGuardHome (agh): AdGuardHome routes by domain name from its China upstream file. dnssplitter-ng: the dnssplitter-ng package does the split and AdGuardHome sends everything to it; needs the dnssplitter-ng package and the China list is configured there. Switching the mode reconfigures AdGuardHome on Save & Apply.'));
		o.value(MODE_AGH, _('AdGuardHome (per-domain upstream file)'));
		o.value(MODE_SPLIT, _('dnssplitter-ng (mosdns forwarder)'));
		o.optional = false;
		o.rmempty = false;
		// An unset option is plan B; make the form say so, so the depends() below match.
		o.cfgvalue = function(section_id) {
			return uci.get('dns-manager', section_id, 'split_mode') || MODE_SPLIT;
		};

		o = s.option(form.Value, 'china_dns', _('China DNS'),
			_('Comma separated IP[:port] list. Queries for domains in the China list go there over TCP, one upstream entry per domain and server. ISP-assigned DNS (from PPPoE/DHCP) is never used unless you list it here on purpose. AdGuardHome asks these servers over TCP: its UDP upstreams drop answers larger than the client asks for (AdguardTeam/dnsproxy#524), and the China resolvers send such answers. Every server must answer on TCP/53 (119.29.29.29 does not from many networks). Only used in AdGuardHome mode; dnssplitter-ng has its own china_dns.'));
		o.validate = validateResolvers;
		o.depends('split_mode', MODE_AGH);

		o = s.option(form.Value, 'chinalist_url', _('Chinalist URL'),
			_('Only used in AdGuardHome mode; dnssplitter-ng downloads its own list.'));
		o.validate = validateUrl;
		o.depends('split_mode', MODE_AGH);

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
					self.setMode(res);
					self.setRules(res);
				}).catch(function() {});
			};
			setTimeout(function() { poll.add(self.pollFn, 5); }, 0);

			return E('div', {}, [statusEl, actionEl, customEl, mapEl]);
		});
	},

	buildCustomDomains: function(content) {
		var wrap = E('div', { 'class': 'cbi-section', 'id': 'dm-custom' }, [
			E('h3', {}, asText(_('Custom China Domains'))),
			E('p', { 'id': 'dm-custom-hint', 'style': 'display:none' }, [
				E('span', {}, asText(_('In this mode the China list is configured in dnssplitter-ng.'))),
				E('span', { 'id': 'dm-custom-link' }, [])
			]),
			E('div', { 'class': 'cbi-section-descr', 'id': 'dm-custom-descr' },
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
			'id': 'dm-custom-save',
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

		wrap.insertBefore(E('p', { 'id': 'dm-custom-btnrow', 'style': 'margin-bottom:0' }, [saveBtn, saveStatus]),
			wrap.lastChild);
		this.applyCustomMode(this.splitMode, false);
		return wrap;
	},

	// Plan C: the China list lives in dnssplitter-ng, so the editor goes away behind a hint.
	applyCustomMode: function(mode, hasLuci) {
		var planC = (mode === MODE_SPLIT);
		var show = function(id, on) {
			var e = document.getElementById(id);
			if (e)
				e.style.display = on ? '' : 'none';
		};
		show('dm-custom-descr', !planC);
		show('sys-custom-domains', !planC);
		show('dm-custom-btnrow', !planC);
		var hint = document.getElementById('dm-custom-hint');
		if (hint) {
			hint.style.display = planC ? '' : 'none';
			var link = document.getElementById('dm-custom-link');
			if (link) {
				link.innerHTML = '';
				if (hasLuci)
					link.appendChild(E('a', { 'href': L.url('admin', 'services', 'dnssplitter-ng'), 'style': 'margin-left:8px' },
						asText(_('Open dnssplitter-ng'))));
			}
		}
	},

	// Driven by the status poll: the mode in effect on the router (not the unsaved form value).
	setMode: function(res) {
		var mode = res.split_mode || MODE_SPLIT;
		var e = document.getElementById('dm-mode');
		if (e) {
			e.innerHTML = '';
			e.appendChild(E('b', {}, asText(mode === MODE_SPLIT ? _('dnssplitter-ng') : _('AdGuardHome'))));
		}
		var h = document.getElementById('dm-rules-title');
		if (h) {
			h.innerHTML = '';
			h.appendChild(document.createTextNode(mode === MODE_SPLIT ? _('dnssplitter-ng') : _('China Upstreams')));
		}
		this.applyCustomMode(mode, res.has_dnssplitter_luci === true);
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
			if ((uci.get('dns-manager', 'main', 'split_mode') || MODE_SPLIT) !== self._orig.split_mode)
				return self.switchMode();

			var keys = ['china_dns', 'chinalist_url'];
			var changed = keys.some(function(k) {
				return (uci.get('dns-manager', 'main', k) || '') !== (self._orig[k] || '');
			});
			if (!changed)
				return;

			ui.addTimeLimitedNotification(null,
				E('p', {}, asText(_('DNS settings changed - regenerating the China upstreams from the cached domain list...'))),
				4000, 'info');

			return callGenerate(1).then(function(res) {
				var msg = ((res && res.stdout) || _('Done')).trim().replace(/\n/g, ' | ');
				ui.addTimeLimitedNotification(null, E('p', {}, asText(msg)), 8000,
					(res && res.code === 0) ? 'info' : 'warning');
				keys.forEach(function(k) { self._orig[k] = uci.get('dns-manager', 'main', k) || ''; });
			}).catch(function(err) {
				ui.addTimeLimitedNotification(null,
					E('p', {}, asText(_('Upstream regeneration failed: ') + (err.message || err))), 8000, 'error');
			});
		});
	},

	// A mode switch runs the whole setup (dns-manager setup): it starts dnssplitter-ng
	// when needed, reconfigures AdGuardHome for the new mode and retires the old files.
	switchMode: function() {
		var self = this;
		var mode = uci.get('dns-manager', 'main', 'split_mode') || MODE_SPLIT;
		ui.addTimeLimitedNotification(null,
			E('p', {}, asText(mode === MODE_SPLIT
				? _('Routing mode changed - reconfiguring AdGuardHome for dnssplitter-ng...')
				: _('Routing mode changed - reconfiguring AdGuardHome for per-domain routing...'))),
			4000, 'info');

		return callSetup().then(function(res) {
			var msg = ((res && res.stdout) || _('Done')).trim().replace(/\n/g, ' | ');
			ui.addTimeLimitedNotification(null, E('p', {}, asText(msg)), 8000,
				(res && res.code === 0) ? 'info' : 'warning');
			self._orig.split_mode = mode;
		}).catch(function(err) {
			ui.addTimeLimitedNotification(null,
				E('p', {}, asText(_('Mode switch failed: ') + (err.message || err))), 8000, 'error');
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
		var planC = (res.split_mode === MODE_SPLIT);
		var e = document.getElementById('dm-rules');
		if (e) {
			e.innerHTML = '';
			e.appendChild(E('b', {}, asText(res.rules || 0)));
			e.appendChild(document.createTextNode(' ' + _('domains')));
		}

		var norm = function(s) { return String(s || '').replace(/\s+/g, ''); };
		var applied = String(res.rules_dns || '');
		var cur = uci.get('dns-manager', 'main', 'china_dns') || '';
		var e2 = document.getElementById('dm-rules-dns');
		if (e2) {
			e2.innerHTML = '';
			if (planC) {
				var svc = res.split_running ? 'RUNNING' : 'STOPPED';
				e2.appendChild(E('span', { 'style': 'font-size:12px;word-break:break-all' },
					asText(_('dnssplitter-ng: ') + svc + (res.split_list_date ? ' | ' + res.split_list_date : ''))));
				if (res.split_installed === false)
					e2.appendChild(E('div', { 'style': 'color:#f44336;font-size:12px' },
						asText(_('The dnssplitter-ng package is not installed.'))));
			}
			else {
				e2.appendChild(E('span', { 'style': 'font-size:12px;word-break:break-all' },
					asText(_('Upstream: ') + (applied || '—'))));
				if (applied && cur && norm(applied) !== norm(cur))
					e2.appendChild(E('div', { 'style': 'color:#f44336;font-size:12px' },
						asText(_('Differs from saved China DNS - Save & Apply regenerates the upstreams.'))));
			}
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
			'.dm-b{margin:10px 0;display:flex;gap:8px;flex-wrap:wrap}'));
		el.appendChild(E('h3', {}, asText(_('Service Status'))));
		var modeRow = E('p', { 'style': 'margin:0 0 6px' }, [
			E('span', {}, asText(_('Routing mode: '))),
			E('span', { 'id': 'dm-mode' }, [E('em', {}, asText(_('Loading...')))])
		]);
		el.appendChild(modeRow);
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
				E('h4', { 'id': 'dm-rules-title' }, asText(_('China Upstreams'))),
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
		el.appendChild(E('h3', {}, asText(_('AdGuardHome'))));
		el.appendChild(E('p', {}, [E('span', {}, asText(_('Web UI: '))), E('a', { href: url, target: '_blank', 'rel': 'noopener' }, asText(url))]));
		el.appendChild(E('p', { 'style': 'margin:0 0 6px' },
			asText(_('The button opens AdGuardHome in a new tab and signs you in with the password stored on this router.'))));
		el.appendChild(E('button', {
			'class': 'cbi-button cbi-button-positive',
			'click': function() {
				window.open(L.url('admin', 'services', 'dns-manager', 'agh'), '_blank', 'noopener');
			}
		}, asText(_('Open AdGuardHome'))));
		return el;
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
