# Contract: fetch.uc <-> Consumers (`gen_config.uc`, LuCI view) via per-subscription caches + CLI

## Boundary Rule

`luci-app-xray/root/usr/share/xray-app/fetch.uc` is the **sole producer** of server data; `gen_config.uc` and the LuCI view are pure consumers. They never invoke each other, and no consumer may read or write `/var/run/xray-app/sub-<name>.json` except through this contract (file read for the generator, `--list <sub>` stdout for the view).

## Interfaces

CLI (executed as root — by rpcd for the view, standalone/by hand for refresh). `<sub>` is a UCI `subscription` section name and must match `[A-Za-z0-9_]+`:

| Invocation | Exit 0 | Exit ≠ 0 | stdout | stderr |
| ---------- | ------ | -------- | ------ | ------ |
| `fetch.uc <sub>` | cache `sub-<sub>.json` written, ≥1 server | no/invalid subscription name, no url in the section or via `--url`, curl failure, unparseable/empty subscription, bad argv flags | `N servers fetched` | `fetch: <reason>` |
| `fetch.uc <sub> --url <u>` | same | same | same | same |
| `fetch.uc <sub> --device-id <id>` | same | same | same | same |
| `fetch.uc <sub> --header 'Name: value'...` | same | same | same | same |
| `fetch.uc --list <sub>` | always (even without cache) | wrong arg count, invalid name | cache contents or `{"fetched": 0, "servers": []}` + newline | — |

Per-run overrides — presence = authoritative ([ADR-007](../decisions/007-fetch-without-apply.md), [ADR-008](../decisions/008-fetch-argv-transport.md)): a flag given on the command line — even with an empty value — replaces the section's UCI value for this run; options without a flag fall back to UCI (`url`, `device_id`, `extra_headers`; there is no positional URL). The LuCI view always passes the form url via `--url`, because staged-but-uncommitted UCI values are invisible to this process: rpcd keeps browser-session deltas in a per-session savedir (`/var/run/rpcd/uci-<sid>`) outside the `/tmp/.uci` default this process reads. `--device-id ''` sends no device headers despite non-empty UCI; any `--header` (repeatable, order-preserving, empty values skipped) makes the UCI `extra_headers` list irrelevant for the run. argv validation failures (`--url requires a value`, `--device-id requires a value`, `--header requires a value`, `unknown option: …`, `unexpected argument: …`, `no subscription name given`, `invalid subscription name: …`) die before any curl run.

File `/var/run/xray-app/sub-<sub>.json` (tmpfs, dir 0700, written with `%J\n`), one per subscription:

```javascript
{
  fetched: 1730000000,          // unix time of the successful fetch
  servers: [
    {
      id: 'vless|<host>|<port>|<network>|<security>|<sni>',   // link-parsed vless
      // id: 'vmess|<host>|<port>|<network>|<security>'        // link-parsed vmess
      // id: 'trojan|<host>|<port>|<network>|<security>'       // link-parsed trojan
      // id: 'ss|<host>|<port>|<method>'                       // link-parsed shadowsocks
      // id: '<protocol>|<address>|<port>'                     // JSON-parsed
      remark: '<#fragment or host:port>',
      address: '<host or IP>',
      port: 443,
      outbound: { /* verbatim Xray outbound object; tag 'proxy' on link-parsed entries */ }
    }
  ]
}
```

## Initialization

- The runtime directory is created by `fetch.uc` on demand (`mkdir 0700`); after a reboot the tmpfs caches are gone — the view shows the empty state and a `subscription`-typed profile fails generation with `subscription "<sub>" has no cache, fetch it first` until the next fetch.
- No daemon: the contract is stateless files + CLI; every consumer reads at its own trigger time (page load / generation).

## Data Flow Across Boundary

- **fetch → cache**: a successful parse with ≥1 server writes the whole envelope atomically enough for consumers (single `writefile`); a failed run never touches the previous file. Caches of different subscriptions are independent files.
- **cache → generator**: `gen_config.uc` reads the cache of a profile's `subscription` option, matches `id == profile.server` (fallback: first entry with a warning), uses `address`, `port`, `remark`, and the `outbound` object.
- **cache → view**: `fs.exec('fetch.uc', ['--list', sub])` → stdout parsed as JSON in the browser; only `id`, `remark`, `address`, `port` are rendered.

## Error Propagation

- Producer: failures are stderr lines with the `fetch: ` prefix and exit 1 (no name, invalid name, no url in the section, curl failure, unparseable/empty subscription, argv flag validation), and every failure is also logged to syslog (`logger -t xray-app 'fetch failed: …'`); the view surfaces stderr verbatim in an error notification (falling back to stdout, then to the exit code, when both streams are empty).
- Consumer tolerance: an unparseable cache file is fatal for generation; a missing/mismatched `server` id warns and falls back to the first entry; entries lacking valid `address`/`port`/`outbound` are rejected at generation time, not fetch time.
- View tolerance: `--list` exec failure or bad JSON degrades to the empty-list display, never to a broken page.

## Breaking Change Checklist

If you change the envelope or entry shape, `id` formats, CLI modes or flags, stdout formats, or the cache path, you MUST update:

- `luci-app-xray/root/usr/share/xray-app/fetch.uc` (producer) and both consumers — `gen_config.uc` cache resolution and `main.js` `load()`/server picker
- [domains/subscription-ingestion.md](../domains/subscription-ingestion.md) core types, [domains/config-generation.md](../domains/config-generation.md) selection flow, [domains/luci-admin-ui.md](../domains/luci-admin-ui.md) payload notes
- The `RUNDIR`/cache-path constants appear in fetch.uc and gen_config.uc — keep them in sync
- [architecture/security-model.md](../architecture/security-model.md) if permissions or location change (credentials live here)
- This contract's Interfaces table
