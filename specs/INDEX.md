# INDEX

Navigation for the specification system of `luci-app-xray`. Formats and update rules live in [META.md](META.md).

## Task → Spec

| Task | Read first | Then |
| ---- | ---------- | ---- |
| Understand the system / onboard | [architecture/overview.md](architecture/overview.md) | [architecture/data-flow.md](architecture/data-flow.md) |
| Add a subscription format or link protocol (vmess://, trojan://, ss://, Clash…) | [domains/subscription-ingestion.md](domains/subscription-ingestion.md) | [contracts/fetched-server-data.md](contracts/fetched-server-data.md) |
| Add or change a UCI option / constructor field | [contracts/uci-schema.md](contracts/uci-schema.md) | [domains/luci-admin-ui.md](domains/luci-admin-ui.md), [domains/config-generation.md](domains/config-generation.md) |
| Add an outbound or inbound constructor type | [domains/config-generation.md](domains/config-generation.md) | [contracts/uci-schema.md](contracts/uci-schema.md), [domains/luci-admin-ui.md](domains/luci-admin-ui.md) |
| Change the generated config (tags, rules, merged model) | [domains/config-generation.md](domains/config-generation.md) | [contracts/generated-xray-config.md](contracts/generated-xray-config.md) |
| Modify start/reload/boot lifecycle | [domains/service-lifecycle.md](domains/service-lifecycle.md) | [architecture/data-flow.md](architecture/data-flow.md) |
| Change the LuCI page, menu, or ACL | [domains/luci-admin-ui.md](domains/luci-admin-ui.md) | [architecture/security-model.md](architecture/security-model.md) |
| Debug "fetch failed" / "config generation failed" / "test failed" | [architecture/data-flow.md](architecture/data-flow.md) | [contracts/fetched-server-data.md](contracts/fetched-server-data.md), [contracts/generated-xray-config.md](contracts/generated-xray-config.md) |
| Security review of a change | [architecture/security-model.md](architecture/security-model.md) | affected contract |
| Release a version / change the release CI | [architecture/ci-release.md](architecture/ci-release.md) | [decisions/009-release-ci-sdk-container.md](decisions/009-release-ci-sdk-container.md) |
| Decide something that constrains future work | [decisions/_template.md](decisions/_template.md) | ADR bar in [META.md](META.md) |

## Dependency Graph

Runtime dependencies between domains, labeled with the contract that carries each crossing:

```
┌────────────────────┐  exec: <sub> / --list <sub>  ┌─────────────────────────┐
│   luci-admin-ui    │ ────────────────────────────▶│  subscription-ingestion │
│  (browser view,    │                              │  (fetch.uc + curl)      │
│   two tabs)        │                              └────────────┬────────────┘
└─────────┬──────────┘                                           │ write
          │ uci write                                            ▼
          │ (uci-schema)                       /var/run/xray-app/sub-<name>.json
          │                                      (fetched-server-data, one per subscription)
          ▼                                                      │ read
┌────────────────────┐      exec (one-shot)   ┌─────────┴────────────┐
│ service-lifecycle  │ ──────────────────────▶│  config-generation   │
│ (init.d, procd,    │  xray run -test, spawn │  (UCI model + caches │
│  ONE instance)     │                        │   → merged config)   │
└─────────┬──────────┘                        └─────────┬────────────┘
          │                    uci read (uci-schema) ▲   │ write
          ▼                                         │   ▼
        xray ◀────────── /var/run/xray-app/config.json
                        (generated-xray-config, tmpfs 0600)
```

Read the contracts before changing any arrow: each one documents its breaking-change checklist.

## Directory

```
specs/
├── META.md                                  formats, update protocol
├── INDEX.md                                 this file
├── architecture/
│   ├── overview.md                          components, process topology, layering rules
│   ├── data-flow.md                         fetch / apply / boot flows, packet path
│   ├── security-model.md                    privileges, permissions, exposure
│   └── ci-release.md                        tag → SDK-container build → apk artifact/release
├── domains/
│   ├── subscription-ingestion.md            fetch.uc
│   ├── config-generation.md                 gen_config.uc (merged generator)
│   ├── service-lifecycle.md                 init.d (procd)
│   └── luci-admin-ui.md                     main.js + menu.d + acl.d
├── contracts/
│   ├── uci-schema.md                        UCI sections: general/subscription/profile/inbound
│   ├── fetched-server-data.md               sub-<name>.json caches + fetch.uc CLI contract
│   └── generated-xray-config.md             merged config.json: tags, rules, -test gate
└── decisions/
    ├── _template.md                         ADR template
    ├── 001-servers-only-subscription-ingestion.md
    ├── 002-ucode-implementation.md
    ├── 003-redirect-tcp-only.md
    ├── 004-package-naming-xray-app.md
    ├── 005-profile-based-merged-generation.md
    ├── 006-per-subscription-fetch-options.md
    ├── 007-fetch-without-apply.md
    ├── 008-fetch-argv-transport.md
    └── 009-release-ci-sdk-container.md       release CI: SDK-container build on tag
```

Entry point for agents: `AGENTS.md` at the repository root points here.
