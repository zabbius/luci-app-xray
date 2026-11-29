# Domain: Service Lifecycle

## Purpose

Wraps xray in procd: decides whether the service runs (`general.enabled` plus at least one enabled profile), regenerates and validates the merged config before every start, supervises the single daemon (respawn, syslog), and re-runs the whole sequence whenever UCI changes. Owns the only invocation path of `gen_config.uc`.

## Key Files

- `luci-app-xray/root/etc/init.d/xray-app` — rc.common/procd init script (`USE_PROCD=1`, `START=95`, `STOP=10`)
- `/var/run/xray-app/config.json` — validated artifact handed to xray

## Core Types

procd instance parameters (all set in `start_service`):

```sh
procd_set_param command /usr/bin/xray run -c /var/run/xray-app/config.json
procd_set_param respawn            # restart on crash
procd_set_param stdout 1           # xray logs → syslog
procd_set_param stderr 1
procd_set_param limits nofile="1000000 1000000"
```

Service triggers: `procd_add_reload_trigger "xray-app"` — any `uci commit xray-app` fires `reload_service()`.

## Flow

```
boot (START=95) ─────────────┐
uci commit xray-app          ├─▶ start_service()
   └─ reload_service():      │
        stop(); start() ─────┘
            │
            ├─ config_get_bool enabled general enabled 0   ── 0 ─▶ return (no instance)
            ├─ count enabled profiles                      ── 0 ─▶ logger -t xray-app
            │                                                      "no enabled profiles,
            │                                                       xray not started"; return 0
            ├─ gen_config.uc 2>&1                 ── fail ─▶ logger -t xray-app
            │                                                 "config generation failed: <out>"
            │                                                 return 1 (no instance)
            ├─ xray run -test -c config.json      ── fail ─▶ logger -t xray-app
            │                                                 "xray config test failed: <out>"
            │                                                 return 1 (no instance)
            └─ procd_open_instance "xray-app" → params above → procd_close_instance
```

`reload_service` is intentionally `stop` + `start`: every apply goes through regeneration and validation instead of a hot reload, so the running instance only ever runs a config that passed `xray run -test`. There is exactly one procd instance regardless of how many profiles are enabled — the merged config carries them all ([ADR-005](../decisions/005-profile-based-merged-generation.md)).

The xray-core package's own init script (`/etc/init.d/xray`) is not used; its factory UCI keeps it disabled ([ADR-004](../decisions/004-package-naming-xray-app.md)) — one supervisor owns the daemon.

## Invariants

- xray is never started against a config that this boot's `gen_config.uc` did not produce and `xray run -test` did not pass.
- The `general.enabled` flag gates every path into procd; disabling removes the instance on the next reload/restart. Zero enabled profiles is a clean no-op (logged, exit 0), not an error.
- Every failure is reported to syslog with tag `xray-app` (visible in `logread`) and leaves the instance stopped; errors from the tools are captured via `2>&1` into the log line.
- Reloads are synchronous stop+start; procd state and UCI state never diverge within an apply.
- The generated config lives on tmpfs (`/var/run/xray-app/config.json`) and is rebuilt by this sequence on every start — boot time regeneration covers the wiped tmpfs.

## Configuration

| UCI `xray-app.general` | Default | Effect here |
| ---------------------- | ------- | ----------- |
| `enabled` | `0` (off until user enables) | gate for start_service |
| (profile sections) | `enabled` 0/1 | counted here; consumed by `gen_config.uc` |

Script constants: `CONF="xray-app"` (UCI name, logger tag, procd instance name), `CONFFILE=/var/run/xray-app/config.json`, `GEN=/usr/share/xray-app/gen_config.uc`.

## Extension Points

- Additional reload triggers (e.g. network events): add `procd_add_reload_trigger` calls in `service_triggers` — keep the gen→test→start sequence untouched.
- Health watchdog or respawn tuning: adjust procd parameters; the validation gate must remain before instance creation.
- Multiple concurrent instances (e.g. profile groups): would break the single-supervisor invariant — requires an ADR first.

## Related Specs

- [domains/config-generation.md](config-generation.md) — the generator this script invokes and gates on
- [architecture/data-flow.md](../architecture/data-flow.md) — full apply/boot sequence diagrams
- [contracts/generated-xray-config.md](../contracts/generated-xray-config.md) — what `-test` validates
- [architecture/security-model.md](../architecture/security-model.md) — why only this layer runs the generator
- [../decisions/004-package-naming-xray-app.md](../decisions/004-package-naming-xray-app.md) — why this script is not xray-core's
