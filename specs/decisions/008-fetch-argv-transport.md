# ADR-008: Fetch form values travel as argv flags (url included)

## Status

Accepted. Amends [ADR-007](./007-fetch-without-apply.md): the fetch-without-apply decision stands, but its transport premise ("the typed url reaches fetch.uc through the staged section") is superseded by this record.

## Context

The LuCI view fetches a subscription without Save & Apply (ADR-007). `device_id` and `extra_headers` were already passed to `fetch.uc` as argv flags, but the url was deliberately left out of the argv: the view only staged the form into the rpcd UCI session, relying on fetch.uc reading `xray-app.<sub>.url` from the staged section ("staged deltas are visible" via libuci's `/tmp/.uci` merge).

On current OpenWrt this is false. The rpcd `uci` object isolates each ubus session: `rpc_uci_set_savedir()` points the session's libuci savedir at `/var/run/rpcd/uci-<session>/`, and every browser-initiated `uci add`/`set` writes its delta there. `fetch.uc` is spawned by rpcd's `file/exec` as an independent process; its cursor reads `/etc/config` plus the default savedir `/tmp/.uci` and therefore never sees browser-session deltas. Result: fetching a freshly created or edited subscription always failed with `subscription "<name>" has no url configured` (reproduced on OpenWrt 25.12.6 against rpcd-2026.10.04, including a headless-browser run of the exact UI flow: add → edit → fetch → save → row fetch).

## Decision

Every value typed into the fetch form travels to `fetch.uc` as an argv flag:

- `fetch.uc` gains `--url <u>` with the same semantics as the other flags: presence = authoritative (an empty value fails the run with the usual "no url configured" message); without the flag the section's UCI url applies. This keeps standalone/cron-style use working unchanged.
- The view always passes `--url <form url>`; the guard "Cannot fetch: enter the subscription URL first" stays for a genuinely empty form url.
- When the edit modal is open, the Fetch handler parses the modal map first (flushing a possibly stale widget validation state, since programmatic button activation does not blur the focused input). The just-typed values thereby reach the client-side UCI state that feeds the argv, and a validation failure aborts the fetch with inline field errors.

## Consequences

Positive:

- Fetching works for unsaved subscriptions and unsaved edits — the product's subscriptions-first workflow holds without Save & Apply.
- The form values the fetch uses are exactly the ones on screen; the row and the fetch agree by construction.
- The `sub-<name>.json` caches and the fetch exit-code/stderr contract are unchanged; `--list` is untouched.

Negative:

- argv length now carries the url (a very long subscription url adds argv bytes to the rpcd `file/exec` call; not a practical concern at current sizes).
- Two subtleties must be kept in mind by future changes: the stale-widget-validation flush before parsing the modal, and the LuCI validator convention `validate(section_id, value)` — `validateHeaderItem` must keep its full signature, otherwise `extra_headers` silently fails validation with the section id in place of the value.

## Alternatives Considered

- **Commit before fetch** (`uci apply` in the fetch path): would make the staged url visible, but violates the "fetch never commits" rule of ADR-007, triggers a procd reload/config regeneration as a side effect of a fetch, and destroys the fetch-without-apply property.
- **Have the view write `/tmp/.uci` directly** (the default savedir): no supported API exists for a browser to target that directory through rpcd, and writing UCI state outside the session model would corrupt the session isolation rpcd provides.
- **Let fetch.uc read the browser session's savedir** (`/var/run/rpcd/uci-<sid>/`): the view does not know the session dirname rpcd derives internally, the path is an rpcd implementation detail, and the savedir dies with the session — coupling the producer to it would be fragile.
- **A commit-less "export" endpoint in rpcd**: out of scope for a feed package; requires patching rpcd itself.

## Related

- [ADR-007](./007-fetch-without-apply.md) — fetch without Save & Apply; flags are per-run authoritative overrides
- [ADR-006](./006-per-subscription-fetch-options.md) — per-subscription fetch options
- [contracts/fetched-server-data.md](../contracts/fetched-server-data.md) — fetch.uc CLI contract (`--url` row)
- [domains/luci-admin-ui.md](../domains/luci-admin-ui.md) — Fetch handler flow (modal parse, argv)
- [domains/subscription-ingestion.md](../domains/subscription-ingestion.md) — flag resolution rules
