# Data Flow

## Context

The app has two user-triggered pipelines (per-subscription Fetch and Save & Apply), one automatic pipeline (boot), and one continuous packet path. Each crosses process boundaries through a contract; knowing the exact sequence prevents agents from "fixing" behavior that is intentional (e.g. the Fetch button fetching from the form state via argv without saving or applying ([ADR-007](../decisions/007-fetch-without-apply.md)), or the stop/start on reload).

## Fetch Flow (browser → rpcd → fetch.uc, one subscription)

```
LuCI view (main.js, Subscriptions tab)   rpcd                    fetch.uc <sub>
──────────────────────────────────────   ────                    ──────────────
1. user edits url / device id /
   headers of subscription <sub>,
   clicks Fetch (no Save & Apply
   required)
2. m_subs.save() ───────────▶ stage the form into the
   (staged write,            rpcd UCI session — the
    never a commit)          section values survive
                             the reload below
3. fs.exec(FETCH, [<sub>, ─▶ exec fetch.uc <sub> ───▶ 4. resolve per option:
      '--device-id', <id>,      --device-id <id>          flag given (even '') ─▶ argv
      '--header', <h>…]         --header 'Name: value'    flag absent ─▶ UCI section
   ] — the form state as                                  (committed values plus
   the user sees it)                                      uncommitted /tmp/.uci deltas
                                                          libuci merges on load)
                                                     5. curl -fsSL -A v2rayN/7.0
                                                        --max-time 30 → RUNDIR/body
                                                     6. parse: JSON outbounds or
                                                        vless/vmess/trojan/ss link list
                                                     7. write sub-<sub>.json
                                                        exit 0, "N servers fetched"
8. reload page ◀── exit 0 ─────┐
   load(): --list <sub> per    │
   subscription → server lists └── exit != 0: reason logged to syslog,
                                   stderr shown as error notification
```

Failure surface: non-zero exit of `fetch.uc` (curl failure, unparseable/empty subscription, invalid name, missing section url, bad argv flags) → the reason is logged to syslog (`logger -t xray-app`) and the view shows stderr in an error notification and does not reload.

The fetch never commits and never triggers the service: it refreshes only `sub-<sub>.json`. Persisting the edited values as committed state (and regenerating/restarting xray with them) is exactly what the Save & Apply flow below does — the two pipelines are independent ([ADR-007](../decisions/007-fetch-without-apply.md)).

## Save & Apply Flow (uci commit → procd reload → merged generate → test → run)

```
LuCI "Save & Apply" (either tab)
  │ uci commit xray-app
  ▼
procd reload trigger (service_triggers) → reload_service()
  │ stop
  ▼
start_service()
  ├─ config_get_bool enabled general enabled 0   ── 0 ─▶ return (service stays off)
  ├─ count enabled profiles                      ── 0 ─▶ logger -t "no enabled
  │                                                      profiles, xray not started";
  │                                                      return 0
  ├─ gen_config.uc                    ── fail ─▶ logger -t "config generation failed: …"
  │                                              return 1 (no instance)
  ├─ xray run -test -c config.json    ── fail ─▶ logger -t "xray config test failed: …"
  │                                              return 1 (no instance)
  └─ procd_open_instance "xray-app"
       command: xray run -c config.json
       respawn, stdout/stderr → syslog, nofile 1000000
```

Inside `gen_config.uc` (root, one shot):

1. Iterate enabled `profile` sections (UCI order); build each one's outbound from its constructor fields, or resolve `subscription`-typed outbounds from `sub-<sub>.json` (server id match, fallback first entry + warning; missing/empty cache is fatal).
2. Build each referenced `inbound` section into a tagged listener (`<profile>/<name>`), claiming its `listen:port` — duplicates across enabled profiles are fatal.
3. Generate routing rules: anti-loop rule (server address → `direct`) first per proxy profile, then all inbound tags of the profile → its outbound; ensure the shared `direct` freedom outbound exists.
4. Write `/var/run/xray-app/config.json` (0700 dir, 0600 file).

## Boot Flow

Identical to the Save & Apply start path: rc.common `START=95` (after networking) runs `start_service()`; `general.enabled=0` (the factory default) keeps the service off until the user enables it in LuCI. `STOP=10`. Regeneration happens every start — there is no boot-specific shortcut, and the wiped tmpfs is repopulated by the same sequence.

## Packet Path (after xray is up)

```
LAN client TCP ──▶ dnsmasq (domain → ipset) ──▶ iptables REDIRECT --to-port 12345 (PREROUTING)
                  ▲ destination rewritten to br-lan address ⇒ dokodemo inbound listens on 0.0.0.0
                  ▼
        xray inbound <profile>/<dokodemo> (dokodemo-door, followRedirect, sniffing http/tls)
                  │ routing (profile-owned): all profile inbound tags → <profile>-outbound
                  │ rule 0 (generated): server address ip/domain → direct  (loop prevention)
                  ▼
        outbound <profile>-proxy → selected server
        (fallback outbound: direct / freedom)

local app ──▶ 127.0.0.1:<port> socks/http inbound ──▶ same profile routing → its outbound
```

Each profile's inbounds route to that profile's outbound only; profiles never share routing targets except the service `direct`/`block` outbounds.

## Invariants

- The Fetch flow never commits and never applies: the form state reaches `fetch.uc` as argv flags (presence = authoritative), with the form staged (`m.save()`) so UCI fallbacks and the post-reload form stay consistent — fetching requires neither Save nor Apply by the user; committed UCI catches up on the next Save & Apply ([ADR-007](../decisions/007-fetch-without-apply.md)).
- `sub-<name>.json` caches are produced only by the Fetch flow and are never written during apply/boot.
- Config regeneration happens on every start/reload; no path starts xray against a stale or unvalidated config.
- A failed generation or failed `-test` leaves the instance stopped and the reason in `logread` (tag `xray-app`).
- Zero enabled profiles is a clean no-op: logged, exit 0, no instance.
- Each profile's anti-loop rule is ahead of its inbound rule; the `direct` outbound is always present.

## Anti-Patterns

- **Fetching from the browser** — CORS, exposure of the URL, and loss of the router-side cache; fetching is router-side by design.
- **Committing or applying inside the Fetch handler** to make form values "visible" — couples the fetch to persistence, bounces the running xray, and persists half-filled forms; the fetch path stages the form and passes argv flags ([ADR-007](../decisions/007-fetch-without-apply.md)), leaving commit to Save & Apply.
- **Skipping the `-test` gate** to "speed up" reload — an invalid generated config must never reach the running instance.
- **Debouncing or deferring `reload_service`** — reload is intentionally stop+start; making it asynchronous would desync procd state with UCI.
- **Caching parsed subscriptions beyond `sub-<name>.json`** — the tmpfs caches are the only copies; adding another store creates dual-source-of-truth bugs.
- **Splitting profiles across multiple xray instances** — breaks the single-instance invariant and doubles memory; profiles belong to the one merged config.
