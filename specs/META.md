# Specification System — luci-app-xray

This document defines the format, rules, and procedures for creating and maintaining project specifications. It is the source of truth for how specs are structured.

## Purpose

Specifications provide AI coding agents with deterministic context about system behavior, interfaces, and architectural decisions. They enable agents to make safe, informed changes without extensive codebase exploration.

This project is an OpenWrt feed package: a LuCI app for xray-core. Users create xray profiles (each with one outbound plus one or more inbounds, built with typed UI constructors), manage subscription server lists on a separate tab, and reference a subscription's cached servers from a subscription-type outbound. All enabled profiles are merged into a single generated config (tmpfs) and run by one procd-supervised instance. There is no single process — components cooperate across process boundaries (browser → uhttpd/rpcd → ucode script; procd → gen_config → `xray run -test` → xray). Specs therefore treat **cross-process contracts** (UCI schema, per-subscription JSON caches, CLI/stdout protocols, the generated merged Xray config) as first-class documents.

## Principles

1. **Self-standing documents** — specs are NOT generated from code. They describe intended behavior; a discrepancy between spec and code indicates a bug (in the code or the spec — determine by context).
2. **Agent-optimized** — predictable structure, explicit cross-references, no filler prose. Every section has a purpose.
3. **Living documents** — updated after code changes that alter documented behavior. Never silently drifting.
4. **Domain-based** — organized by conceptual domains, NOT by file/directory structure.
5. **Contracts are first-class** — cross-process interfaces (UCI, JSON caches, CLI/stdout protocols, generated config) deserve their own documents.

## File Organization

```
specs/
├── META.md                                  this file
├── INDEX.md                                 navigation: task -> spec file(s)
│
├── architecture/                            system-level concerns
│   ├── overview.md                          components and process topology
│   ├── data-flow.md                         fetch / apply / boot pipelines, packet path
│   ├── security-model.md                    privileges, file permissions, network exposure
│   └── ci-release.md                        tag → SDK-container build → apk artifact/release
│
├── domains/                                 conceptual functional areas (single-file)
│   ├── subscription-ingestion.md            fetch.uc: download, parse, cache
│   ├── config-generation.md                 gen_config.uc: merged generation
│   ├── service-lifecycle.md                 init.d: procd wrapper around xray
│   └── luci-admin-ui.md                     LuCI view, menu.d, acl.d
│
├── contracts/                               interfaces across process boundaries
│   ├── uci-schema.md                        UCI sections shared by UI, scripts, init
│   ├── fetched-server-data.md               sub-<name>.json caches + fetch.uc CLI contract
│   └── generated-xray-config.md             merged config.json: tags, rules, -test gate
│
└── decisions/                               Architecture Decision Records
    ├── _template.md                         ADR template
    ├── 001-servers-only-subscription-ingestion.md
    ├── 002-ucode-implementation.md
    ├── 003-redirect-tcp-only.md
    ├── 004-package-naming-xray-app.md
    ├── 005-profile-based-merged-generation.md
    ├── 006-per-subscription-fetch-options.md
    ├── 007-fetch-without-apply.md
    ├── 008-fetch-argv-transport.md
    └── 009-release-ci-sdk-container.md
```

The agent entry point is `AGENTS.md` at the repository root; it points to `INDEX.md` (navigation) and this file (formats and rules). There is intentionally no `WORKFLOW.md` — `AGENTS.md` is the documented spec-system entry point.

## Naming Conventions

- Files: `kebab-case.md`
- Directories within `domains/`: created when a domain requires multiple files (none today)
- `README.md` inside a domain directory: overview and entry point for that domain (unused today; single-file domains are the norm here)
- `_template.md` prefix: template files (not actual specs)
- ADR files: `NNN-kebab-case-slug.md` (three-digit number, kebab-case slug; numbers are unique tree-wide — a duplicate reaching the tree is resolved by renumbering the second-landed record)

## Document Formats

### Domain README (`domains/*.md` or `domains/*/README.md`)

Required sections in order:

```markdown
# [Domain Name]

## Purpose

1-3 sentences. What this domain does in the system.

## Key Files

- `path/from/repo/root/file.ext` — role description

## Core Types

Key type definitions (code blocks) with brief explanations.

## Flow

ASCII diagram or numbered sequence showing the primary happy path.

## Invariants

Bullet list of properties that ALWAYS hold. Use affirmative phrasing.

## Configuration

Key parameters from configuration with defaults and valid values.

## Extension Points

How to add new behavior without breaking existing functionality.

## Related Specs

- [link](relative/path.md) — context of relationship
```

### Domain Detail (`domains/*/<name>.md`)

For individual components within a multi-file domain:

```markdown
# [Component Name]

## Role

1 sentence: what this component does within its domain.

## Key Files

- `path/to/file.ext` — description

## Behavior

Detailed description. May include:
- State machines (ASCII)
- Decision tables
- Pseudocode
- Sequence diagrams

## Error Handling

How this component handles and propagates errors.

## Invariants

Properties that always hold for this component.

## Related Specs

- [link](relative/path.md) — relationship context
```

### Contract (`contracts/*.md`)

```markdown
# Contract: [Layer A] <-> [Layer B]

## Boundary Rule

One sentence: direction of dependency and what is NOT allowed.

## Interfaces

| Interface | Package | Consumed By | Purpose |
| --------- | ------- | ----------- | ------- |

## Initialization

How components are wired together at startup.

## Data Flow Across Boundary

What data crosses the boundary, in what form, in which direction.

## Error Propagation

Rules for wrapping/transforming errors at this boundary.

## Breaking Change Checklist

If you change X, you MUST also update Y.
```

### Architecture (`architecture/*.md`)

```markdown
# [Topic]

## Context

Why this architectural aspect matters.

## [Main Content]

Diagrams, rules, descriptions. Structure varies by topic.

## Invariants

Architectural rules that must never be violated.

## Anti-Patterns

What NOT to do, with brief explanation of why.
```

### ADR (`decisions/NNN-slug.md`)

```markdown
# ADR-NNN: [Title]

## Status

Accepted | Superseded by [NNN](./NNN-slug.md)

## Context

The problem or question that required a decision.

## Decision

What was decided.

## Consequences

Positive and negative impacts on the codebase.

## Alternatives Considered

What was evaluated and why it was rejected.
```

## Cross-References

- Always use relative paths from the `specs/` directory
- Format: `[display text](relative/path.md)`
- For intra-file section references: `[display text](relative/path.md#section-name)` (lowercase, hyphens)
- When referencing source code: backtick path from repo root, e.g. `luci-app-xray/root/usr/share/xray-app/fetch.uc`

## Update Protocol

### When to update specs

- After any change that alters documented behavior, in particular:
  - A UCI section type, option, default, or validation changes → [contracts/uci-schema.md](contracts/uci-schema.md) plus the writing/reading domain specs
  - The `sub-<name>.json` shape, server entry fields, `id` formats, or `fetch.uc` CLI modes/exit codes change → [contracts/fetched-server-data.md](contracts/fetched-server-data.md) and both consumers ([domains/subscription-ingestion.md](domains/subscription-ingestion.md), [domains/config-generation.md](domains/config-generation.md), [domains/luci-admin-ui.md](domains/luci-admin-ui.md))
  - The tag scheme, generated rule set, service-outbound dedup, or the `-test` gate change → [contracts/generated-xray-config.md](contracts/generated-xray-config.md) and [domains/config-generation.md](domains/config-generation.md)
  - The init/start/reload flow or the profile gate changes → [domains/service-lifecycle.md](domains/service-lifecycle.md) and [architecture/data-flow.md](architecture/data-flow.md)
- After adding/removing/renaming interfaces that appear in a contract
- After changing architectural boundaries or invariants
- After a decision that passes the ADR bar — constrains work beyond the immediate change (cross-domain, cross-cutting, or hard to reverse) AND had real alternatives considered and rejected, or contradicts/supersedes an existing ADR or documented invariant — create an ADR; otherwise record it in the affected domain spec

### How to update

1. Read the current spec fully before modifying
2. Preserve the document format (sections, ordering) defined in this META.md
3. Update cross-references if file paths changed
4. After adding or removing a spec file, update `INDEX.md`
5. ADRs with `Status: Accepted` are immutable; create a new ADR to supersede

### Validation checklist

- [ ] All sections from the template are present
- [ ] Cross-references point to existing files
- [ ] Code paths in Key Files are accurate
- [ ] Invariants are stated affirmatively
- [ ] INDEX.md reflects the current file set
