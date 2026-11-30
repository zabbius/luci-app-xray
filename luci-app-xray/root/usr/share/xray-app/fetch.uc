#!/usr/bin/ucode
/*
 * Fetch ONE subscription and keep only the servers:
 *   - a base64 (or plain) list of vless://, vmess://, trojan:// or ss:// links, or
 *   - an Xray JSON document (outbounds only).
 * Routing, dns, inbounds and other settings shipped with the subscription are
 * dropped on purpose. Result: /var/run/xray-app/sub-<sub>.json
 *
 *   fetch.uc <sub>       refresh subscription <sub> (url, device_id and
 *                        extra_headers come from the UCI section of <sub>)
 *   fetch.uc <sub> [--url <u>] [--device-id <id>] [--header 'Name: value']...
 *                        per-run overrides: an option given here (even with an
 *                        empty value) replaces the UCI value for this run;
 *                        without any flag the UCI values apply. The LuCI view
 *                        always passes the form url via --url: staged-but-
 *                        uncommitted UCI values are not visible to this
 *                        process (rpcd keeps session deltas outside /tmp/.uci,
 *                        see specs/decisions/008)
 *   fetch.uc --list <sub>
 *                        print the cache of <sub> (used by the LuCI view)
 */
'use strict';

import { readfile, writefile, mkdir, access, unlink } from 'fs';
import { cursor } from 'uci';

const UCI = 'xray-app';
const LOGTAG = 'xray-app';	// syslog tag, same as init.d logger calls
const RUNDIR = '/var/run/xray-app';
const UA = 'v2rayN/7.0';	// panels pick the format by User-Agent, this one yields link lists
const TIMEOUT = 30;
const PROTOCOLS = [ 'vless', 'vmess', 'trojan', 'shadowsocks' ];

/* shell-quote a string for /bin/sh. Must stay declared before die(): ucode
   does not hoist function declarations, so in strict mode a forward reference
   from an earlier-declared function is a runtime ReferenceError. */
function shq(s) {
	return "'" + replace(s, "'", "'\\''") + "'";
}

function die(msg) {
	/* reasons go to syslog too: a fetch failure must be visible in logread
	   even when no browser is watching the UI. Messages may embed externally
	   supplied text (the panel announce header), so shq() keeps the logger
	   line safe. */
	system(sprintf('logger -t %s %s', shq(LOGTAG), shq('fetch failed: ' + msg)));
	warn('fetch: ' + msg + '\n');
	exit(1);
}

/* cache file of one subscription; <sub> is validated before every use */
function sub_cache_path(sub) {
	return RUNDIR + '/sub-' + sub + '.json';
}

/* subscription names become UCI section ids and cache file names */
function valid_name(s) {
	return (match(s, /^[A-Za-z0-9_]+$/) != null);
}

function urldecode(s) {
	if (s == null)
		return s;
	s = replace(s, '+', ' ');
	return replace(s, /%([0-9A-Fa-f]{2})/g, (m, hex) => sprintf('%c', int(hex, 16)));
}

/* base64 variants (url-safe alphabet, missing padding) -> canonical */
function b64norm(s) {
	s = replace(replace(s, /-/g, '+'), /_/g, '/');
	while (length(s) % 4)
		s += '=';
	return s;
}

/* null-safe string coercion: vmess JSON fields may be numbers */
function tostr(v) {
	return (v == null) ? '' : '' + v;
}

/* "a=1&b=2" -> { a: "1", b: "2" } */
function parse_query(q) {
	const out = {};
	if (q == null)
		return out;
	for (let pair in split(q, '&')) {
		if (!length(pair))
			continue;
		const eq = index(pair, '=');
		const key = urldecode(eq < 0 ? pair : substr(pair, 0, eq));
		if (length(key))
			out[key] = (eq < 0) ? '' : urldecode(substr(pair, eq + 1));
	}
	return out;
}

/* "host:port" or "[v6]:port" -> [ host, port ] */
function split_hostport(s) {
	if (substr(s, 0, 1) == '[') {
		const end = index(s, ']');
		return [ substr(s, 1, end - 1), substr(s, end + 2) ];
	}
	const c = rindex(s, ':');
	return (c < 0) ? [ s, '' ] : [ substr(s, 0, c), substr(s, c + 1) ];
}

/*
 * vless://uuid@host:port?type=tcp&security=reality&...#remark
 *   -> { id, remark, address, port, outbound }
 * Supported transports: tcp, ws, grpc, xhttp, http/h2. Security: none, tls, reality.
 */
function parse_vless(link) {
	let rest = substr(link, 8);
	let remark = '';
	const hash = index(rest, '#');
	if (hash >= 0) {
		remark = urldecode(substr(rest, hash + 1));
		rest = substr(rest, 0, hash);
	}
	let q = {};
	const qm = index(rest, '?');
	if (qm >= 0) {
		q = parse_query(substr(rest, qm + 1));
		rest = substr(rest, 0, qm);
	}
	const slash = index(rest, '/');
	if (slash >= 0)
		rest = substr(rest, 0, slash);
	const at = rindex(rest, '@');
	if (at < 0)
		return null;
	const id = urldecode(substr(rest, 0, at));
	const hp = split_hostport(substr(rest, at + 1));
	const host = hp[0];
	const port = int(hp[1]);
	if (!length(id) || !length(host) || !(port > 0))
		return null;

	const net = q.type ?? 'tcp';
	const security = q.security ?? 'none';
	const stream = { network: net };

	if (security == 'tls') {
		const tls = { serverName: q.sni ?? q.host ?? host };
		if (q.fp != null)
			tls.fingerprint = q.fp;
		if (length(q.alpn ?? ''))
			tls.alpn = split(q.alpn, ',');
		stream.security = 'tls';
		stream.tlsSettings = tls;
	}
	else if (security == 'reality') {
		stream.security = 'reality';
		stream.realitySettings = {
			serverName: q.sni ?? q.host ?? host,
			fingerprint: q.fp ?? 'chrome',
			publicKey: q.pbk ?? '',
			shortId: q.sid ?? '',
			spiderX: q.spx ?? '/'
		};
	}

	if (net == 'ws') {
		stream.wsSettings = { path: q.path ?? '/', headers: {} };
		if (q.host != null)
			stream.wsSettings.headers.Host = q.host;
	}
	else if (net == 'grpc') {
		stream.grpcSettings = { serviceName: q.serviceName ?? '' };
		const authority = q.authority ?? q.host;
		if (authority != null)
			stream.grpcSettings.authority = authority;
		if (q.mode == 'multi')
			stream.grpcSettings.multiMode = true;
	}
	else if (net == 'xhttp') {
		stream.xhttpSettings = { path: q.path ?? '/', mode: q.mode ?? 'auto' };
		if (q.host != null)
			stream.xhttpSettings.host = q.host;
	}
	else if (net == 'http' || net == 'h2') {
		stream.httpSettings = { path: q.path ?? '/' };
		if (q.host != null)
			stream.httpSettings.host = [ q.host ];
	}

	const user = { id: id, encryption: 'none' };
	if (q.flow != null && net == 'tcp' && security != 'none')
		user.flow = q.flow;

	return {
		id: sprintf('vless|%s|%d|%s|%s|%s', host, port, net, security, q.sni ?? ''),
		remark: length(remark) ? remark : (host + ':' + port),
		address: host,
		port: port,
		outbound: {
			tag: 'proxy',
			protocol: 'vless',
			settings: { vnext: [ { address: host, port: port, users: [ user ] } ] },
			streamSettings: stream
		}
	};
}

/*
 * vmess://BASE64(json) -> server entry (v2rayN share format):
 * add, port, id, aid, scy, net, type, host, path, tls, sni, alpn, fp, ps.
 */
function parse_vmess(link) {
	let rest = substr(link, 8);
	const hash = index(rest, '#');
	if (hash >= 0)
		rest = substr(rest, 0, hash);
	const qm = index(rest, '?');	/* not part of the format, tolerated */
	if (qm >= 0)
		rest = substr(rest, 0, qm);

	const decoded = b64dec(b64norm(trim(rest)));
	if (decoded == null)
		return null;

	let meta;
	try {
		meta = json(decoded);
	} catch (e) {
		return null;
	}
	if (type(meta) != 'object')
		return null;

	const host = trim(tostr(meta.add));
	const port = int(meta.port ?? 0);
	const uuid = trim(tostr(meta.id));
	if (!length(host) || !(port > 0) || !length(uuid))
		return null;

	const net = length(tostr(meta.net)) ? meta.net : 'tcp';
	const is_tls = (tostr(meta.tls) == 'tls');
	const stream = { network: net };

	if (is_tls) {
		const tls = { serverName: length(tostr(meta.sni)) ? meta.sni : ((length(tostr(meta.host))) ? meta.host : host) };
		if (length(tostr(meta.fp)))
			tls.fingerprint = meta.fp;
		if (length(tostr(meta.alpn)))
			tls.alpn = split(meta.alpn, ',');
		stream.security = 'tls';
		stream.tlsSettings = tls;
	}

	if (net == 'ws') {
		stream.wsSettings = { path: length(tostr(meta.path)) ? meta.path : '/', headers: {} };
		if (length(tostr(meta.host)))
			stream.wsSettings.headers.Host = meta.host;
	}
	else if (net == 'grpc') {
		stream.grpcSettings = { serviceName: tostr(meta.path) };
	}
	else if (net == 'xhttp') {
		stream.xhttpSettings = { path: length(tostr(meta.path)) ? meta.path : '/', mode: 'auto' };
		if (length(tostr(meta.host)))
			stream.xhttpSettings.host = meta.host;
	}
	else if (net == 'http' || net == 'h2') {
		stream.httpSettings = { path: length(tostr(meta.path)) ? meta.path : '/' };
		if (length(tostr(meta.host)))
			stream.httpSettings.host = split(meta.host, ',');
	}
	else if (net == 'tcp' && tostr(meta.type) == 'http') {
		/* plain tcp with http obfuscation */
		stream.tcpSettings = {
			header: {
				type: 'http',
				request: { path: [ length(tostr(meta.path)) ? meta.path : '/' ] }
			}
		};
		if (length(tostr(meta.host)))
			stream.tcpSettings.header.request.headers = { Host: split(meta.host, ',') };
	}

	return {
		id: sprintf('vmess|%s|%d|%s|%s', host, port, net, is_tls ? 'tls' : 'none'),
		remark: length(tostr(meta.ps)) ? meta.ps : (host + ':' + port),
		address: host,
		port: port,
		outbound: {
			tag: 'proxy',
			protocol: 'vmess',
			settings: {
				vnext: [ {
					address: host,
					port: port,
					users: [ {
						id: uuid,
						alterId: int(meta.aid ?? 0) || 0,
						security: length(tostr(meta.scy)) ? meta.scy : 'auto'
					} ]
				} ]
			},
			streamSettings: stream
		}
	};
}

/*
 * trojan://password@host:port?type=tcp&security=tls&sni=..&fp=..#remark
 * Trojan is TLS-based: an absent security parameter means tls.
 */
function parse_trojan(link) {
	let rest = substr(link, 9);
	let remark = '';
	const hash = index(rest, '#');
	if (hash >= 0) {
		remark = urldecode(substr(rest, hash + 1));
		rest = substr(rest, 0, hash);
	}
	let q = {};
	const qm = index(rest, '?');
	if (qm >= 0) {
		q = parse_query(substr(rest, qm + 1));
		rest = substr(rest, 0, qm);
	}
	const at = rindex(rest, '@');
	if (at < 0)
		return null;
	const password = urldecode(substr(rest, 0, at));
	const hp = split_hostport(substr(rest, at + 1));
	const host = hp[0];
	const port = int(hp[1]);
	if (!length(password) || !length(host) || !(port > 0))
		return null;

	const net = q.type ?? 'tcp';
	const security = (q.security == 'none') ? 'none' : 'tls';
	const stream = { network: net };

	if (security == 'tls') {
		const tls = { serverName: q.sni ?? q.host ?? host };
		if (q.fp != null)
			tls.fingerprint = q.fp;
		if (length(q.alpn ?? ''))
			tls.alpn = split(q.alpn, ',');
		stream.security = 'tls';
		stream.tlsSettings = tls;
	}

	if (net == 'ws') {
		stream.wsSettings = { path: q.path ?? '/', headers: {} };
		if (q.host != null)
			stream.wsSettings.headers.Host = q.host;
	}
	else if (net == 'grpc') {
		stream.grpcSettings = { serviceName: q.serviceName ?? '' };
	}

	return {
		id: sprintf('trojan|%s|%d|%s|%s', host, port, net, security),
		remark: length(remark) ? remark : (host + ':' + port),
		address: host,
		port: port,
		outbound: {
			tag: 'proxy',
			protocol: 'trojan',
			settings: { servers: [ { address: host, port: port, password: password } ] },
			streamSettings: stream
		}
	};
}

/* "method:password" -> [ method, password ], null otherwise */
function ss_userinfo(s) {
	if (s == null)
		return null;
	const c = index(s, ':');
	if (c < 0)
		return null;
	const method = substr(s, 0, c);
	const password = substr(s, c + 1);
	if (!length(method) || !length(password))
		return null;
	return [ method, password ];
}

/*
 * ss:// entries, both common layouts:
 *   ss://base64(method:password)@host:port#remark   (SIP002; userinfo may be
 *       plain "method:password" too, usually percent-encoded)
 *   ss://base64(method:password@host:port)#remark   (legacy, whole part)
 * Entries carrying a ?plugin= parameter are skipped with a warning on
 * stderr: the outbound constructor has no SIP003 plugin support yet.
 */
function parse_ss(link) {
	let rest = substr(link, 5);
	let remark = '';
	const hash = index(rest, '#');
	if (hash >= 0) {
		remark = urldecode(substr(rest, hash + 1));
		rest = substr(rest, 0, hash);
	}
	let q = {};
	const qm = index(rest, '?');
	if (qm >= 0) {
		q = parse_query(substr(rest, qm + 1));
		rest = substr(rest, 0, qm);
	}
	if (q.plugin != null) {
		warn('fetch: ss:// entry skipped: SIP003 plugin not supported\n');
		return null;
	}

	let method = null, password = null, hostport = null;

	if (index(rest, '@') >= 0) {
		const at = rindex(rest, '@');
		const userinfo = substr(rest, 0, at);
		hostport = substr(rest, at + 1);

		let mp = ss_userinfo(userinfo);
		if (mp == null) {
			/* base64-encoded userinfo */
			const dec = b64dec(b64norm(userinfo));
			if (dec != null)
				mp = ss_userinfo(dec);
		}
		if (mp == null) {
			/* percent-encoded plain userinfo */
			mp = ss_userinfo(urldecode(userinfo));
		}
		if (mp == null)
			return null;
		method = mp[0];
		password = mp[1];
	}
	else {
		const dec = b64dec(b64norm(trim(rest)));
		if (dec == null)
			return null;
		const at = rindex(dec, '@');
		if (at < 0)
			return null;
		const mp = ss_userinfo(substr(dec, 0, at));
		if (mp == null)
			return null;
		method = mp[0];
		password = mp[1];
		hostport = substr(dec, at + 1);
	}

	const hp = split_hostport(hostport);
	const host = hp[0];
	const port = int(hp[1]);
	method = trim(method ?? '');
	if (!length(method) || !length(password ?? '') || !length(host) || !(port > 0))
		return null;

	return {
		id: sprintf('ss|%s|%d|%s', host, port, method),
		remark: length(remark) ? remark : (host + ':' + port),
		address: host,
		port: port,
		outbound: {
			tag: 'proxy',
			protocol: 'shadowsocks',
			settings: { servers: [ { address: host, port: port, method: method, password: password } ] }
		}
	};
}

/* Xray JSON subscription (e.g. Remnawave): keep proxy outbounds only */
function parse_json(body) {
	let doc;
	try {
		doc = json(body);
	} catch (e) {
		return null;
	}
	if (type(doc) != 'object' || type(doc.outbounds) != 'array')
		return null;

	const out = [];
	for (let ob in doc.outbounds) {
		if (type(ob) != 'object' || type(ob.protocol) != 'string')
			continue;
		if (index(PROTOCOLS, ob.protocol) < 0)
			continue;
		const s = (type(ob.settings) == 'object') ? ob.settings : {};
		const list = (type(s.vnext) == 'array') ? s.vnext : ((type(s.servers) == 'array') ? s.servers : null);
		const first = (list != null && length(list) > 0) ? list[0] : null;
		if (type(first) != 'object' || first.address == null)
			continue;
		push(out, {
			id: sprintf('%s|%s|%s', ob.protocol, first.address, first.port),
			remark: (type(ob.tag) == 'string' && length(ob.tag)) ? ob.tag : (first.address + ':' + first.port),
			address: first.address,
			port: first.port,
			outbound: ob
		});
	}
	return out;
}

function parse_body(body) {
	body = trim(body ?? '');
	if (!length(body))
		return [];

	if (substr(body, 0, 1) == '{') {
		const entries = parse_json(body);
		if (entries != null)
			return entries;
	}

	/* base64 (maybe unpadded, wrapped, url-safe) -> link list */
	let text = body;
	if (index(body, '://') < 0) {
		const decoded = b64dec(b64norm(replace(body, /\s+/g, '')));
		if (decoded != null)
			text = decoded;
	}

	const out = [];
	for (let line in split(replace(text, '\r', ''), '\n')) {
		line = trim(line);
		let entry = null;
		if (substr(line, 0, 8) == 'vless://')
			entry = parse_vless(line);
		else if (substr(line, 0, 8) == 'vmess://')
			entry = parse_vmess(line);
		else if (substr(line, 0, 9) == 'trojan://')
			entry = parse_trojan(line);
		else if (substr(line, 0, 5) == 'ss://')
			entry = parse_ss(line);
		if (entry != null)
			push(out, entry);
	}
	return out;
}

/*
 * Device identity (HWID) support: when a Device ID is configured, identify
 * this router to the panel via the x-hwid header plus automatic metadata;
 * extra_headers UCI list entries ('Name: value') pass through verbatim.
 * Header values originate outside the script, so they are shell-quoted
 * (shq) on the way into system() and CR/LF is rejected beforehand to keep
 * crafted values from smuggling additional request headers.
 */
function reject_crlf(value, what) {
	if (index(value, '\r') >= 0 || index(value, '\n') >= 0)
		die(sprintf('%s must not contain newline characters', what));
}

/* DISTRIB_RELEASE from /etc/openwrt_release, '' when unavailable */
function openwrt_release() {
	const m = match(readfile('/etc/openwrt_release') ?? '',
		/DISTRIB_RELEASE=["']?([^"']*)/);
	return (m != null) ? trim(m[1]) : '';
}

/* UCI list options arrive as array; a plain string value is tolerated too */
function header_list(v) {
	if (type(v) == 'array')
		return v;
	if (type(v) == 'string')
		return [ v ];
	return [];
}

function header_args(device_id, extra_headers) {
	const hdrs = [];

	device_id = trim(device_id ?? '');

	if (length(device_id)) {
		reject_crlf(device_id, 'device_id');
		push(hdrs, 'x-hwid: ' + device_id);
		push(hdrs, 'x-device-os: OpenWRT');
		const ver = openwrt_release();
		if (length(ver))
			push(hdrs, 'x-ver-os: ' + ver);
		const model = trim(readfile('/tmp/sysinfo/model') ?? '');
		if (length(model) && index(model, '\r') < 0 && index(model, '\n') < 0)
			push(hdrs, 'x-device-model: ' + model);
	}

	for (let item in header_list(extra_headers)) {
		item = trim(item ?? '');
		if (!length(item))
			continue;
		reject_crlf(item, 'extra_headers entry');
		push(hdrs, item);
	}

	return hdrs;
}

/* value of header `name` (case-insensitive) from a curl -D dump or null */
function header_value(dump, name) {
	for (let line in split(dump ?? '', '\n')) {
		const c = index(line, ':');
		if (c < 0)
			continue;
		if (lc(trim(substr(line, 0, c))) != lc(name))
			continue;
		return trim(substr(line, c + 1));
	}
	return null;
}

function header_is_true(dump, name) {
	return lc(header_value(dump, name) ?? '') == 'true';
}

/*
 * The panel can refuse device-based subscriptions with dedicated response
 * headers. Detect them before parsing: a rejected document often still
 * contains usable-looking links whose entries must not mask the rejection
 * and must never reach the cache.
 */
function check_hwid_rejection(dump) {
	if (header_is_true(dump, 'x-hwid-not-supported'))
		die('панель требует ID устройства (x-hwid): задайте Device ID в LuCI');

	if (!header_is_true(dump, 'x-hwid-max-devices-reached'))
		return;

	let msg = 'достигнут лимит устройств на панели';
	const announce = header_value(dump, 'announce') ?? '';
	if (substr(announce, 0, 7) == 'base64:') {
		const text = trim(b64dec(substr(announce, 7)) ?? '');
		if (length(text))
			msg += ': ' + text;
	}
	die(msg);
}

const args = ARGV;

/* ---------------- --list <sub>: print the cache of one subscription ------ */
if (length(args) > 0 && args[0] == '--list') {
	if (length(args) != 2)
		die('--list requires exactly one subscription name');
	if (!valid_name(args[1]))
		die('invalid subscription name: ' + args[1]);
	const data = readfile(sub_cache_path(args[1]));
	print(data ?? '{ "fetched": 0, "servers": [] }\n');
	exit(0);
}

/*
 * Fetch mode: fetch.uc <sub> [--url <u>] [--device-id <id>] [--header 'Name: value']...
 *
 * Flags are authoritative overrides: an option passed on the command line
 * (even with an empty value) replaces the committed UCI value for this run,
 * so a caller (e.g. a future cron mode) gets exactly what it asked for and
 * cannot be silently second-guessed by UCI. With no flags at all the UCI
 * values apply unchanged.
 *
 * The url travels as --url: staged-but-uncommitted UCI values are NOT visible
 * to this process. rpcd keeps the deltas of a browser session in a per-session
 * savedir (/var/run/rpcd/uci-<sid>) that only that ubus session resolves; here
 * libuci reads /etc/config plus the /tmp/.uci default savedir, so a url typed
 * into the LuCI form must be passed on the command line (ADR-008).
 */
let sub = null;
let url_flag = null;		/* null = not given (UCI fallback); '' = fetch error */
let device_id = null;		/* null = not given (UCI fallback); '' = suppress HWID headers */
let extra_headers = null;	/* null = not given (UCI fallback); [] = no extra headers */

let i = 0;
while (i < length(args)) {
	const a = args[i];

	if (a == '--url') {
		i++;
		if (i >= length(args))
			die('--url requires a value');
		url_flag = args[i];
	}
	else if (a == '--device-id') {
		i++;
		if (i >= length(args))
			die('--device-id requires a value');
		device_id = args[i];
	}
	else if (a == '--header') {
		i++;
		if (i >= length(args))
			die('--header requires a value');
		if (extra_headers == null)
			extra_headers = [];
		push(extra_headers, args[i]);
	}
	else if (substr(a, 0, 2) == '--') {
		die('unknown option: ' + a);
	}
	else if (sub == null) {
		sub = a;
	}
	else {
		die('unexpected argument: ' + a);
	}
	i++;
}

if (sub == null)
	die('no subscription name given');
if (!valid_name(sub))
	die('invalid subscription name: ' + sub);

const uc = cursor();

/* --url is authoritative for this run (the LuCI view passes the form value:
 * staged-but-uncommitted UCI values never reach this process — see ADR-008) */
const url = (url_flag != null) ? trim(url_flag) : trim(uc.get(UCI, sub, 'url') ?? '');
if (!length(url))
	die(sprintf('subscription "%s" has no url configured', sub));

/* device identity options; empty device_id disables the HWID header set */
if (device_id == null)
	device_id = uc.get(UCI, sub, 'device_id');
if (extra_headers == null)
	extra_headers = uc.get(UCI, sub, 'extra_headers');

const CACHE = sub_cache_path(sub);

if (!access(RUNDIR) && mkdir(RUNDIR, 0700) == null)
	die('cannot create ' + RUNDIR);

const tmp = RUNDIR + '/body';
const hdrs_file = RUNDIR + '/hdrs';

let cmd = sprintf('/usr/bin/curl -fsSL --max-time %d -A %s', TIMEOUT, shq(UA));
for (let h in header_args(device_id, extra_headers))
	cmd += sprintf(' -H %s', shq(h));
cmd += sprintf(' -D %s -o %s %s', shq(hdrs_file), shq(tmp), shq(url));
const rc = system(cmd);

const body = readfile(tmp);
unlink(tmp);
if (rc != 0) {
	unlink(hdrs_file);
	die('curl exited with code ' + rc);
}

const dump = readfile(hdrs_file);
unlink(hdrs_file);
check_hwid_rejection(dump);

const servers = parse_body(body ?? '');
if (!length(servers))
	die('no usable servers found in the subscription');

writefile(CACHE, sprintf('%J\n', { fetched: time(), servers: servers }));
print(sprintf('%d servers fetched\n', length(servers)));
