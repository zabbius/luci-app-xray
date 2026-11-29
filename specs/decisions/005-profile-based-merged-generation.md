# ADR-005: Profile-Based Merged Single-Instance Generation

## Status

Accepted

## Context

The generated Xray config must track values the user changes in LuCI and reflect several independently managed setups at once: users create many xray profiles, each with its own outbound (built by typed UI constructors or resolved from a subscription cache) and one or more inbounds. Neither a fixed-purpose config nor a user-owned template can express that model, and running one xray process per profile would multiply the memory footprint of a Go daemon on router-class hardware.

## Decision

Profiles are UCI sections of `xray-app`. `gen_config.uc` builds ONE merged config from all enabled profiles:

- each profile contributes its outbound, tagged `<profile>-proxy`; the `freedom`/`blackhole` service outbounds are deduplicated into shared `direct`/`block` tags across profiles, and a `direct` freedom outbound always exists as the fallback route;
- routing rules are generated per profile: an anti-loop rule (the proxy server address, IP/CIDR or domain → `direct`) precedes the profile's rule mapping all of its inbound tags (`<profile>/<inbound>`) to its outbound;
- conflicts are fatal at generation: two enabled profiles claiming the same `listen:port`, or duplicate tags, abort the run with an explanatory error — nothing starts;
- the output is `/var/run/xray-app/config.json` on tmpfs (dir 0700, file 0600): it contains credentials, is derived entirely from UCI and the subscription caches, and is rebuilt on every service start, so nothing persistent survives an uninstall or reboot;
- there is no template or other secondary config file — the profile model in UCI owns inbounds, outbounds and routing policy ([ADR-001](001-servers-only-subscription-ingestion.md) keeps subscription payloads to servers only);
- `init.d` starts exactly one procd instance for the merged config, gated by `general.enabled` plus the presence of at least one enabled profile.

## Consequences

- Positive: one xray process regardless of profile count — the daemon's memory footprint is paid once.
- Positive: locally owned routing survives by construction (the UI constructors and the generator are the only authors); no provider data can bleed in.
- Positive: the credential-bearing artifact lives on tmpfs; no persistent cleanup on uninstall, nothing to leak from backups of `/etc`.
- Negative: generation is all-or-nothing — a broken profile blocks the start of every profile until fixed; mitigated by UI-side port validation and the `logread` error contract.
- Negative: log level and `domainStrategy` are per-config (global), not per-profile.
- Negative: port collisions between enabled profiles surface only at generation time; the UI warns, the generator is the hard gate.

## Alternatives Considered

- **User-editable `template.json` with placeholder substitution** (a single fixed-purpose config: two hardcoded inbounds, one selected server as the `proxy` outbound, routing rules hand-edited in the template; `gen_config.uc` substitutes `{{placeholder}}` tokens and injects the server plus an anti-loop rule) — rejected: it cannot express N profiles with their own inbounds and outbounds; keeping it alongside the profile model would create two authorities for inbounds/routing that fight each other; routing policy would effectively live in a file users hand-edit instead of the typed UCI model, and every rule change would bypass the UI's validation; an unknown placeholder is a fatal generation error and the template must stay valid JSON after substitution, so a broken template blocks startup with diagnostics far from the cause.
- **One procd instance per profile** — rejected: multiplies RAM by the profile count and multiplies supervisors to manage; the merged instance is the reason profiles stay cheap.
- **Reuse xray-core's init script and UCI config for the merged file** — rejected: it has no `-test` gate and listens to the wrong reload trigger; see [ADR-004](004-package-naming-xray-app.md).
