# Contract: Generator/Service <-> Xray via merged `config.json` (rules + `-test` gate)

## Boundary Rule

`/var/run/xray-app/config.json` flows one way: `gen_config.uc` builds it from the UCI model and the subscription caches, `init.d` validates and hands it to xray, xray reads it. No component other than the generator may write it, no user may hand-edit it (UCI is the single source of truth — [ADR-005](../decisions/005-profile-based-merged-generation.md)), and it always lives on tmpfs.

## Interfaces

Guarantees of every generated `config.json`:

```javascript
{
  log: { loglevel: <general.log_level> },
  inbounds: [
    // one entry per inbound referenced by an enabled profile, in profile order;
    // tag: '<profile>/<inbound>', protocol per the inbound constructor
    // (socks / http / dokodemo-door with followRedirect + optional sniffing)
  ],
  outbounds: [
    { tag: '<profile>-proxy', …profile constructor or subscription server },  // per enabled profile, in order
    { tag: 'direct', protocol: 'freedom' },   // service outbound, deduplicated, ALWAYS present (fallback route)
    { tag: 'block',  protocol: 'blackhole' }  // only when a blackhole profile exists
  ],
  routing: {
    domainStrategy: 'AsIs',
    rules: [
      // per enabled profile, anti-loop FIRST (relative to its inbound rule):
      { type: 'field', outboundTag: 'direct', ip|domain: ['<server address>'] },
      // then the profile's routing rule:
      { type: 'field', inboundTag: ['<profile>/<inbound1>', …], outboundTag: '<profile>-proxy' }
    ]
  }
}
```

- `freedom`- and `blackhole`-typed profiles do not create `<profile>-proxy` outbounds: their inbound rules point to the shared `direct`/`block` service tags, and no anti-loop rule is generated (there is no remote server to loop into).
- Tags are namespaced by section name; every tag in the config is unique (duplicates are a fatal generation error).
- Two enabled profiles claiming the same `listen:port` (effective defaults included) is a fatal generation error — xray would fail at bind time anyway.

Validation interface: `xray run -test -c /var/run/xray-app/config.json` must exit 0 before procd receives the instance ([domains/service-lifecycle.md](../domains/service-lifecycle.md)).

## Initialization

- `/var/run/xray-app/` is created on demand (0700) by `fetch.uc` and `gen_config.uc`; `config.json` is written pretty-printed (two-space indented) with a trailing newline, then `chmod 600` (it holds uuid/password credentials). The file is wiped on reboot and rebuilt by the start sequence — nothing under `/etc` except UCI.
- There is no template file: the profile model in UCI is the sole input besides the caches ([ADR-005](../decisions/005-profile-based-merged-generation.md)).

## Data Flow Across Boundary

- UCI profiles/inbounds + subscription caches → generator → single merged JSON file → `-test` → running xray.
- Regeneration happens on every start/reload; xray never hot-reads the file — applies are stop/start ([architecture/data-flow.md](../architecture/data-flow.md)).
- Zero enabled profiles: the generator prints `no enabled profiles, nothing to generate`, exits 0 and writes nothing; `init.d` skips the instance (it checks the same gate before invoking the generator).

## Error Propagation

- Generator failures exit non-zero with `gen_config: <reason>` (unknown outbound/inbound type, missing endpoint or credential fields, invalid subscription name, missing or empty cache, port/tag conflicts, unwritable output); `init.d` logs `config generation failed: <output>` and does not start the instance.
- `-test` failures log `xray config test failed: <output>` — equally blocking. Both messages carry the underlying xray/generator diagnostics, so `logread` is the first debugging stop.
- A previous `config.json` stays on disk after a failed generation; the instance still does not start, because generation precedes every start.

## Breaking Change Checklist

If you change the tag scheme, the generated rule set, the service-outbound dedup, the output path/mode, or the validation gate, you MUST update:

- `luci-app-xray/root/usr/share/xray-app/gen_config.uc` (builds / rule order / output)
- `luci-app-xray/root/etc/init.d/xray-app` (config path, gate sequence)
- [contracts/uci-schema.md](uci-schema.md) (fields the generator reads)
- [domains/config-generation.md](../domains/config-generation.md) and [domains/service-lifecycle.md](../domains/service-lifecycle.md)
- [architecture/overview.md](../architecture/overview.md) invariants (single instance, tmpfs, `direct` fallback)
- README's "How it works" table if file roles/flow change
