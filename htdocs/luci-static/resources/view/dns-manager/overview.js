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
var callReloadSplit = rpc.declare({ object: 'dns-manager', method: 'reload_split' });
var callSetup      = rpc.declare({ object: 'dns-manager', method: 'setup' });
var callApplyPreset = rpc.declare({ object: 'dns-manager', method: 'apply_preset', params: ['preset', 'host'] });

var MODE_AGH = 'agh';
var MODE_SPLIT = 'dnssplitter-ng';
var PRESET_UNICOM = 'beijing-unicom';
var PRESET_MOBILE = 'beijing-mobile';
var PRESET_CUSTOM = 'custom-intranet';
// Mirrors DM_DEFAULT_URL in common.sh: configs written before the option existed have none.
var DEFAULT_CHINALIST_URL = 'https://raw.githubusercontent.com/pexcn/daily/gh-pages/chinalist/chinalist.txt';

var asText = function(s) {
	return [ String(s == null ? '' : s) ];
};

// A multi-label hostname label check shared by the preset host and the
// scheme-form upstream entries.  minLabels 2 for public dedicated endpoints,
// 1 where an intranet resolver may be a single label.
var hostnameOk = function(s, minLabels) {
	if (!/^[A-Za-z0-9.-]+$/.test(s) || s.charAt(0) === '.' || /\.$|\.\./.test(s) || s.length > 253)
		return false;
	var labels = s.split('.');
	if (labels.length < minLabels)
		return false;

	return labels.every(function(l) {
		return l.length > 0 && l.length <= 63 && l.charAt(0) !== '-' && l.charAt(l.length - 1) !== '-';
	});
};

// Mirrors preset_check_host in the rpcd backend: a bare multi-label hostname,
// no scheme, port, path or spaces, not an IP literal.
var isValidPresetHost = function(s) {
	return hostnameOk(s, 2) && !isIPv4(s);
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

// Mirrors dm_parse_resolver in common.sh: IPv4, IPv4:port, bare IPv6, [IPv6] or
// [IPv6]:port, plus the tcp:// tls:// https:// scheme forms dnssplitter-ng
// documents for its china_dns.
var validateResolvers = function(section_id, value) {
	var parts, i, item, host, port, idx, m, mb, scheme, hp, hpHost, hpPort, ci;

	if (!value)
		return _('Expecting one or more IP[:port] entries, e.g. 223.5.5.5:53, 223.6.6.6:53');

	parts = String(value).split(',');
	for (i = 0; i < parts.length; i++) {
		item = parts[i].trim();
		if (item === '')
			continue;

		// scheme://host[:port][/path] entries: dnssplitter-ng/mosdns pass tcp://,
		// tls:// and https:// upstreams through as-is, and a preset stores its
		// dedicated host in exactly these forms.
		m = /^([a-z]+):\/\/([^/]+)(\/.*)?$/i.exec(item);
		if (m) {
			scheme = m[1].toLowerCase();
			if (scheme !== 'tcp' && scheme !== 'tls' && scheme !== 'https')
				return _('Invalid upstream entry: %s').format(item);

			hp = m[2];
			if (hp.charAt(0) === '[') {
				mb = /^\[([0-9A-Fa-f:.]+)\](?::(\d{1,5}))?$/.exec(hp);
				if (!mb || !isIPv6(mb[1]))
					return _('Invalid upstream entry: %s').format(item);
			}
			else {
				ci = hp.indexOf(':');
				if (ci < 0) {
					hpHost = hp;
					hpPort = '';
				}
				else {
					// a bare IPv6 has several colons and no port
					if (hp.indexOf(':', ci + 1) >= 0)
						return _('Invalid upstream entry: %s').format(item);
					hpHost = hp.slice(0, ci);
					hpPort = hp.slice(ci + 1);
				}
				if (!isIPv4(hpHost) && !hostnameOk(hpHost, 1))
					return _('Invalid upstream entry: %s').format(item);
				if (hpPort !== '' && !isPort(hpPort))
					return _('Invalid upstream entry: %s').format(item);
			}
			continue;
		}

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

// Mirrors preset_check_host in the rpcd backend: a bare multi-label hostname,
// no scheme, port, path or spaces, not an IP literal.
var isValidPresetHost = function(s) {
	if (!/^[A-Za-z0-9.-]+$/.test(s))
		return false;
	if (s.charAt(0) === '.' || /\.$|\.\./.test(s))
		return false;
	if (isIPv4(s))
		return false;
	if (s.indexOf('.') < 0 || s.length > 253)
		return false;

	return s.split('.').every(function(l) {
		return l.length > 0 && l.length <= 63 && l.charAt(0) !== '-' && l.charAt(l.length - 1) !== '-';
	});
};

return view.extend({
	load: function() {
		return Promise.all([
			uci.load('dns-manager').then(function() {
				// The engine's config does not exist when that package is not installed;
				// the China DNS field then keeps using this package's own option.
				return uci.load('dnssplitter-ng').catch(function() {});
			}),
			L.resolveDefault(callGetCustom(), { data: '' })
		]);
	},

	render: function(data) {
		var self = this;
		this.customContent = (data[1] && data[1].data) || '';
		var mode = uci.get('dns-manager', 'main', 'split_mode') || MODE_SPLIT;
		this._orig = {
			china_dns: this.chinaDnsGet(mode),
			chinalist_url: uci.get('dns-manager', 'main', 'chinalist_url') || DEFAULT_CHINALIST_URL,
			split_mode: mode
		};
		this.topCount = uci.get('dns-manager', 'main', 'top_domains_count') || '300';
		this.splitMode = this._orig.split_mode;
		// 'preset' is this app's own option; 'dns_failover_profile' is written by
		// the customization layer's uci-defaults, so show whichever is present.
		this.activePreset = uci.get('dns-manager', 'main', 'preset')
			|| uci.get('dns-manager', 'main', 'dns_failover_profile') || '';

		var m = new form.Map('dns-manager', _('DNS Manager'),
			_('AdGuardHome split routing + dnscrypt-proxy encrypted upstream + cache warmup'));

		var s = m.section(form.NamedSection, 'main', 'dns-manager', _('Basic Settings'));
		s.anonymous = true;
		s.addremove = false;

		var o;

		o = s.option(form.ListValue, 'split_mode', _('Routing Mode'),
			_('Who does the China split. AdGuardHome (agh): AdGuardHome routes by domain name from its China upstream file. dnssplitter-ng: the dnssplitter-ng package does the split and AdGuardHome sends everything to it; needs the dnssplitter-ng package and the China list is configured there. Switching the mode reconfigures AdGuardHome on Save & Apply.'));
		o.value(MODE_AGH, _('AdGuardHome (per-domain upstream file)'));
		o.value(MODE_SPLIT, _('dnssplitter-ng (mosdns forwarder)'));
		o.optional = false;
		o.rmempty = false;
		// An unset option means the default, plan C; make the form say so explicitly.
		o.cfgvalue = function(section_id) {
			return uci.get('dns-manager', section_id, 'split_mode') || MODE_SPLIT;
		};

		var modeOpt = o;

		o = s.option(form.Value, 'china_dns', _('China DNS'),
		_('Comma separated IP[:port] list for the domains in the China list, used in both routing modes. ISP-assigned DNS (from PPPoE/DHCP) is never used unless you list it here on purpose (a company DNS, for example). AdGuardHome mode: one upstream entry per domain and server, asked over TCP (its UDP upstreams drop answers larger than the client asks for, AdguardTeam/dnsproxy#524), so every server must answer on TCP/53 (119.29.29.29 does not from many networks). dnssplitter-ng mode: saved as that package\'s china_dns, queried over UDP, and its service is reloaded. Encrypted forms are also accepted: tcp://host[:port], tls://host[:port] and https://host[:port][/path].'));
		o.validate = validateResolvers;
		o.cfgvalue = L.bind(function(section_id) {
			return this.chinaDnsGet(uci.get('dns-manager', section_id, 'split_mode') || MODE_SPLIT);
		}, this);
		o.write = L.bind(function(section_id, value) {
			// The mode being saved decides the store: the engine owns the resolvers in
			// plan C, this package in plan B.  Reading the dropdown (not the committed
			// value) keeps the typed value when the same save switches the mode.
			if (modeOpt.formvalue(section_id) === MODE_SPLIT && this.splitConfigured())
				uci.set('dnssplitter-ng', 'main', 'china_dns', value);
			else
				uci.set('dns-manager', section_id, 'china_dns', value);
		}, this);

		o = s.option(form.Value, 'chinalist_url', _('Chinalist URL'),
			_('Only used in AdGuardHome mode; dnssplitter-ng downloads its own list.'));
		o.validate = validateUrl;
		o.depends('split_mode', MODE_AGH);
		o.cfgvalue = function(section_id) {
			return uci.get('dns-manager', section_id, 'chinalist_url') || DEFAULT_CHINALIST_URL;
		};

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
			var presetEl = self.buildPresets();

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

			return E('div', {}, [statusEl, actionEl, customEl, presetEl, mapEl]);
		});
	},

	buildCustomDomains: function(content) {
		var wrap = E('div', { 'class': 'cbi-section', 'id': 'dm-custom' }, [
			E('h3', {}, asText(_('Custom China Domains'))),
			E('div', { 'class': 'cbi-section-descr', 'id': 'dm-custom-descr' },
				asText(_('One domain per line. Merged with the downloaded chinalist on update.'))),
			// Soft wrap: long comments and domains fold inside the card instead of
			// scrolling out of view (wrap="off" is what clipped them).
			E('p', {}, E('textarea', {
				'id': 'sys-custom-domains',
				'class': 'cbi-input-textarea',
				'style': 'width:100%;overflow-wrap:anywhere',
				'rows': 10,
				'spellcheck': 'false'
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
		this.applyCustomMode(this.splitMode);
		return wrap;
	},

	// One editor in both modes: the backend picks the custom-list file and rebuild
	// command for the active mode, so the user never has to switch configuration UIs.
	applyCustomMode: function(mode) {
		var e = document.getElementById('dm-custom-descr');
		if (!e)
			return;
		e.innerHTML = '';
		e.appendChild(document.createTextNode(mode === MODE_SPLIT
			? _('One domain per line. Saved to dnssplitter-ng and merged into its China list.')
			: _('One domain per line. Merged with the downloaded chinalist on update.')));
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
		this.applyCustomMode(mode);
	},

	// Plain DOM on purpose, like the custom-domain editor: the preset stays
	// independent of the Basic Settings form, so Save & Apply and Reset never
	// stage or rewrite one.
	buildPresets: function() {
		var self = this;

		var select = E('select', { 'id': 'dm-preset-select', 'class': 'cbi-input-select' }, [
			E('option', { 'value': PRESET_UNICOM }, asText(_('Beijing Unicom'))),
			E('option', { 'value': PRESET_MOBILE }, asText(_('Beijing Mobile'))),
			E('option', { 'value': PRESET_CUSTOM }, asText(_('Custom Intranet')))
		]);
		select.value = (this.activePreset === PRESET_MOBILE || this.activePreset === PRESET_CUSTOM)
			? this.activePreset : PRESET_UNICOM;

		// Never pre-filled: the committed dedicated host is not echoed back.
		var hostInput = E('input', {
			'id': 'dm-preset-host',
			'class': 'cbi-input-text',
			'type': 'text',
			'placeholder': 'your-host.example.com',
			'autocomplete': 'off',
			'spellcheck': 'false',
			'size': 30
		});
		var hostSpan = E('span', { 'id': 'dm-preset-host-wrap', 'style': 'white-space:nowrap' }, [
			E('label', { 'for': 'dm-preset-host' }, asText(_('Dedicated host'))),
			hostInput
		]);

		var status = E('span', { 'id': 'dm-preset-status', 'style': 'font-size:13px' });

		var applyBtn = E('button', {
			'class': 'cbi-button cbi-button-apply',
			'id': 'dm-preset-apply',
			'click': function(ev) { self.handleApplyPreset(ev); }
		}, asText(_('Apply Preset')));

		var noteEl = E('div', { 'class': 'cbi-section-descr', 'style': 'margin-top:4px' }, []);

		var wrap = E('div', { 'class': 'cbi-section', 'id': 'dm-preset' }, [
			E('style', {},
				'.dm-pr{display:flex;gap:8px;flex-wrap:wrap;align-items:center;margin:10px 0}' +
				'.dm-pr label{margin-right:4px;font-weight:bold}' +
				// .cbi-section carries no padding in argon: text blocks inset
				// themselves with --section-inset. The row, the active line and the
				// custom-domain editor get the same inset; the placeholder is pinned
				// to the theme token so it stays legible in dark mode.
				'#dm-preset > p,#dm-preset > .dm-pr,#dm-custom > p{padding:0 var(--section-inset)}' +
				'#dm-preset-host::placeholder{color:var(--placeholder-color);opacity:1}'),
			E('h3', {}, asText(_('Configuration Preset'))),
			E('div', { 'class': 'cbi-section-descr' }, asText(_(
				'Applies a ready-made upstream profile right away, independently of the Basic Settings form: Save & Apply never writes a preset. All presets enable the direct and DoT fallback hops, 24 h server evaluations, the DNS-exit SOCKS route and force TCP.'))),
			E('p', { 'style': 'margin:0' }, [
				E('span', {}, asText(_('Active preset:') + ' ')),
				E('b', { 'id': 'dm-preset-active' }, asText(this.presetName(this.activePreset)))
			]),
			E('div', { 'class': 'dm-pr', 'id': 'dm-preset-row' }, [
				E('label', { 'for': 'dm-preset-select' }, asText(_('Profile'))),
				select,
				hostSpan,
				applyBtn,
				status
			]),
			noteEl
		]);

		this.presetSelect = select;
		this.presetHost = hostInput;
		this.presetHostWrap = hostSpan;
		this.presetStatus = status;
		this.presetNote = noteEl;
		select.addEventListener('change', function() { self.updatePresetControls(); });
		this.updatePresetControls();
		return wrap;
	},

	presetName: function(v) {
		switch (v) {
			case PRESET_UNICOM: return _('Beijing Unicom');
			case PRESET_MOBILE: return _('Beijing Mobile');
			case PRESET_CUSTOM: return _('Custom Intranet');
		}
		return _('Not set (manual)');
	},

	updatePresetControls: function() {
		var custom = this.presetSelect.value === PRESET_CUSTOM;
		this.presetHostWrap.style.display = custom ? 'none' : '';
		var note = this.presetNote;
		if (!note)
			return;
		note.innerHTML = '';
		note.appendChild(document.createTextNode(custom
			? _('Keeps the current China DNS and fallback (for example a corporate intranet resolver); only the shared settings are applied.')
			: (this.presetSelect.value === PRESET_UNICOM
				? _('Builds a dedicated DoT primary plus a dedicated DoH fallback from the dedicated Ali HTTPDNS hostname.')
				: _('Builds a dedicated DoH primary plus a dedicated DoT fallback from the dedicated Ali HTTPDNS hostname.'))));
	},

	handleApplyPreset: function(ev) {
		var self = this;
		var b = ev.currentTarget;
		var preset = this.presetSelect.value;
		var needHost = preset !== PRESET_CUSTOM;
		var host = this.presetHost.value.trim();
		var status = this.presetStatus;

		status.innerHTML = '';
		if (needHost && !isValidPresetHost(host)) {
			status.appendChild(E('span', { 'style': 'color:red' }, asText(host === ''
				? _('This preset needs a dedicated Ali HTTPDNS hostname.')
				: _('Enter a valid hostname (letters, digits, dots, hyphens), e.g. your-host.example.com.'))));
			this.presetHost.focus();
			return Promise.resolve();
		}

		b.disabled = true;
		b.textContent = _('Applying...');
		var restore = function() {
			b.disabled = false;
			b.textContent = _('Apply Preset');
		};

		return callApplyPreset(preset, needHost ? host : '').then(function(res) {
			var code = (res && res.code != null) ? res.code : 0;
			var msg = ((res && res.stdout) || '').trim();
			restore();
			status.innerHTML = '';
			if (code === 0) {
				status.appendChild(E('span', { 'style': 'color:green' }, asText(msg || _('Applied'))));
				self.activePreset = preset;
				var el = document.getElementById('dm-preset-active');
				if (el) {
					el.innerHTML = '';
					el.appendChild(document.createTextNode(self.presetName(preset)));
				}
				self.presetHost.value = '';
				return self.syncFormAfterPreset();
			}
			status.appendChild(E('span', { 'style': 'color:red' }, asText(msg || _('Error: apply failed'))));
		}).catch(function(err) {
			restore();
			status.innerHTML = '';
			status.appendChild(E('span', { 'style': 'color:red' }, asText(_('Error: ') + (err.message || err))));
		});
	},

	// A preset commits UCI behind LuCI's back: refresh the caches and align the
	// China DNS field and _orig, so a later Save & Apply does not clobber the
	// preset with a stale value. A field the user has typed into stays theirs.
	syncFormAfterPreset: function() {
		var self = this;
		var before = this._orig.china_dns;
		uci.unload('dns-manager');
		uci.unload('dnssplitter-ng');
		return Promise.all([
			uci.load('dns-manager'),
			L.resolveDefault(uci.load('dnssplitter-ng'), null)
		]).then(function() {
			var committed = self.chinaDnsGet(self._orig.split_mode);
			var el = document.getElementById('cbid.dns-manager.main.china_dns');
			if (el && el.value === before)
				el.value = committed;
			self._orig.china_dns = committed;
		});
	},

	handleSave: function(ev) {
		var tasks = [];
		document.querySelectorAll('.cbi-map').forEach(function(map) {
			tasks.push(DOM.callClassMethod(map, 'save'));
		});
		return Promise.all(tasks);
	},

	splitConfigured: function() {
		return uci.get('dnssplitter-ng', 'main') != null;
	},

	// The China DNS field has one store per mode: dnssplitter-ng owns it in plan C,
	// this package in plan B.  The engine's own check and setup read the same option.
	chinaDnsGet: function(mode) {
		if (mode === MODE_SPLIT && this.splitConfigured())
			return uci.get('dnssplitter-ng', 'main', 'china_dns') || '';
		return uci.get('dns-manager', 'main', 'china_dns') || '';
	},

	// UCI's own reload trigger already asks the engine to reload after the apply; this
	// additionally waits for the listener and surfaces a configuration it refused.
	reloadSplit: function() {
		ui.addTimeLimitedNotification(null,
			E('p', {}, asText(_('China DNS changed - reloading dnssplitter-ng...'))),
			4000, 'info');
		return callReloadSplit().then(function(res) {
			var msg = ((res && res.stdout) || _('Done')).trim().replace(/\n/g, ' | ');
			ui.addTimeLimitedNotification(null, E('p', {}, asText(msg)), 8000,
				(res && res.code === 0) ? 'info' : 'warning');
		}).catch(function(err) {
			ui.addTimeLimitedNotification(null,
				E('p', {}, asText(_('dnssplitter-ng reload failed: %s').format(err.message || err))), 8000, 'error');
		});
	},

	handleSaveApply: function(ev, mode) {
		var self = this;
		return this.handleSave(ev).then(function() {
			return ui.changes.apply(mode == '0');
		}).then(function() {
			var nowMode = uci.get('dns-manager', 'main', 'split_mode') || MODE_SPLIT;
			if (nowMode !== self._orig.split_mode)
				return self.switchMode();

			var dnsChanged = self.chinaDnsGet(nowMode) !== self._orig.china_dns;
			var urlChanged = (uci.get('dns-manager', 'main', 'chinalist_url') || DEFAULT_CHINALIST_URL) !== self._orig.chinalist_url;
			if (!dnsChanged && !urlChanged)
				return;

			if (nowMode === MODE_SPLIT && self.splitConfigured())
				return self.reloadSplit().then(function() { self._orig.china_dns = self.chinaDnsGet(nowMode); });

			ui.addTimeLimitedNotification(null,
				E('p', {}, asText(_('DNS settings changed - regenerating the China upstreams from the cached domain list...'))),
				4000, 'info');

			return callGenerate(1).then(function(res) {
				var msg = ((res && res.stdout) || _('Done')).trim().replace(/\n/g, ' | ');
				ui.addTimeLimitedNotification(null, E('p', {}, asText(msg)), 8000,
					(res && res.code === 0) ? 'info' : 'warning');
				self._orig.china_dns = self.chinaDnsGet(nowMode);
				self._orig.chinalist_url = uci.get('dns-manager', 'main', 'chinalist_url') || DEFAULT_CHINALIST_URL;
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

		// The engine has to run the China DNS this save stored before setup points
		// AdGuardHome at it.
		var ready = (mode === MODE_SPLIT && self.splitConfigured())
			? callReloadSplit().catch(function(err) { return { code: 1, stdout: String(err.message || err) }; })
			: Promise.resolve(null);

		return ready.then(function(reload) {
			return callSetup().then(function(res) {
				var msg = ((res && res.stdout) || _('Done')).trim().replace(/\n/g, ' | ');
				var ok = (res && res.code === 0);
				if (reload && reload.code !== 0) {
					msg = _('dnssplitter-ng reload failed: %s').format((reload.stdout || '').trim().replace(/\n/g, ' | ')) + ' | ' + msg;
					ok = false;
				}
				ui.addTimeLimitedNotification(null, E('p', {}, asText(msg)), 8000, ok ? 'info' : 'warning');
				self._orig.split_mode = mode;
				self._orig.china_dns = self.chinaDnsGet(mode);
			});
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
				e2.appendChild(E('div', { 'style': 'font-size:12px;word-break:break-all' },
					asText(_('China DNS: %s').format(res.split_china_dns || '—'))));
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
