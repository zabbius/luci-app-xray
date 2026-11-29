# ADR-002: ucode for CLI Tools

## Status

Accepted

## Context

The package needs on-device tooling to fetch and parse subscriptions (`fetch.uc`) and to generate JSON configs (`gen_config.uc`). On OpenWrt the realistic implementation choices for root-side CLI logic are POSIX shell (plus helper binaries), Lua, or ucode. The LuCI view itself is browser JavaScript (`main.js`), but it only shells out to `fetch.uc` — the parsing/generation logic must run in a router-side script.

## Decision

Both tools are ucode scripts (`#!/usr/bin/ucode`) using the `fs` and `uci` modules. The package `Makefile` pins this: `LUCI_DEPENDS` includes `+ucode +ucode-mod-fs +ucode-mod-uci` alongside `+curl` and `+xray-core`.

## Consequences

- Positive: native JSON handling (`json()`, `%J`), regular expressions, and a UCI cursor without shelling out to helper binaries; no `jq` dependency.
- Positive: same-language family as the LuCI view (JS-like syntax), so one mental model spans view and tools.
- Negative: ucode is OpenWrt-specific; the scripts are not portable to generic Linux systems.
- Negative: there is no test framework in-tree; behavior verification happens via `xray run -test` (config validity) and manual LuCI flows.

## Alternatives Considered

- **POSIX shell + jq/curl** — rejected: parsing `vless://` URLs (percent-decoding, query strings, IPv6 host:port) and base64 payloads in shell is fragile; `jq` would add another dependency to every install.
- **Lua** — rejected: the legacy LuCI scripting path; JSON support is weaker and it would add Lua-specific modules to the dependency set, while ucode is the current OpenWrt/LuCI standard the rest of the stack (menu.d/acl.d/main.js integration) already assumes.
