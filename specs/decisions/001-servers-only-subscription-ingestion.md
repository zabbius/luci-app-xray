# ADR-001: Servers-Only Subscription Ingestion

## Status

Accepted

## Context

A subscription payload — whether a base64/plain list of `vless://` links or a full Xray JSON document (e.g. from panel software like Remnawave) — ships far more than servers: provider-defined routing rules, DNS settings, and even inbound listeners. Applying such a payload wholesale on a home router would let the provider's config override locally owned routing policy, conflict with the router's own firewall/dnsmasq setup, and expose unexpected listeners. The app's purpose is narrow: pick servers from a subscription and run Xray with locally controlled inbounds/routing.

## Decision

`luci-app-xray/root/usr/share/xray-app/fetch.uc` extracts **only server entries** from a subscription — parsed `vless://`, `vmess://`, `trojan://`, `ss://` links, or proxy outbounds (protocols vless/vmess/trojan/shadowsocks) from a JSON subscription — and persists them as the subscription's cache `sub-<name>.json` in `/var/run/xray-app/` (envelope `{fetched, servers[]}`; [contracts/fetched-server-data.md](../contracts/fetched-server-data.md)). `gen_config.uc` consumes only entries of those caches. Routing, DNS, inbounds, and any other settings carried by the subscription are dropped on purpose. Inbound and routing policy is owned locally by the profile model in UCI ([ADR-005](005-profile-based-merged-generation.md)); the LuCI view states the servers-only behavior to the user in its description text.

## Consequences

- Positive: locally owned routing — the UCI profile model is the single authority for inbounds and routing policy; no provider config can bleed into the router.
- Positive: the fetched data stays small, auditable, and version-stable (the `{fetched, servers[]}` envelope, one cache file per subscription).
- Negative: provider-side tricks that rely on shipped routing/DNS cannot be expressed; if a user needs them, they must recreate those rules in their profiles in UCI.
- Negative: every additional subscription format (Clash YAML, other container formats) requires parser work in `fetch.uc`; link lists and Xray JSON documents are covered today.

## Alternatives Considered

- **Merge the subscription's full Xray config** — rejected: provider routing/DNS/inbounds collide with the router's own firewall and dnsmasq selection, and the provider could silently redirect arbitrary traffic; it also makes local routing behavior dependent on remote, unversioned input.
- **Support Clash YAML alongside JSON/links** — rejected for now: a second config dialect plus a YAML parser dependency on-device, with no current need; a new branch in `parse_body` is the documented extension point.
