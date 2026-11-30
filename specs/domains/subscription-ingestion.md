# Domain: Subscription Ingestion

## Purpose

Fetches ONE named subscription, extracts **only the servers** (ADR-001: routing, DNS, and inbounds from the provider are dropped), parses `vless://`, `vmess://`, `trojan://` and `ss://` link lists as well as Xray JSON documents, and caches them as a per-subscription JSON list that the config generator and the LuCI view read. Also serves cached lists to the UI via `--list <sub>`.

## Key Files

- `luci-app-xray/root/usr/share/xray-app/fetch.uc` — ucode CLI: fetch (curl), parse (link lists / JSON), cache write, `--list <sub>` printer
- `/var/run/xray-app/sub-<name>.json` — produced caches (tmpfs; format in [contracts/fetched-server-data.md](../contracts/fetched-server-data.md))

## Core Types

Server entry — the unit consumed by `gen_config.uc` and the LuCI view:

```javascript
{
  id: 'vless|<host>|<port>|<network>|<security>|<sni>',   // link-parsed vless
  // id: 'vmess|<host>|<port>|<network>|<security>'        // vmess (alterId/security carried in outbound)
  // id: 'trojan|<host>|<port>|<network>|<security>'       // trojan
  // id: 'ss|<host>|<port>|<method>'                       // shadowsocks
  // id: '<protocol>|<address>|<port>'                     // JSON-subscription entries
  remark: '<#fragment or host:port>',
  address: '<host or IP>',
  port: 443,
  outbound: {                       // verbatim Xray outbound (JSON subscriptions)
    tag: 'proxy',                   // forced tag on link-parsed entries
    protocol: 'vless',
    settings: { vnext: [ { address, port, users: [ { id: '<uuid>', … } ] } ] },
    streamSettings: { network: 'tcp|ws|grpc|xhttp|http', security?: 'tls|reality', …Settings: {…} }
  }
}
```

Cache envelope written to `sub-<name>.json`:

```javascript
{ fetched: 1730000000, servers: [ /* server entries */ ] }
```

## Flow

```
fetch.uc <sub> [--url <u>] [--device-id <id>] [--header 'Name: value']...
  ├─ '--list <sub>' ─▶ print sub-<sub>.json (or '{"fetched": 0, "servers": []}'
  │                    when absent) ─▶ exit 0
  ├─ name validation: [A-Za-z0-9_]+ (cache file safety) else die
  ├─ flags, presence = authoritative ([ADR-007](../decisions/007-fetch-without-apply.md),
  │     [ADR-008](../decisions/008-fetch-argv-transport.md)):
  │     --url <u>         ─▶ replaces section url for this run (the LuCI view
  │                          always passes the form url here)
  │     --device-id <id>  ─▶ replaces section device_id for this run ('' = send
  │                          no HWID headers even when the section has one)
  │     --header <h>      ─▶ replaces section extra_headers for this run (repeatable,
  │                          kept in order, empty values skipped)
  │     unknown '--opt' / missing flag value / second positional ─▶ die
  └─ url: --url flag when given, else UCI xray-app.<sub>.url ─▶ empty ─▶ die
         (staged-but-uncommitted UCI values are NOT visible to this process —
          rpcd keeps browser-session deltas in a per-session savedir outside
          /tmp/.uci, see [ADR-008](../decisions/008-fetch-argv-transport.md))

fetch path:
  every die() logs 'fetch failed: <reason>' via `logger -t xray-app`
      (syslog) in addition to the stderr line, then exits 1
  mkdir -p /var/run/xray-app (0700)
  resolve device_id / extra_headers: argv flag when given (even with an
      empty value), else UCI xray-app.<sub>; build -H args (header_args()):
      device_id non-empty  ─▶ 'x-hwid: <id>' + 'x-device-os: OpenWRT'
                           + 'x-ver-os: <DISTRIB_RELEASE>' (when present)
                           + 'x-device-model: <model>' (/tmp/sysinfo/model, when present)
      extra_headers items  ─▶ passed through verbatim, empty items skipped
      CR/LF in any value   ─▶ die ('… must not contain newline characters')
  curl -fsSL --max-time 30 -A 'v2rayN/7.0' -D RUNDIR/hdrs -o RUNDIR/body '<url>'
  curl failed ─▶ die (temp + header dump removed)
  read header dump, unlink temp and dump, check_hwid_rejection() BEFORE parsing:
      x-hwid-not-supported: true       ─▶ die 'панель требует ID устройства (x-hwid): задайте Device ID в LuCI'
      x-hwid-max-devices-reached: true ─▶ die 'достигнут лимит устройств на панели'
                                           (+ ': ' + base64-decoded announce when present)
  read body, parse_body():
      body starts '{'          ─▶ parse_json: keep outbounds whose protocol ∈
                                   {vless, vmess, trojan, shadowsocks}, first vnext/servers hop
      else (or JSON invalid)   ─▶ base64-normalize (strip ws, url-safe, pad) when no '://',
                                   then split lines and dispatch by prefix:
        vless://  ─▶ parse_vless   (tcp/ws/grpc/xhttp/http; none/tls/reality)
        vmess://  ─▶ parse_vmess   (base64 JSON share format; ws/grpc/xhttp/h2,
                                    tcp+http obfs; tls with sni/fp/alpn)
        trojan:// ─▶ parse_trojan  (tls by default; tcp/ws/grpc)
        ss://     ─▶ parse_ss      (SIP002 base64/plain userinfo @ host:port and
                                    legacy whole-part base64; ?plugin= entries
                                    skipped with a stderr warning)
      unparsable entries are skipped individually
  0 servers parsed ─▶ die (existing cache left untouched)
  write sub-<sub>.json ('%J\n'), print 'N servers fetched'
```

`parse_vless` supported options: transports `tcp` (default), `ws` (path/host header), `grpc` (serviceName/authority/multiMode), `xhttp` (path/mode/host), `http`/`h2` (path/host); security `none` (default), `tls` (sni/fingerprint/alpn), `reality` (sni/fp default chrome/pbk/sid/spx); `flow` kept only for tcp with a security layer. Unsupported legacy insecure-toggle link parameters are ignored and never written to the cached outbound — `parse_vless` reads only the options listed above — because Xray-core rejects configs carrying the removed insecure option, which would break the `-test` gate.

## Invariants

- Every fetch failure (any `die()` path) is logged to syslog under tag `xray-app` (`fetch failed: <reason>`) in addition to the stderr line, so the reason remains visible in `logread` after the UI closes.
- `sub-<name>.json` is written only after a successful download, no panel rejection, **and** at least one parsed server; a failed or rejected run leaves the previous cache intact. Caches of different subscriptions never influence each other.
- The User-Agent is fixed (`v2rayN/7.0`) so panels return the link-list format the parsers understand.
- Fetch options are resolved per run: an argv flag given for an option (even with an empty value) is authoritative and UCI is not consulted for it — otherwise the subscription section's UCI value applies ([ADR-007](../decisions/007-fetch-without-apply.md), [ADR-006](../decisions/006-per-subscription-fetch-options.md), [ADR-008](../decisions/008-fetch-argv-transport.md)). The url follows the same rule: `--url` when given, else UCI. fetch.uc never generates or regenerates `device_id` and never writes UCI; an empty `device_id` (from either source) disables the whole HWID header set.
- Staged-but-uncommitted UCI values are never read by this script: rpcd persists the deltas of a browser (ubus) session in a per-session savedir (`/var/run/rpcd/uci-<sid>`) that only that session resolves, while this process reads `/etc/config` plus the default savedir `/tmp/.uci`. Everything typed into the LuCI form therefore reaches fetch.uc as argv flags ([ADR-008](../decisions/008-fetch-argv-transport.md)).
- HWID rejections are detected on the response-header dump before `parse_body()` runs, so a rejected document cannot mask itself as usable links and never reaches the cache.
- Link-parsed entries always carry a non-empty id/address and `port > 0`; JSON-sourced entries are guaranteed a protocol from the allowlist and a first-hop address — downstream (`gen_config.uc`) re-validates address/port/outbound before use.
- The temp files `RUNDIR/body` and `RUNDIR/hdrs` are always removed after reading (the header dump also when curl fails).
- All fragments of the constructed curl command line that originate outside the script (the URL, the device ID, extra-header values) are shell-quoted with `shq()`; CR/LF is rejected beforehand.
- `--list <sub>` exits 0 both for a present cache and for the empty default; only fetch-mode failures exit non-zero. Subscription names are validated before they reach any file path.

## Configuration

| Source | Key | Default | Notes |
| ------ | --- | ------- | ----- |
| argv (fetch mode) | `--url <u>` | not given → UCI section | per-run override; the LuCI view always passes the form url here ([ADR-008](../decisions/008-fetch-argv-transport.md)) |
| argv (fetch mode) | `--device-id <id>` | not given → UCI section | per-run override; `''` sends no device headers even with non-empty UCI ([ADR-007](../decisions/007-fetch-without-apply.md)) |
| argv (fetch mode) | `--header 'Name: value'` | not given → UCI section | per-run override, repeatable and order-preserving; empty values skipped; any `--header` makes the UCI `extra_headers` list irrelevant for the run |
| UCI `xray-app.<sub>` | `url` | `''` | http(s) URL; validated in the UI, required in fetch mode |
| UCI `xray-app.<sub>` | `device_id` | `''` | device-tracking panels (Remnawave HWID): sent as `x-hwid` plus automatic metadata; generated once by the LuCI view per subscription ([ADR-006](../decisions/006-per-subscription-fetch-options.md)); empty = device headers not sent |
| UCI `xray-app.<sub>` | `extra_headers` | — | `Name: value` items sent verbatim as `-H` headers; `user-agent`/`x-hwid` cannot be overridden (both are set by fetch.uc); CR/LF rejected |
| Code constants | `RUNDIR` | `/var/run/xray-app` | tmpfs, 0700 |
| Code constants | `UA` | `v2rayN/7.0` | panel format selection |
| Code constants | `TIMEOUT` | `30` | curl `--max-time`, seconds |

## Extension Points

- New link protocol: add a `parse_<proto>` function and a branch in `parse_body` next to the existing prefix checks — nothing downstream changes if the parser emits the same server-entry shape.
- New transport or security option inside an existing link format: extend the parser's stream-settings branches; keep the `id` format stable or update [contracts/fetched-server-data.md](../contracts/fetched-server-data.md) and both consumers.
- New JSON-subscription protocol: add the protocol string to `PROTOCOLS`.
- SIP003 plugin support for `ss://`: parse the `plugin` parameter into the outbound's `plugin`/`pluginOpts` fields — today such entries are skipped.
- Clash YAML or other container formats: new branch in `parse_body`; ADR-001 still applies (servers only).

## Related Specs

- [contracts/fetched-server-data.md](../contracts/fetched-server-data.md) — exact cache format, CLI contract, exit codes
- [domains/config-generation.md](config-generation.md) — downstream consumer (selection + validation)
- [domains/luci-admin-ui.md](luci-admin-ui.md) — trigger flow and `--list <sub>` usage
- [../decisions/001-servers-only-subscription-ingestion.md](../decisions/001-servers-only-subscription-ingestion.md) — why everything but servers is dropped
- [../decisions/007-fetch-without-apply.md](../decisions/007-fetch-without-apply.md) — why fetch flags override UCI per run (presence = authoritative)
- [../decisions/008-fetch-argv-transport.md](../decisions/008-fetch-argv-transport.md) — why all form values (including the url) travel as argv flags
- [../decisions/006-per-subscription-fetch-options.md](../decisions/006-per-subscription-fetch-options.md) — why fetch options live in the subscription sections
- [../architecture/security-model.md](../architecture/security-model.md) — quoting, tmpfs permissions
