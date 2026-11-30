# Domain: LuCI Administration UI

## Purpose

Browser-side tabbed page: manage **profiles** (service switch, profile grid with outbound/inbound constructors), the shared **inbound pool**, and **subscriptions** (per-subscription fetch options, Fetch button, cached server lists) — all backed by the `xray-app` UCI config. Wires the page into LuCI's menu and the ACL that authorizes its rpcd calls.

## Key Files

- `luci-app-xray/htdocs/luci-static/resources/view/xray-app/main.js` — the view (two `form.Map`s on one page, page tabs via `data-tab` panes)
- `luci-app-xray/root/usr/share/luci/menu.d/luci-app-xray.json` — registers `admin/services/xray-app` (order 60) → view `xray-app/main`; requires the ACL and read access to UCI `xray-app`
- `luci-app-xray/root/usr/share/rpcd/acl.d/luci-app-xray.json` — ACL `luci-app-xray`: read/write on UCI `xray-app`, exec on `/usr/share/xray-app/fetch.uc`

## Core Types

**Profiles tab** — `form.Map('xray-app')` with:

| Widget | Options | Notes |
| ------ | ------- | ----- |
| `NamedSection general` | `enabled` Flag, `log_level` ListValue | service switch, both `rmempty=false` |
| `GridSection profile` | `enabled` Flag, `outbound_type` ListValue (7 types), `_summary` DummyValue; constructor fields `modalonly` with `depends` sets; `inbounds` DynamicList (ordered names), `subscription` + `server` ListValues for the subscription type | add via name prompt (`uciname` datatype enforces `[A-Za-z0-9_]+`), edit in modal |
| `GridSection inbound` | `type` ListValue (socks/http/dokodemo-door), `listen` Value (ipaddr, optional), `port` Value (port, `rmempty=false`), `sniffing` Flag (dokodemo only) | shared listener pool; port validator reports conflicts with inbounds of other enabled profiles |

Constructor `depends` sets: `address`/`port`/`uuid`/`password`/`method` shown only for their outbound types (`method` is a shadowsocks ListValue incl. the ss2022 `2022-blake3-*` ciphers); `encryption` (Value, post-quantum string from the panel) and `flow` (ListValue: `''` = none, `xtls-rprx-vision` — the only value Xray-core supports) are vless-only; stream options (`network`, `security`, TLS/reality/transport fields) shown for `vless`/`vmess`/`trojan` and gated further by `network`/`security` values — `ech` (Value, ECH config list or resolver URL) only under `security=tls`, `mldsa65_verify` (Value, post-quantum reality verify key) only under `security=reality`, `hu_path`/`hu_host` (Value) only under `network=httpupgrade`, `grpc_multi_mode` (Flag) only under `network=grpc`. Hidden options are never parsed, so a `freedom` profile never stores an `address`.

Dependency values must be a scalar string or an anchored RegExp — LuCI's `isEqual()` compares `typeof` first, so an array value (e.g. `depends('outbound_type', ['vless', 'vmess'])`) silently never matches and the option never renders anywhere (including the edit modal). A set of alternatives is expressed as `/^(vless|vmess|…)$/` (RegExp is a first-class value type in `isEqual`); the object form keeps the AND semantics of combined conditions, with a RegExp per multi-valued member.

**Add-guard** (`sectionNameGuard`, wired as an `handleAdd` override on all three grids): a section name that already exists is rejected with an error notification — libuci's `add()` silently overwrites the staged create record of a duplicate name — and the profile grid additionally rejects the reserved `direct`/`block`, the tags of the shared service outbounds ([ADR-005](../decisions/005-profile-based-merged-generation.md)); the inbound and subscription grids enforce uniqueness only.

**Subscriptions tab** — second `form.Map('xray-app')` with:

| Widget | Options | Notes |
| ------ | ------- | ----- |
| `GridSection subscription` | `url` Value (`^https?://\S+$`), `device_id` Value (auto-generated once per section), `extra_headers` DynamicList (per-item validation), `_status` DummyValue (cache summary), `_fetch` Button | fetch runs from the form state, no Save & Apply required |

Cache payload used by the view (from `fetch.uc --list <sub>`): `{ fetched: <unix ts>, servers: [{ id, remark, address, port, … }] }` — only `id`, `remark`, `address`, `port` are rendered; the credential-bearing `outbound` object stays server-side.

`server` widget behavior: one global ListValue holding the servers of every fetched subscription (labeled `<sub> — <remark> (addr:port)`); the stored value is the plain server `id`, so generation-time resolution inside the chosen subscription's cache is correct even if ids repeat across subscriptions. A stored id missing from every cache fails option validation; a missing id in the profile's own subscription still falls back to the first server at generation time ([contracts/fetched-server-data.md](../contracts/fetched-server-data.md)).

## Flow

The two `form.Map`s mount into `data-tab` panes nested in an inner container inside the view root. `ui.tabs.init()` runs once at `luci-loaded` — before this view is rendered — so the panes are never auto-initialized; `render()` wraps the maps in the panes and calls `ui.tabs.initTabGroup(container.childNodes)` itself. The container exists because `ui.tabs` inserts the tab menu as a sibling above the panes' common parent (`group.parentNode.insertBefore(menu, group)`), and an unmounted view root's `parentNode` is `null` — the root therefore cannot be the panes' parent group. Omitting the init call leaves both panes rendered stacked with no tab bar.

```
page load:
  uci.load('xray-app'):
    for each subscription section with empty committed device_id:
      generate 'owrt-' + 32 hex, uci.set + uci.save()   (staged; committed by
      the next Save & Apply or Fetch save; never regenerated — ADR-006)
  fs.exec(FETCH, ['--list', <sub>]) per subscription → caches { <sub>: cache|null }
      (a failing exec degrades to null, never to a broken page)

Fetch button onclick (row button, or the same button inside the edit modal):
  1. when the edit modal is open for this section: flush a stale validation
     state first (programmatic button activation does not blur the focused
     input, so the widget's keyup/blur-driven validation may not have run),
     then parse the modal map — the just-typed values only reach the
     client-side UCI state through the modal map's widgets; a validation
     failure marks the fields inline and aborts the fetch
  2. take url, device_id, extra_headers from the client-side UCI state
     (committed values plus modal edits and load()-staged deltas); require a
     non-empty URL
  3. ui.showModal('Fetching subscription…')
  4. m_subs.save()       ─▶ stage the form into the rpcd UCI session (never a
     commit); the map re-render also refreshes the grid row with the staged
     values
  5. fs.exec(FETCH, [ <sub>, '--url', <url>, '--device-id', <trimmed value,
     '' allowed>, ['--header', <item>] per non-empty extra_headers item ])
     — every form value travels as an argv flag because staged-but-
     uncommitted UCI values are invisible to fetch.uc: rpcd keeps browser-
     session deltas in a per-session savedir (/var/run/rpcd/uci-<sid>)
     outside the /tmp/.uci default fetch.uc reads ([ADR-008](
     ../decisions/008-fetch-argv-transport.md))
  6. exit == 0 ─▶ hide modal, window.location.reload()
     exit != 0 ─▶ hide modal, error notification with stderr
                 (res.stderr || res.stdout, else 'fetch exited with code N')
     exception ─▶ hide modal, error notification
```

Fetch and commit are independent: the fetch refreshes only `sub-<sub>.json` and never commits, so UCI catches up with the fetched inputs on the next Save & Apply — which is also the only path that regenerates the xray config (commit → procd reload).

## Invariants

- The view never fetches a subscription itself and never reads `sub-<name>.json` — it only executes `fetch.uc` (`--list <sub>`, or fetch mode with the argv flags of [ADR-007](../decisions/007-fetch-without-apply.md)) through the ACL-granted rpcd exec.
- Every persistable control maps to an existing UCI option; the view invents no options. Constructor fields carry `depends` sets so a profile only ever stores options of its own `outbound_type`.
- A subscription's `device_id` is generated exactly once — only while the committed value is still empty — and never regenerated afterwards; `extra_headers` items are validated one by one before the widget accepts them.
- The Fetch handler stages the form (`m.save()`, never a commit) and passes the form's values as argv flags — `--url` with the form url, the device id trimmed-verbatim (empty string included), one `--header` per non-empty header item — before executing, so fetching requires neither Save nor Apply ([ADR-007](../decisions/007-fetch-without-apply.md), [ADR-008](../decisions/008-fetch-argv-transport.md)). Staged-but-uncommitted UCI values are never a transport into fetch.uc (rpcd session savedirs are invisible to it).
- When the edit modal is open, the Fetch handler parses the modal map first — flushing a stale widget validation state beforehand, since programmatic button activation does not blur the focused input — so a fetch always uses the just-typed values; a modal validation failure marks the fields inline and aborts the fetch without executing fetch.uc.
- Option validators follow the LuCI convention `validate(section_id, value)`. `validateHeaderItem` (the `extra_headers` item validator) declares that full signature — a validator declaring only `value` actually receives the section id in its place.
- A `subscription`-typed profile cannot be saved with a subscription that does not exist (the picker lists only real sections) and no server that is not in any fetched cache — the subscriptions-first workflow of the product concept is enforced here.
- A failed fetch surfaces the tool's stderr verbatim in an error notification and skips the reload; the fallback chain is `stderr || stdout || 'fetch exited with code N'`. `fs.exec` results are always consumed via the named `code`/`stdout`/`stderr` properties, never by numeric index.
- The page depends on both the ACL group and UCI read access (menu.d `depends`), so unauthorized sessions never see the page.
- Client-side port-conflict warnings are advisory; the generator's port check remains the hard gate.
- The `inbounds` and `subscription` grids set `nodescriptions = true`: LuCI 25.12 would otherwise render a row of option descriptions as the first table row (`tr.cbi-section-table-descr`). The descriptions remain visible in the edit modal.
- Tab panes mount into an inner container and are initialized via `ui.tabs.initTabGroup(container.childNodes)`; the panes' common parent always has a parent node, because `ui.tabs` inserts the tab menu as a sibling above the group (`group.parentNode.insertBefore`) and the unmounted view root's `parentNode` is `null`.

## Configuration

Menu: path `admin/services/xray-app`, title "Xray", order 60. ACL grants (read and write scopes): `uci: ["xray-app"]`, `file: { "/usr/share/xray-app/fetch.uc": ["exec"] }`. No `po/` translations exist yet — strings ship as the `_()` defaults (including the Russian `Имя: значение` placeholder of `extra_headers`).

## Extension Points

- New outbound/inbound constructor type: add the constructor fields (with `depends`) in `main.js`, the UCI options per [contracts/uci-schema.md](../contracts/uci-schema.md), and the generator branch per [domains/config-generation.md](config-generation.md).
- Translations: add `po/` resources — no structural change needed.
- Per-profile rule editor: would extend the profile grid; generated rules must stay first ([ADR-005](../decisions/005-profile-based-merged-generation.md)).

## Related Specs

- [domains/subscription-ingestion.md](subscription-ingestion.md) — the tool this view executes
- [contracts/fetched-server-data.md](../contracts/fetched-server-data.md) — `--list <sub>` stdout contract
- [contracts/uci-schema.md](../contracts/uci-schema.md) — option ownership and validation matrix
- [../decisions/006-per-subscription-fetch-options.md](../decisions/006-per-subscription-fetch-options.md) — per-subscription device ID generation (view writes, fetch.uc reads)
- [../decisions/007-fetch-without-apply.md](../decisions/007-fetch-without-apply.md) — Fetch runs from argv (form state), no Save & Apply needed
- [../decisions/008-fetch-argv-transport.md](../decisions/008-fetch-argv-transport.md) — why the form url travels as an argv flag (rpcd session savedirs hide staged UCI)
- [architecture/security-model.md](../architecture/security-model.md) — ACL scope, why only fetch.uc is exec-able
