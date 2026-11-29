# ADR-007: Fetch Runs from argv, without Save & Apply

## Status

Accepted

## Context

Fetching and committing are unrelated actions: a fetch only refreshes the subscription's cache in `/var/run/xray-app/`, while Save & Apply is the commit path that triggers the procd reload and regenerates the xray config. Still, a fetch must honor the values the user currently sees in the form — including a generated-but-uncommitted device id — without turning a half-filled form into committed state and without bouncing the running xray.

What a flag-less CLI run would read depends on UCI staging state, and a probe (run against the target ucode/libuci under the `tests/run.sh` harness) settled the semantics: a fresh ucode `uci.cursor()` **merges uncommitted `/tmp/.uci/<config>` deltas** — after staging `device_id` and an `extra_headers` item without any commit, `fetch.uc` fetched the staged state and sent the staged values. `uci commit` merely materializes deltas into `/etc/config`; it adds nothing the fetcher can see. Conversely, values that were never staged (edited in the browser only) are invisible to every router process.

## Decision

`fetch.uc` accepts per-run overrides and resolves each fetch option by **presence = authoritative**:

```
fetch.uc <sub> [--device-id <id>] [--header 'Name: value']...
```

A flag given on the command line — even with an empty value — replaces the subscription section's UCI value for this run; options not given fall back to UCI ([ADR-006](006-per-subscription-fetch-options.md)). `--device-id ''` suppresses the whole HWID header set; any `--header` (repeatable, order-preserving, empty values skipped) makes the UCI `extra_headers` list irrelevant for this run. The URL itself always comes from the subscription's section — there is no positional URL argument.

The LuCI Fetch handler stages the form into the rpcd UCI session (`m.save()` — a staged write, never a commit) and passes the form's current values as arguments — `--device-id` with the trimmed field value (an emptied field means an anonymous fetch), one `--header` per non-empty `extra_headers` item — before executing, so the fetch sees the values the user sees and requires neither Save nor Apply **by the user**: no commit happens in the fetch path, the running xray keeps serving the previously applied config, and Apply remains the only path that commits and regenerates. The staging also keeps the UCI fallbacks consistent with the form.

UCI stays the persistent store and the fallback for standalone CLI runs (`fetch.uc <sub>`, `fetch.uc --list <sub>` by hand or from cron).

## Consequences

- Positive: fetch works on the current form state — edited headers, device id, and a generated-but-uncommitted device id are honored without committing anything ([domains/subscription-ingestion.md](../domains/subscription-ingestion.md) flow, [contracts/fetched-server-data.md](../contracts/fetched-server-data.md) CLI table, [domains/luci-admin-ui.md](../domains/luci-admin-ui.md) Fetch flow).
- Positive: fetch and service regeneration are cleanly separated; a fetch never commits, never bounces the running xray, and never turns a half-filled form into committed state.
- Positive: standalone callers (cron mode, scripts) get explicit per-run inputs and cannot be second-guessed by UCI.
- Negative: argv values are untrusted input to a root-executed script — the mitigations (`reject_crlf` before the command line is built, `shq()` around every externally supplied fragment) cover argv-sourced values ([architecture/security-model.md](../architecture/security-model.md)).
- Negative: the committed UCI values can lag behind the last fetch until the next Save & Apply — the fetch stages the form, it never commits.
- Negative: flag-less hand runs read committed values merged with whatever uncommitted `/tmp/.uci` deltas exist (the probed libuci merge — e.g. after a hand `uci set` without commit); such leftovers silently participate in the run. Explicit flags avoid this; the behavior is documented, not hidden.

## Alternatives Considered

- **Save & Apply (uci commit) before fetching** — rejected: commit is the service trigger; it would restart the running xray (stop/start + regeneration) on every fetch, persist half-filled forms, and still not cover values the user deliberately kept out of UCI.
- **Resolve everything from UCI, with the Fetch button saving the form first** (the fetch reads committed values merged with staged deltas) — rejected: the save-inside-fetch existed only to smuggle form state across the exec boundary, and the resulting mixture of staged and committed state in one run is exactly what operators found confusing; the argv flags make the effective inputs explicit.
- **Reading rpcd staged deltas in `fetch.uc`** (parse the staging area directly when flags are absent) — rejected: the staging layout and its delta format are undocumented rpcd/LuCI internals, not a stable interface; it would couple the CLI to browser-session artifacts and still not see values that were never staged.
- **Positional `<url>` argument as a per-run URL override** — rejected: the staged-UCI path already carries the form state to the fetch (libuci merges `/tmp/.uci` deltas on load, see Context), so a second URL channel only complicates the grammar; the per-run need is fully covered by `--device-id`/`--header`, and the URL is a per-subscription property anyway.
