# ADR-006: Per-Subscription Fetch Options

## Status

Accepted

## Context

The product concept supports many subscriptions, each fetched independently and cached under its own name. Subscription panels with per-device tracking (Remnawave HWID) count one device slot per identity: without the `x-hwid` request header they return an empty server list or refuse with `x-hwid-not-supported: true`, and they lock the subscription with `x-hwid-max-devices-reached: true` when the slot count is exhausted. A router fetching three panels therefore needs three identities, not one, and each identity must stay identical across fetches, page reloads, and reboots. The fetch is a stateless CLI run repeated on every user action, and the system's boundary rule ([contracts/uci-schema.md](../contracts/uci-schema.md)) allows only the LuCI view to write UCI — the ucode tools read it.

## Decision

Fetch options live in the named `subscription` sections: each subscription owns `url`, `device_id` and `extra_headers`. `fetch.uc <sub>` resolves them from the section of `<sub>` and writes the cache to `/var/run/xray-app/sub-<sub>.json`; `fetch.uc --list <sub>` prints that cache — section names and cache file names map 1:1.

A subscription's `device_id` is generated exactly once by the LuCI view — `owrt-` + 32 hex from `crypto.getRandomValues` — on the first encounter of an empty committed value, and staged with `uci.set` + `uci.save()`; the regular Save & Apply commits it, and the view never regenerates it afterwards. The ID identifies the router instance, deliberately not its hardware, and stays user-visible and editable. `fetch.uc` reads it on every fetch and sends `x-hwid` plus automatic metadata (`x-device-os: OpenWRT`, `x-ver-os` from `/etc/openwrt_release`, `x-device-model` from `/tmp/sysinfo/model`, the latter two only when present); an empty `device_id` disables the whole header set. `extra_headers` items pass through verbatim around it. Per-run overrides of these options are covered by [ADR-007](007-fetch-without-apply.md).

## Consequences

- Positive: subscriptions are independent units — create, fetch, delete one without touching the others; each panel gets its own stable device identity.
- Positive: the identity survives reboots and upgrades (UCI conffiles) and is stable from the first commit on — no re-generation, no slot churn.
- Positive: no hardware coupling — replacing or re-flashing a router keeps its panel device slot if the config (or just the ID) is carried over, and the operator can clone a slot deliberately by copying the ID.
- Positive: the UCI boundary stays intact — the view is still the only writer; `fetch.uc` reads section-scoped options and never writes or generates anything.
- Negative: subscription section names are user-visible identities; renaming a section (LuCI del/add) orphans its cache until the next fetch.
- Negative: an empty `device_id` silently disables the HWID header set for that subscription — a HWID panel then answers with an empty list or `x-hwid-not-supported`, surfaced only through the fetch error path.
- Negative: a config backup restored on another router clones the device identity; the operator must change one of the IDs to keep two devices distinct.

## Alternatives Considered

- **Global fetch options on the `main` section** (one `url`, one `device_id`, one header set for all subscriptions) — rejected: three panels with per-device limits would share one device slot and one URL; per-subscription isolation is the point of the subscription model.
- **Hash of machine-id + MAC address as the device identity** — rejected: the ucode shipped by OpenWrt has no digest facility (`DIGEST_SUPPORT=OFF` in `package/utils/ucode`), so the hash cannot be computed in-script; and hardware-derived identity couples the panel slot to the hardware — a router replacement would silently consume a new device slot even when the operator wants to keep the old one by copying the config.
- **`fetch.uc` generating and writing `device_id` to UCI** — rejected: violates the boundary rule that ucode tools never write UCI; the write path would need rpcd session credentials the CLI does not have.
- **Generic headers only, no `x-hwid`** — rejected: HWID panels key device slots on `x-hwid` specifically; without it they return an empty list or refuse with `x-hwid-not-supported`, and nothing would guarantee the same device identity across fetches anyway.
- **Rotating the ID on every fetch** — rejected: panels count devices per ID, so rotation burns device slots until `x-hwid-max-devices-reached` locks the subscription; stability of the ID is the whole point.
