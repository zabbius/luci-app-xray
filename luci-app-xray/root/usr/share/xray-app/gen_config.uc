#!/usr/bin/ucode
/*
 * Generate /var/run/xray-app/config.json (tmpfs): the merged config of every
 * enabled profile. Each profile owns one outbound (built by its constructor,
 * or resolved from a subscription cache for type "subscription") and one or
 * more inbounds. Routing rules are generated: the proxy server address goes
 * direct first (anti-loop), then every inbound tag of the profile goes to its
 * outbound. Service outbounds ("direct" freedom, "block" blackhole) are
 * deduplicated across profiles.
 *
 * Called by /etc/init.d/xray-app before (re)starting the single xray instance.
 */
'use strict';

import { readfile, writefile, mkdir, access } from 'fs';
import { cursor } from 'uci';

const UCI = 'xray-app';
const RUNDIR = '/var/run/xray-app';
const OUTPUT = RUNDIR + '/config.json';

function die(msg) {
	warn('gen_config: ' + msg + '\n');
	exit(1);
}

function warn_user(msg) {
	warn('gen_config: ' + msg + '\n');
}

/* Pretty JSON writer: ucode's %J emits one long line and this ucode has no
 * json.stringify, so only nesting/indentation is ours — string escaping
 * still comes from json-c (%J) for every scalar. */
function json_pretty(v, ind) {
	switch (type(v)) {
	case 'object':
		if (!length(keys(v)))
			return '{}';
		return '{\n' + join(',\n', map(keys(v),
			(k) => ind + '  ' + sprintf('%J', k) + ': ' + json_pretty(v[k], ind + '  '))) + '\n' + ind + '}';

	case 'array':
		if (!length(v))
			return '[]';
		return '[\n' + join(',\n', map(v,
			(x) => ind + '  ' + json_pretty(x, ind + '  '))) + '\n' + ind + ']';

	default:
		return sprintf('%J', v);
	}
}

/* UCI list option or plain string -> array of strings */
function list_of(v) {
	if (type(v) == 'array')
		return v;
	if (type(v) == 'string' && length(v))
		return [ v ];
	return [];
}

/* subscription names become cache file names and UCI section ids */
function valid_name(s) {
	return (match(s, /^[A-Za-z0-9_]+$/) != null);
}

/* xray accepts IP literals / CIDRs (and IPv6) in "ip" rules, domains in "domain" */
function is_ip_address(addr) {
	return (index(addr, ':') >= 0) ||
		(match(addr, /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) != null);
}

/* ---------------- outbounds ---------------------------------------------- */

/*
 * Shared stream-settings builder for vless/vmess/trojan profiles, from the
 * flat UCI options of the profile section.
 */
function build_stream(p, forced_security) {
	const net = p.network ?? 'tcp';
	const sec = forced_security ?? (p.security ?? 'none');
	const host = p.address ?? '';
	const stream = { network: net };

	if (sec == 'tls') {
		const tls = { serverName: p.sni ?? host };
		if (p.fingerprint != null && length(p.fingerprint))
			tls.fingerprint = p.fingerprint;
		if (p.ech != null && length(p.ech))
			tls.echConfigList = p.ech;
		if (p.alpn != null && length(p.alpn))
			tls.alpn = (type(p.alpn) == 'array') ? p.alpn : split(p.alpn, ',');
		stream.security = 'tls';
		stream.tlsSettings = tls;
	}
	else if (sec == 'reality') {
		stream.security = 'reality';
		stream.realitySettings = {
			serverName: p.sni ?? host,
			fingerprint: (p.fingerprint != null && length(p.fingerprint)) ? p.fingerprint : 'chrome',
			publicKey: p.public_key ?? '',
			shortId: p.short_id ?? '',
			spiderX: p.spider_x ?? '/'
		};
		if (p.mldsa65_verify != null && length(p.mldsa65_verify))
			stream.realitySettings.mldsa65Verify = p.mldsa65_verify;
	}

	if (net == 'ws') {
		stream.wsSettings = { path: p.ws_path ?? '/', headers: {} };
		if (p.ws_host != null && length(p.ws_host))
			stream.wsSettings.headers.Host = p.ws_host;
	}
	else if (net == 'grpc') {
		stream.grpcSettings = { serviceName: p.grpc_service_name ?? '' };
		if (p.grpc_multi_mode == '1')
			stream.grpcSettings.multiMode = true;
	}
	else if (net == 'httpupgrade') {
		stream.httpUpgradeSettings = { path: p.hu_path ?? '/' };
		if (p.hu_host != null && length(p.hu_host))
			stream.httpUpgradeSettings.host = p.hu_host;
	}
	else if (net == 'xhttp') {
		stream.xhttpSettings = { path: p.xhttp_path ?? '/', mode: p.xhttp_mode ?? 'auto' };
		if (p.xhttp_host != null && length(p.xhttp_host))
			stream.xhttpSettings.host = p.xhttp_host;
	}
	else if (net == 'http' || net == 'h2') {
		stream.httpSettings = { path: p.http_path ?? '/' };
		if (p.http_host != null && length(p.http_host))
			stream.httpSettings.host = [ p.http_host ];
	}

	return stream;
}

function validate_endpoint(p, label) {
	if (p.address == null || !length(p.address))
		die(label + ': address is empty');
	const port = int(p.port ?? 0);
	if (!(port > 0))
		die(label + ': port must be a positive number');
	return port;
}

/* protocol-type outbound from the profile section; tag = <profile>-proxy */
function build_proxy_outbound(p, tag, label) {
	const port = validate_endpoint(p, label);
	const proto = p.outbound_type;
	const ob = { tag: tag, protocol: proto };

	if (proto == 'vless') {
		if (p.uuid == null || !length(p.uuid))
			die(label + ': uuid is empty');
		const user = {
			id: p.uuid,
			encryption: (p.encryption != null && length(p.encryption)) ? p.encryption : 'none'
		};
		if (p.flow != null && length(p.flow))
			user.flow = p.flow;
		ob.settings = { vnext: [ { address: p.address, port: port, users: [ user ] } ] };
		ob.streamSettings = build_stream(p);
	}
	else if (proto == 'vmess') {
		if (p.uuid == null || !length(p.uuid))
			die(label + ': uuid is empty');
		const user = {
			id: p.uuid,
			alterId: int(p.alter_id ?? 0) || 0,
			security: (p.cipher != null && length(p.cipher)) ? p.cipher : 'auto'
		};
		ob.settings = { vnext: [ { address: p.address, port: port, users: [ user ] } ] };
		ob.streamSettings = build_stream(p);
	}
	else if (proto == 'trojan') {
		if (p.password == null || !length(p.password))
			die(label + ': password is empty');
		ob.settings = { servers: [ { address: p.address, port: port, password: p.password } ] };
		/* trojan is TLS-based: force the tls layer unless the user chose none */
		ob.streamSettings = build_stream(p, (p.security == 'none') ? 'none' : 'tls');
	}
	else if (proto == 'shadowsocks') {
		if (p.method == null || !length(p.method))
			die(label + ': method is empty');
		if (p.password == null || !length(p.password))
			die(label + ': password is empty');
		ob.settings = { servers: [ { address: p.address, port: port, method: p.method, password: p.password } ] };
	}
	else {
		die(label + ': unknown outbound type "' + proto + '"');
	}

	return { outbound: ob, address: p.address, port: port };
}

/* servers of one subscription cache; validated section id -> safe file name */
function load_subscription_servers(sub) {
	if (sub == null || !length(sub))
		die('subscription outbound: no subscription selected');
	if (!valid_name(sub))
		die('invalid subscription name: ' + sub);

	const f = RUNDIR + '/sub-' + sub + '.json';
	if (!access(f))
		die(sprintf('subscription "%s" has no cache, fetch it first', sub));

	let cache;
	try {
		cache = json(readfile(f));
	} catch (e) {
		die('cannot parse ' + f + ': ' + e);
	}
	if (type(cache) != 'object' || type(cache.servers) != 'array' || !length(cache.servers))
		die(sprintf('subscription "%s" cache is empty, fetch it first', sub));

	return cache.servers;
}

function build_subscription_outbound(p, tag, label) {
	const servers = load_subscription_servers(p.subscription);
	const wanted = p.server ?? '';
	let srv = ((wanted != '') ? filter(servers, (s) => s.id == wanted)[0] : null);
	if (srv == null) {
		srv = servers[0];
		warn_user(sprintf('%s: server "%s" not found in subscription "%s", using the first one',
			label, wanted, p.subscription));
	}
	if (srv.address == null || !length(srv.address) || !(int(srv.port ?? 0) > 0))
		die(label + ': cached server has no address/port');
	if (type(srv.outbound) != 'object')
		die(label + ': cached server has no outbound object');

	const ob = srv.outbound;
	ob.tag = tag;

	return { outbound: ob, address: srv.address, port: srv.port, remark: srv.remark };
}

/* ---------------- inbounds ------------------------------------------------ */

const INBOUND_TYPES = [ 'socks', 'http', 'dokodemo' ];

function build_inbound(p, name, label) {
	if (p.type == null || index(INBOUND_TYPES, p.type) < 0)
		die(label + ': unknown inbound type "' + (p.type ?? '') + '"');

	const port = int(p.port ?? 0);
	if (!(port > 0))
		die(label + ': port must be a positive number');

	const listen = (p.listen != null && length(p.listen))
		? p.listen
		: ((p.type == 'dokodemo') ? '0.0.0.0' : '127.0.0.1');

	const inb = { tag: label, listen: listen, port: port };

	if (p.type == 'socks') {
		inb.protocol = 'socks';
		inb.settings = { auth: 'noauth', udp: true };
	}
	else if (p.type == 'http') {
		inb.protocol = 'http';
		inb.settings = {};
	}
	else {
		/* dokodemo-door for firewall REDIRECT (TCP, ADR-004) */
		inb.protocol = 'dokodemo-door';
		inb.settings = { network: 'tcp', followRedirect: true };
		const sniff = (p.sniffing == null || p.sniffing != '0');
		inb.sniffing = { enabled: sniff, destOverride: [ 'http', 'tls' ] };
	}

	return inb;
}

/* ---------------- generation ---------------------------------------------- */

const uc = cursor();
const all = uc.get_all(UCI) ?? {};

const general = (type(all.general) == 'object') ? all.general : {};
const log_level = (general.log_level != null && length(general.log_level))
	? general.log_level
	: 'warning';

const conf = {
	log: { loglevel: log_level },
	inbounds: [],
	outbounds: [],
	routing: { domainStrategy: 'AsIs', rules: [] }
};

/* service outbounds, deduplicated: "direct" always, "block" only when used */
let have_direct = false;
let have_block = false;

/* listen:port -> first inbound tag claiming it */
const port_owner = {};
/* tag -> true, for uniqueness assertions */
const used_tags = {};

function claim_tag(tag, label) {
	if (used_tags[tag] != null)
		die(label + ': duplicate tag "' + tag + '"');
	used_tags[tag] = true;
}

function claim_port(listen, port, label) {
	const key = listen + ':' + port;
	if (port_owner[key] != null)
		die(sprintf('port conflict: %s is used by "%s" and "%s"',
			key, port_owner[key], label));
	port_owner[key] = label;
}

/* service outbounds: pushed exactly once, on first need */
function ensure_direct() {
	if (have_direct)
		return;
	push(conf.outbounds, { tag: 'direct', protocol: 'freedom' });
	used_tags.direct = true;
	have_direct = true;
}

function ensure_block() {
	if (have_block)
		return;
	push(conf.outbounds, { tag: 'block', protocol: 'blackhole' });
	used_tags.block = true;
	have_block = true;
}

let n_profiles = 0;

for (let sid, p in all) {
	if (p['.type'] != 'profile')
		continue;

	if (p.enabled != '1')
		continue;	/* init.d counts enabled=1 the same way (default 0) */

	n_profiles++;
	const label_p = 'profile "' + sid + '"';

	if (!valid_name(sid))
		die(label_p + ': profile name must match [A-Za-z0-9_]+');

	/* ---- outbound ---- */
	let ob_info;
	const tag = sid + '-proxy';

	if (p.outbound_type == 'freedom') {
		ensure_direct();
		ob_info = { outbound: null, address: null, direct_like: true, service_tag: 'direct' };
	}
	else if (p.outbound_type == 'blackhole') {
		ensure_block();
		ob_info = { outbound: null, address: null, direct_like: true, service_tag: 'block' };
	}
	else if (p.outbound_type == 'subscription') {
		ob_info = build_subscription_outbound(p, tag, label_p);
	}
	else {
		ob_info = build_proxy_outbound(p, tag, label_p);
	}

	if (!ob_info.direct_like) {
		claim_tag(tag, label_p);
		push(conf.outbounds, ob_info.outbound);
	}

	/* ---- inbounds (ordered by the profile's "inbounds" list) ---- */
	const names = list_of(p.inbounds);
	const in_tags = [];

	for (let name in names) {
		if (!valid_name(name))
			die(label_p + ': invalid inbound name "' + name + '"');
		const sec = all[name];
		if (type(sec) != 'object' || sec['.type'] != 'inbound')
			die(label_p + ': inbound "' + name + '" not found');

		const tag_in = sid + '/' + name;
		const label_i = 'profile "' + sid + '", inbound "' + name + '"';
		const inb = build_inbound(sec, name, tag_in);

		/* re-tag with the namespaced tag for routing */
		inb.tag = tag_in;
		claim_tag(tag_in, label_i);
		claim_port(inb.listen, inb.port, tag_in);

		push(conf.inbounds, inb);
		push(in_tags, tag_in);
	}

	/* ---- routing rules: anti-loop first, then inbounds -> outbound ---- */
	if (!ob_info.direct_like && ob_info.address != null) {
		ensure_direct();
		const rule = { type: 'field', outboundTag: 'direct' };
		rule[is_ip_address(ob_info.address) ? 'ip' : 'domain'] = [ ob_info.address ];
		unshift(conf.routing.rules, rule);
	}

	const out_tag = ob_info.direct_like ? ob_info.service_tag : tag;
	if (length(in_tags))
		push(conf.routing.rules, {
			type: 'field',
			inboundTag: in_tags,
			outboundTag: out_tag
		});
	else
		warn_user(label_p + ' has no inbounds');

	/* ---- progress line ---- */
	const dest = ob_info.direct_like
		? p.outbound_type
		: ((ob_info.remark ?? ob_info.address) + ' (' + ob_info.address + ':' + ob_info.port + ')');
	print('ok: ' + sid + ' -> ' + out_tag + ' [' + dest + '], ' +
		length(in_tags) + ' inbound(s)\n');
}

ensure_direct();	/* final fallback: the config always has a direct outbound */

if (!n_profiles) {
	print('no enabled profiles, nothing to generate\n');
	exit(0);
}

if (!access(RUNDIR) && mkdir(RUNDIR, 0700) == null)
	die('cannot create ' + RUNDIR);

if (writefile(OUTPUT, json_pretty(conf, '') + '\n') == null)
	die('cannot write ' + OUTPUT);
system('chmod 600 ' + OUTPUT);	// holds the uuid / password

print('ok: ' + n_profiles + ' profile(s) -> ' + OUTPUT + '\n');
