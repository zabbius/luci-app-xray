# ADR-004: Package `luci-app-xray`, Internal Name `xray-app`

## Status

Accepted

## Context

A package's internal resource names (UCI config, init script, tool directory, runtime directory) usually mirror the package name, but the plain `xray` name is already taken on an OpenWrt system: the `xray-core` feed package installs `/etc/config/xray` (its UCI), `/etc/init.d/xray` (its procd script), `/etc/xray/` (example config dir) and `/usr/share/xray/` (its asset datadir). The app depends on `xray-core` for the `/usr/bin/xray` binary, so both packages are installed together and cannot claim the same paths.

## Decision

The package is `luci-app-xray`; every internal resource is named `xray-app`:

- UCI config `/etc/config/xray-app`, init script `/etc/init.d/xray-app` (procd, syslog tag `xray-app`);
- tools under `/usr/share/xray-app/` (`fetch.uc`, `gen_config.uc`);
- runtime dir `/var/run/xray-app/` (subscription caches + generated config);
- LuCI view `view/xray-app/main.js`, menu entry `admin/services/xray-app`, ACL group `luci-app-xray`.

The xray-core package's init script stays installed but dormant: its factory UCI keeps `enabled '0'`, so its service never runs — the app's `xray-app` service is the only supervisor of the daemon.

## Consequences

- Positive: zero file collisions with `xray-core`; both packages install and upgrade cleanly together.
- Positive: the app keeps full ownership of the generation → `-test` → start sequence and its logging contract (`logger -t xray-app`).
- Negative: the strings `xray-core`, `xray` (binary) and `xray-app` (resources) coexist; docs and code must use each precisely.
- Negative: a dormant init script from another package ships on the device — harmless, but visible to operators who inspect `/etc/init.d/`.

## Alternatives Considered

- **Internal name `xray`** — rejected: collides with xray-core's UCI config, init script and directories; package installation would fail or overwrite foreign files.
- **Reuse xray-core's init script and UCI config** (write the merged config into its paths, toggle its `enabled`) — rejected: its script performs no `xray run -test` validation, its reload trigger listens to `uci commit xray` instead of the app's config, generation still needs an app-owned component, and the app would couple to the internal format of a foreign package's script; see [ADR-005](005-profile-based-merged-generation.md).
