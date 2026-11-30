# Domain: Config Generation

## Purpose

Builds `/var/run/xray-app/config.json` — the merged config of every enabled profile: per-profile outbounds (constructor fields or subscription-cache servers), per-profile inbounds, and automatically generated routing rules (anti-loop first, then each profile's inbounds → its outbound). Runs before every xray (re)start; its failures block startup ([ADR-005](../decisions/005-profile-based-merged-generation.md)).

## Key Files

- `luci-app-xray/root/usr/share/xray-app/gen_config.uc` — ucode CLI: UCI model read, cache resolution, config build, output write
- `/var/run/xray-app/config.json` — generated output (0600; contains credentials; tmpfs)
- `/var/run/xray-app/sub-<name>.json` — subscription caches consumed for `subscription`-typed outbounds

## Core Types

Outbound tag scheme (section names match `[A-Za-z0-9_]+`):

```javascript
'<profile>-proxy'   // protocol- and subscription-typed outbounds, one per enabled profile
'direct'            // shared freedom outbound (deduplicated across profiles, always present)
'block'             // shared blackhole outbound (only when a blackhole profile exists)
'<profile>/<inbound>'   // inbound tags used by the profile routing rule
```

Anti-loop rule — first routing rule of every proxy profile, keyed by server address type:

```javascript
{ type: 'field', outboundTag: 'direct', ip: ['203.0.113.7'] }      // IP literal / CIDR / contains ':'
{ type: 'field', outboundTag: 'direct', domain: ['example.com'] }  // otherwise
```

## Flow

```
gen_config.uc (run by init.d before every start)
  ├─ read general.log_level (default warning)
  ├─ for each enabled profile (UCI order):
  │    ├─ outbound_type freedom    ─▶ ensure shared 'direct' outbound
  │    ├─ outbound_type blackhole  ─▶ ensure shared 'block' outbound
  │    ├─ outbound_type subscription ─▶ read sub-<subscription>.json:
  │    │      server id match  ─▶ use it
  │    │      missing/empty id ─▶ warn 'not found …, using the first one', use servers[0]
  │    │      validate entry: address non-empty, port > 0, outbound is object
  │    │                        (fatal otherwise; empty/missing cache is fatal)
  │    │      force outbound tag <profile>-proxy
  │    └─ other types ─▶ build from constructor fields (validate endpoint + credential;
  │                      vless user: encryption verbatim, 'none' when unset/empty;
  │                      flow added only when non-empty; shadowsocks: method is
  │                      required and copied verbatim into servers[].method;
  │                      shared stream-settings builder for vless/vmess/trojan:
  │                      transport branches per network — ws_path/ws_host →
  │                      wsSettings, grpc_service_name + grpc_multi_mode →
  │                      grpcSettings.multiMode, hu_path/hu_host →
  │                      httpUpgradeSettings, xhttp/http path/host options;
  │                      ech → tlsSettings.echConfigList under tls,
  │                      mldsa65_verify → realitySettings.mldsa65Verify
  │                      under reality, optional values only when non-empty)
  │    ├─ for each name in profile.inbounds (ordered):
  │    │      inbound section must exist and be type inbound (fatal otherwise)
  │    │      build socks/http/dokodemo-door inbound, tag <profile>/<name>
  │    │      effective listen defaults: 127.0.0.1 (socks/http), 0.0.0.0 (dokodemo)
  │    │      claim port <listen>:<port> (duplicate ─▶ fatal 'port conflict: …')
  │    │      claim tag (duplicate ─▶ fatal)
  │    └─ routing rules: anti-loop rule (proxy profiles only, server address → direct,
  │           added ahead of every inbound rule) + inboundTag[all] → outboundTag
  ├─ no enabled profiles ─▶ print 'no enabled profiles, nothing to generate', exit 0 (no output file)
  ├─ ensure shared 'direct' freedom outbound exists (fallback route)
  ├─ mkdir -p /var/run/xray-app (0700)
  └─ write config.json (pretty-printed, 2-space indent) + chmod 600
       ─▶ print 'ok: <profile> -> <tag> [<target>], N inbound(s)' per profile
```

Inbound constructor output:

| UCI type | Protocol | Fixed settings | Optional |
| -------- | -------- | -------------- | -------- |
| `socks` | socks | `auth: noauth`, `udp: true` | — |
| `http` | http | `{}` (no auth) | — |
| `dokodemo` | dokodemo-door | `network: tcp`, `followRedirect: true` ([ADR-003](../decisions/003-redirect-tcp-only.md)) | `sniffing` (default on, http/tls destOverride) |

## Invariants

- The generated config is the merge of exactly the enabled profiles; disabled profiles contribute nothing (no outbound, no inbounds, no rules). A profile counts as enabled only when `enabled == '1'` — a missing or `'0'` option is disabled; `init.d` (default 0) and the view treat it the same way.
- Every proxy profile's anti-loop rule precedes its inbound routing rule; no rule ever points to a nonexistent tag.
- The `direct` freedom outbound is always present (fallback route and target of every anti-loop rule); service outbounds are shared, never duplicated.
- Any generation failure exits non-zero with a `gen_config: …` message on stderr — the output file is only written on the success path, so a previous config stays in place until a valid one replaces it.
- The output file is written with mode 0600 because it contains the server's uuid/password; the directory is 0700 tmpfs.
- Subscription caches are read-only input here; this script never writes or deletes them.
- Zero enabled profiles is a clean no-op (exit 0, no output file) — `init.d` reports it via syslog and skips the instance.

## Configuration

| UCI | Consumed as | Default (when unset/empty) |
| --- | ----------- | -------------------------- |
| `general.log_level` | `log.loglevel` | `warning` |
| `profile.*` (enabled profiles) | outbounds, inbounds, rules | — |
| `inbound.listen` | inbound listen address | `127.0.0.1` (socks/http), `0.0.0.0` (dokodemo) |
| `profile.subscription` + `profile.server` | cache file + server id | missing id → first server + warning |

## Extension Points

- New outbound constructor type: add a build branch (endpoint validation + settings), extend the UI constructor, and update [contracts/uci-schema.md](../contracts/uci-schema.md).
- New inbound constructor type: add to `INBOUND_TYPES`, the build table and the UI.
- Per-profile extra routing rules: a future `list rules` on the profile appended after its generated rules — the anti-loop rule stays first.
- Changing selection semantics (e.g. remember last server) — keep the missing-id warn-and-fallback behavior or update [contracts/fetched-server-data.md](../contracts/fetched-server-data.md) consumers.

## Related Specs

- [contracts/generated-xray-config.md](../contracts/generated-xray-config.md) — output guarantees, tag scheme, `-test` gate
- [contracts/fetched-server-data.md](../contracts/fetched-server-data.md) — cache format this domain consumes
- [domains/service-lifecycle.md](service-lifecycle.md) — caller, gate sequence
- [../decisions/005-profile-based-merged-generation.md](../decisions/005-profile-based-merged-generation.md) — why generation is profile-based and merged
- [../decisions/003-redirect-tcp-only.md](../decisions/003-redirect-tcp-only.md) — why the dokodemo inbound is TCP-only REDIRECT
