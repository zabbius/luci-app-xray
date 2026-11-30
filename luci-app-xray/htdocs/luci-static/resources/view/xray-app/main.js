'use strict';
'require view';
'require form';
'require fs';
'require uci';
'require ui';
'require dom';

/*
 * Xray profile manager:
 *   - Profiles tab: service switch, profile grid with inbound/outbound
 *     constructors. Routing rules are generated automatically (every inbound
 *     of a profile goes to its outbound; the proxy server address goes direct
 *     first), so no manual rule editing exists here.
 *   - Subscriptions tab: named subscription sections with per-subscription
 *     fetch options (url, device id, extra headers) and a Fetch button.
 *
 * The browser never downloads subscriptions and never reads the server
 * caches directly: everything goes through `fetch.uc --list <sub>` executed
 * by the ACL-granted rpcd session.
 */

const FETCH = '/usr/share/xray-app/fetch.uc';
const UCI_CFG = 'xray-app';

const OUTBOUND_TYPES = [
	'freedom', 'blackhole', 'vless', 'vmess', 'trojan', 'shadowsocks', 'subscription'
];

const OUTBOUND_LABELS = {
	freedom:      'freedom (direct)',
	blackhole:    'blackhole (block)',
	vless:        'vless',
	vmess:        'vmess',
	trojan:       'trojan',
	shadowsocks:  'shadowsocks',
	subscription: 'subscription'
};

function genDeviceId() {
	const rnd = new Uint8Array(16);

	crypto.getRandomValues(rnd);

	let hex = '';

	for (const b of rnd)
		hex += b.toString(16).padStart(2, '0');

	return 'owrt-' + hex;
}

/* per-item validation of "Name: value" extra headers; LuCI invokes option
 * validators as validate(section_id, value) */
function validateHeaderItem(section_id, value) {
	if (!value)
		return true;

	if (!value.match(/^[\x20-\x7E]+$/))
		return _('Only printable single-line ASCII characters are allowed');

	const hdr = value.match(/^([A-Za-z0-9-]+):(.*)$/);

	if (!hdr)
		return _('Expecting "Name: value", the name may contain letters, digits and dashes only');

	if (!hdr[2].match(/\S/))
		return _('The header value must not be empty');

	const name = hdr[1].toLowerCase();

	if (name == 'user-agent' || name == 'x-hwid')
		return _('The "%s" header is managed by the app and cannot be overridden').format(hdr[1]);

	return true;
}

/* effective listen address of an inbound section (mirrors gen_config defaults) */
function inboundListen(sid) {
	const t = uci.get(UCI_CFG, sid, 'type');

	return uci.get(UCI_CFG, sid, 'listen') || ((t == 'dokodemo') ? '0.0.0.0' : '127.0.0.1');
}

/* Section names become parts of xray tags and cache file names: the add
 * inputs already enforce [A-Za-z0-9_]+ via the uciname datatype; this
 * handleAdd override adds uniqueness (a duplicate name would silently
 * overwrite the staged create record) and, for the profile grid, rejects
 * the reserved names of the shared service outbounds. */
function sectionNameGuard(reserved) {
	return function(ev, name) {
		if (name == null || name == '')
			return this.super('handleAdd', ev, name);

		if (uci.get(UCI_CFG, name)) {
			ui.addNotification(null,
				E('p', _('A section named "%s" already exists, section names must be unique').format(name)),
				'error');

			return;
		}

		if (reserved != null && reserved.indexOf(name) != -1) {
			ui.addNotification(null,
				E('p', _('The name "%s" is reserved for the built-in service outbounds and cannot be used').format(name)),
				'error');

			return;
		}

		return this.super('handleAdd', ev, name);
	};
}

return view.extend({
	load: function() {
		return uci.load(UCI_CFG).then(function() {
			const subs = uci.sections(UCI_CFG, 'subscription');

			/* Generate a device id once per subscription while the committed
			 * value is still empty. It is committed by the regular Save &
			 * Apply (the Fetch button saves as well) and is never regenerated
			 * afterwards. */
			let dirty = false;

			for (const s of subs) {
				if (!uci.get(UCI_CFG, s['.name'], 'device_id')) {
					uci.set(UCI_CFG, s['.name'], 'device_id', genDeviceId());
					dirty = true;
				}
			}

			return (dirty ? uci.save().catch(function() {}) : Promise.resolve())
				.then(function() {
					return Promise.all(subs.map(function(s) {
						return fs.exec(FETCH, [ '--list', s['.name'] ]).then(function(res) {
							return (res.code == 0 && res.stdout) ? JSON.parse(res.stdout) : null;
						}).catch(function() {
							return null;
						});
					})).then(function(results) {
						const rv = {};

						for (let i = 0; i < subs.length; i++)
							rv[subs[i]['.name']] = results[i];

						return rv;
					});
				});
		});
	},

	render: function(caches) {
		caches = caches || {};

		/* ============================ profiles map ======================= */
		const m_profiles = new form.Map(UCI_CFG, _('Xray'),
			_('Manage xray profiles and subscription server lists. Every enabled profile becomes part of the single generated xray config; all its inbounds are routed to its outbound automatically.'));

		let o;

		const gen = m_profiles.section(form.NamedSection, 'general', 'general', _('Service'));
		gen.addremove = false;

		o = gen.option(form.Flag, 'enabled', _('Enabled'),
			_('Master switch: xray runs only while this is on and at least one profile is enabled. The config is regenerated from all enabled profiles on every apply.'));
		o.rmempty = false;

		o = gen.option(form.ListValue, 'log_level', _('Xray log level'));
		for (const lvl of [ 'debug', 'info', 'warning', 'error', 'none' ])
			o.value(lvl);
		o.rmempty = false;

		const profiles = m_profiles.section(form.GridSection, 'profile', _('Profiles'),
			_('One profile = one outbound plus one or more inbounds. Section names may contain letters, digits and underscores.'));
		profiles.addremove = true;
		profiles.addbtntitle = _('Add profile');
		profiles.modaltitle = _('Edit profile');
		/* "direct" and "block" are the tags of the shared freedom/blackhole
		 * service outbounds the generator deduplicates profiles into. */
		profiles.handleAdd = sectionNameGuard([ 'direct', 'block' ]);

		o = profiles.option(form.Flag, 'enabled', _('Enabled'));
		o.rmempty = false;

		o = profiles.option(form.ListValue, 'outbound_type', _('Outbound type'));
		for (const t of OUTBOUND_TYPES)
			o.value(t, OUTBOUND_LABELS[t]);
		o.rmempty = false;

		o = profiles.option(form.DummyValue, '_summary', _('Outbound target'));
		o.cfgvalue = function(section_id) {
			const t = uci.get(UCI_CFG, section_id, 'outbound_type');

			if (t == 'freedom' || t == 'blackhole')
				return t;

			if (t == 'subscription')
				return '%s · %s'.format(uci.get(UCI_CFG, section_id, 'subscription') || '?',
					uci.get(UCI_CFG, section_id, 'server') || _('no server'));

			return '%s:%s'.format(uci.get(UCI_CFG, section_id, 'address') || '?',
				uci.get(UCI_CFG, section_id, 'port') || '?');
		};

		/* ---- subscription-type outbound ---- */

		o = profiles.option(form.ListValue, 'subscription', _('Subscription'),
			_('Pick one of the subscriptions defined on the Subscriptions tab. A subscription must be created there first.'));
		o.modalonly = true;
		o.rmempty = false;
		o.depends('outbound_type', 'subscription');
		for (const s of uci.sections(UCI_CFG, 'subscription'))
			o.value(s['.name'], s['.name']);
		o.validate = function(section_id, value) {
			if (!value)
				return true;

			if (!uci.get(UCI_CFG, value))
				return _('Unknown subscription');

			return true;
		};

		o = profiles.option(form.ListValue, 'server', _('Server'),
			_('Which cached server of the subscription to use. Falls back to the first server at generation time when the id is no longer present.'));
		o.modalonly = true;
		o.rmempty = false;
		o.depends('outbound_type', 'subscription');
		for (const s of uci.sections(UCI_CFG, 'subscription')) {
			const cache = caches[s['.name']] || { servers: [] };

			for (const srv of (cache.servers || [])) {
				if (srv.id == null)
					continue;

				o.value(srv.id, '%s — %s (%s:%d)'.format(s['.name'], srv.remark, srv.address, srv.port));
			}
		}
		o.validate = function(section_id, value) {
			if (!value)
				return true;

			for (const sub in caches) {
				const list = (caches[sub] && caches[sub].servers) || [];

				for (const srv of list)
					if (srv.id == value)
						return true;
			}

			return _('The chosen server is not in any fetched subscription cache — fetch the subscription on the Subscriptions tab first');
		};

		/* ---- protocol-type outbound ---- */

		o = profiles.option(form.Value, 'address', _('Server address'));
		o.datatype = 'host';
		o.rmempty = false;
		o.modalonly = true;
		o.depends('outbound_type', /^(vless|vmess|trojan|shadowsocks)$/);

		o = profiles.option(form.Value, 'port', _('Server port'));
		o.datatype = 'port';
		o.rmempty = false;
		o.modalonly = true;
		o.depends('outbound_type', /^(vless|vmess|trojan|shadowsocks)$/);

		o = profiles.option(form.Value, 'uuid', _('UUID'));
		o.rmempty = false;
		o.modalonly = true;
		o.depends('outbound_type', /^(vless|vmess)$/);

		o = profiles.option(form.ListValue, 'flow', _('Flow'),
			_('Optional, vless only. The only flow value supported by Xray-core is xtls-rprx-vision.'));
		o.modalonly = true;
		o.value('', _('none'));
		o.value('xtls-rprx-vision');
		o.depends('outbound_type', 'vless');

		o = profiles.option(form.Value, 'encryption', _('VLESS encryption'),
			_('Optional, vless only. Post-quantum encryption string issued by the panel (e.g. "mlkem768x25519plus/native/…"); empty = none.'));
		o.modalonly = true;
		o.depends('outbound_type', 'vless');

		o = profiles.option(form.Value, 'alter_id', _('Alter ID'),
			_('vmess only; modern servers use 0.'));
		o.datatype = 'uinteger';
		o.modalonly = true;
		o.depends('outbound_type', 'vmess');

		o = profiles.option(form.ListValue, 'cipher', _('Cipher (vmess encryption)'),
			_('vmess only.'));
		o.modalonly = true;
		for (const c of [ 'auto', 'aes-128-gcm', 'chacha20-poly1305', 'none' ])
			o.value(c);
		o.depends('outbound_type', 'vmess');

		o = profiles.option(form.Value, 'password', _('Password'));
		o.rmempty = false;
		o.modalonly = true;
		o.depends('outbound_type', /^(trojan|shadowsocks)$/);

		o = profiles.option(form.ListValue, 'method', _('Encryption method'),
			_('shadowsocks only. The 2022-blake3 methods need a base64 key of the matching size as the password.'));
		o.rmempty = false;
		o.modalonly = true;
		for (const m of [
			'aes-128-gcm', 'aes-256-gcm', 'chacha20-poly1305', 'xchacha20-poly1305',
			'2022-blake3-aes-128-gcm', '2022-blake3-aes-256-gcm', '2022-blake3-chacha20-poly1305'
		])
			o.value(m);
		o.depends('outbound_type', 'shadowsocks');

		/* ---- shared stream settings ---- */

		o = profiles.option(form.ListValue, 'network', _('Transport network'));
		o.modalonly = true;
		o.rmempty = false;
		for (const n of [ 'tcp', 'ws', 'grpc', 'xhttp', 'http', 'httpupgrade' ])
			o.value(n);
		o.depends('outbound_type', /^(vless|vmess|trojan)$/);

		o = profiles.option(form.ListValue, 'security', _('Transport security'));
		o.modalonly = true;
		o.rmempty = false;
		o.value('none');
		o.value('tls');
		o.value('reality');
		o.depends('outbound_type', /^(vless|vmess|trojan)$/);

		o = profiles.option(form.Value, 'sni', _('SNI / server name'),
			_('Defaults to the server address when empty.'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'security': /^(tls|reality)$/ });

		o = profiles.option(form.Value, 'fingerprint', _('TLS fingerprint'),
			_('uTLS fingerprint (e.g. chrome); reality defaults to chrome.'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'security': /^(tls|reality)$/ });

		o = profiles.option(form.Value, 'alpn', _('ALPN'),
			_('Comma separated (e.g. h2,http/1.1).'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'security': 'tls' });

		o = profiles.option(form.Value, 'ech', _('ECH config list'),
			_('Optional. Encrypted Client Hello config list: a base64 config set, or a DNS resolver URL like "udp://1.1.1.1" to fetch it; empty = disabled.'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'security': 'tls' });

		o = profiles.option(form.Value, 'public_key', _('Reality public key'));
		o.rmempty = false;
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess)$/, 'security': 'reality' });

		o = profiles.option(form.Value, 'short_id', _('Reality short id'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess)$/, 'security': 'reality' });

		o = profiles.option(form.Value, 'spider_x', _('Reality spider X'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess)$/, 'security': 'reality' });

		o = profiles.option(form.Value, 'mldsa65_verify', _('Reality mldsa65 verify'),
			_('Optional. Post-quantum reality verify key (base64url ML-DSA-65) issued together with the reality parameters; empty = disabled.'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess)$/, 'security': 'reality' });

		o = profiles.option(form.Value, 'ws_path', _('WebSocket path'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'network': 'ws' });

		o = profiles.option(form.Value, 'ws_host', _('WebSocket Host header'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'network': 'ws' });

		o = profiles.option(form.Value, 'hu_path', _('HTTPUpgrade path'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'network': 'httpupgrade' });

		o = profiles.option(form.Value, 'hu_host', _('HTTPUpgrade host'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'network': 'httpupgrade' });

		o = profiles.option(form.Value, 'grpc_service_name', _('gRPC service name'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'network': 'grpc' });

		o = profiles.option(form.Flag, 'grpc_multi_mode', _('gRPC multi-mode'),
			_('Use the experimental multi-mode mapping of gRPC streams.'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'network': 'grpc' });

		o = profiles.option(form.Value, 'xhttp_path', _('XHTTP path'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'network': 'xhttp' });

		o = profiles.option(form.ListValue, 'xhttp_mode', _('XHTTP mode'));
		o.modalonly = true;
		for (const m of [ 'auto', 'packet-up', 'stream-up', 'stream-one' ])
			o.value(m);
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'network': 'xhttp' });

		o = profiles.option(form.Value, 'xhttp_host', _('XHTTP host'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'network': 'xhttp' });

		o = profiles.option(form.Value, 'http_path', _('HTTP/2 path'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'network': 'http' });

		o = profiles.option(form.Value, 'http_host', _('HTTP/2 host'));
		o.modalonly = true;
		o.depends({ 'outbound_type': /^(vless|vmess|trojan)$/, 'network': 'http' });

		/* ---- inbounds of the profile ---- */

		o = profiles.option(form.DynamicList, 'inbounds', _('Inbounds'),
			_('Inbound listeners assigned to this profile, in order. The generated routing sends all of them to this profile\'s outbound; the proxy server address is sent direct first (loop protection).'));
		o.modalonly = true;
		o.validate = function(section_id, value) {
			if (!value)
				return true;

			const sec = uci.get(UCI_CFG, value);

			if (!sec || sec['.type'] != 'inbound')
				return _('Inbound "%s" does not exist — create it in the Inbounds section below first').format(value);

			return true;
		};

		o = profiles.option(form.DummyValue, '_available', _('Available inbounds'));
		o.modalonly = true;
		o.cfgvalue = function() {
			const names = uci.sections(UCI_CFG, 'inbound')
				.map(function(s) { return s['.name']; });

			return names.length ? names.join(', ') : _('none — add inbound listeners first');
		};

		/* ============================ inbounds grid ====================== */
		/* Placed on the profiles pane as its own section below the grid. */

		const inbounds = m_profiles.section(form.GridSection, 'inbound', _('Inbounds'),
			_('Shared listener pool: profiles reference these sections by name. Section names may contain letters, digits and underscores.'));
		inbounds.addremove = true;
		inbounds.addbtntitle = _('Add inbound');
		inbounds.modaltitle = _('Edit inbound');
		inbounds.handleAdd = sectionNameGuard(null);
		/* LuCI 25.12 renders a row of option descriptions as the first table
		 * row (tr.cbi-section-table-descr); that text belongs to the edit
		 * modal, not to the grid. */
		inbounds.nodescriptions = true;

		o = inbounds.option(form.ListValue, 'type', _('Type'));
		o.rmempty = false;
		o.value('socks', _('SOCKS5 (no auth, UDP)'));
		o.value('http', _('HTTP proxy (no auth)'));
		o.value('dokodemo-door', _('Transparent (dokodemo-door REDIRECT, TCP)'));

		/* store plain internal type names in UCI */
		o.cfgvalue = function(section_id) {
			const v = uci.get(UCI_CFG, section_id, 'type');

			return (v == 'dokodemo') ? 'dokodemo-door' : v;
		};
		o.write = function(section_id, formvalue) {
			uci.set(UCI_CFG, section_id, 'type', (formvalue == 'dokodemo-door') ? 'dokodemo' : formvalue);
		};

		o = inbounds.option(form.Value, 'listen', _('Listen address'),
			_('Empty = 127.0.0.1 for socks/http, 0.0.0.0 for transparent (REDIRECT delivers to the LAN interface address).'));
		o.datatype = 'ipaddr';

		o = inbounds.option(form.Value, 'port', _('Listen port'));
		o.datatype = 'port';
		o.rmempty = false;
		o.validate = function(section_id, value) {
			if (!value)
				return true;

			const listen = inboundListen(section_id);
			const mine = listen + ':' + value;
			const owners = [];

			for (const p of uci.sections(UCI_CFG, 'profile')) {
				if ((p.enabled ?? '0') != '1')
					continue;

				const names = Array.isArray(p.inbounds) ? p.inbounds : (p.inbounds ? [ p.inbounds ] : []);

				for (const n of names) {
					if (n == section_id)
						continue;

					const ib = uci.get(UCI_CFG, n);

					if (!ib || ib['.type'] != 'inbound')
						continue;

					const t = ib.type;
					const l = ib.listen || ((t == 'dokodemo') ? '0.0.0.0' : '127.0.0.1');

					if ((l + ':' + (ib.port ?? '')) == mine)
						owners.push(n);
				}
			}

			if (owners.length)
				return _('Port %s on %s is already used by inbound "%s" of an enabled profile').format(value, listen, owners[0]);

			return true;
		};

		o = inbounds.option(form.Flag, 'sniffing', _('Enable sniffing'),
			_('Sniff http/tls destinations; needed for domain-based routing rules of transparent inbounds.'));
		o.rmempty = false;
		o.depends('type', 'dokodemo-door');

		/* ============================ subscriptions map ================== */

		const m_subs = new form.Map(UCI_CFG);

		const subs = m_subs.section(form.GridSection, 'subscription', _('Subscriptions'),
			_('Named subscription URL lists fetched by the router. Create a subscription here first, fetch it, then reference it from a profile\'s subscription-type outbound.'));
		subs.addremove = true;
		subs.addbtntitle = _('Add subscription');
		subs.modaltitle = _('Edit subscription');
		subs.handleAdd = sectionNameGuard(null);
		subs.nodescriptions = true;

		o = subs.option(form.Value, 'url', _('Subscription URL'),
			_('A base64 link list (vless://, vmess://, trojan://, ss://) or an Xray JSON with outbounds. Only servers are taken, the routing rules of the provider are ignored.'));
		o.rmempty = false;
		o.validate = function(section_id, value) {
			if (!value || !value.match(/^https?:\/\/\S+$/i))
				return _('Expecting an http(s):// URL');

			return true;
		};

		o = subs.option(form.Value, 'device_id', _('Device ID'),
			_('Unique ID of this router sent to panels with a device limit (Remnawave HWID); when empty, the device headers are not sent. Generated automatically per subscription, may be edited or copied by hand afterwards.'));
		o.rmempty = true;

		o = subs.option(form.DynamicList, 'extra_headers', _('Extra headers'),
			_('Additional headers sent with the subscription request, one "Name: value" item per header. The user-agent and x-hwid headers are managed by the app and cannot be overridden here.'));
		o.placeholder = _('Имя: значение');
		o.validate = validateHeaderItem;

		o = subs.option(form.DummyValue, '_status', _('Server cache'));
		o.cfgvalue = function(section_id) {
			const c = caches[section_id];

			if (!c || !c.servers || !c.servers.length)
				return _('not fetched yet');

			const when = c.fetched ? new Date(c.fetched * 1000).toLocaleString() : '?';

			return _('%d servers, fetched %s').format(c.servers.length, when);
		};

		o = subs.option(form.Button, '_fetch', _('Fetch'));
		o.inputtitle = _('Fetch');
		o.inputstyle = 'action';
		/* GridSection renders a column as an interactive widget only when
		 * `editable` is set (form.js: `if (opt.editable) render(...)` else
		 * renderTextValue); without it the button degenerates to `<em>none</em>`. */
		o.editable = true;
		o.onclick = function(ev, section_id) {
			/* grid columns render as text cells (no input widgets), so
			 * formvalue() is empty here — the authoritative form state for a
			 * non-editable column is the client-side UCI state (committed
			 * values plus modal edits and load()-staged deltas) */
			const modalNode = document.querySelector(
				'body.modal-overlay-active > #modal_overlay > .modal.cbi-modal > .cbi-map:not(.hidden)');
			const modalMap = (modalNode && dom.findClassInstance(modalNode)?.section == section_id)
				? dom.findClassInstance(modalNode) : null;

			/* A programmatic button activation (Enter, screen readers, JS
			 * tests) does not blur the focused input, so the widget's update
			 * events (keyup/blur) never ran and its cached validation state
			 * may be stale. Flush it before parsing the modal. */
			const focused = document.activeElement;
			if (focused && focused != document.body)
				focused.dispatchEvent(new Event('blur'));

			/* When the edit modal is open, parse it first: the just-typed
			 * values only reach the client-side UCI state through the modal
			 * map's widgets. A validation error marks the fields inline and
			 * aborts the fetch. */
			const parseModal = modalMap ? modalMap.parse() : Promise.resolve();

			return parseModal.then(function() {
				const url = (uci.get(UCI_CFG, section_id, 'url') || '').trim();

				if (!url) {
					ui.addNotification(null,
						E('p', _('Cannot fetch: enter the subscription URL first')),
						'error');

					return;
				}

				/* every form value is authoritative for this run: the args
				 * (even empty ones) override the committed UCI values because
				 * staged-but-uncommitted UCI changes are invisible to
				 * fetch.uc — rpcd keeps session deltas in a per-session
				 * savedir outside /tmp/.uci (ADR-008) */
				const device_id = (uci.get(UCI_CFG, section_id, 'device_id') || '').trim();
				const headers = L.toArray(uci.get(UCI_CFG, section_id, 'extra_headers'))
					.filter(function(hdr) { return hdr != null && hdr.trim() != ''; });

				const args = [ section_id, '--url', url, '--device-id', device_id ];

				for (const hdr of headers)
					args.push('--header', hdr);

				ui.showModal(null, [ E('p', { 'class': 'spinning' }, _('Fetching subscription…')) ]);

				/* stage the form into the rpcd session (never a commit): the
				 * typed values survive until the next Save & Apply, and the
				 * map re-render refreshes the grid row with them */
				return m_subs.save().then(function() {
					return fs.exec(FETCH, args);
				}).then(function(res) {
					ui.hideModal();

					if (res.code != 0) {
						ui.addNotification(null,
							E('p', [ _('Fetch failed: '),
								E('pre', {}, (res.stderr || res.stdout ||
									_('fetch exited with code %d').format(res.code)).trim()) ]),
							'error');
						return;
					}

					window.location.reload();
				}).catch(function(err) {
					ui.hideModal();
					ui.addNotification(null, E('p', _('Fetch failed: %s').format(err)), 'error');
				});
			}).catch(function() {
				/* the open modal failed to parse: LuCI flagged the invalid
				 * fields inline, fetching half-entered values would be wrong */
			});
		};

		/* ============================ tabbed layout ====================== */

		return Promise.all([ m_profiles.render(), m_subs.render() ]).then(function(nodes) {
			const root = E('div', {}, [
				E('div', {}, [
					E('div', { 'data-tab': 'profiles', 'data-tab-title': _('Profiles') }, [ nodes[0] ]),
					E('div', { 'data-tab': 'subscriptions', 'data-tab-title': _('Subscriptions') }, [ nodes[1] ])
				])
			]);

			/* ui.tabs.init() runs only once at luci-loaded, before this view
			 * is mounted — root-level tab panes need an explicit init.  The
			 * panes live in an inner container: initTabGroup() prepends the
			 * tab menu as a sibling of their common parent
			 * (group.parentNode.insertBefore(menu, group)), so the common
			 * parent must itself have a parent node — same pattern as
			 * stock views (view/system/startup.js:
			 * ui.tabs.initTabGroup(view.lastElementChild.childNodes)). */
			ui.tabs.initTabGroup(root.lastElementChild.childNodes);

			return root;
		});
	}
});
