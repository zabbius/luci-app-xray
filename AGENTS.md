# AGENTS.md

OpenWrt feed package `luci-app-xray`: a full LuCI app for xray-core. Users create xray profiles (one outbound plus one or more inbounds each, built with typed UI constructors), manage subscription server lists on a separate tab, and reference a subscription's cached servers from a subscription-type outbound. All enabled profiles are merged into a single generated xray config (tmpfs) and run by one procd-supervised instance. The system spans browser, rpcd, ucode CLI tools, and a supervised daemon — check the specs before crossing any of those boundaries.

## Specifications

Detailed system specs live in `specs/`. Before making structural changes, read the relevant spec:

- Start with `specs/INDEX.md` to find the right document for your task.
- `specs/META.md` defines spec formats and update rules.

Keep specs in sync: any change that alters documented behavior (UCI options, server cache shape, generated-config rules, lifecycle flow, ACL) requires updating the corresponding contract/domain spec in the same change. Decisions that constrain future work and had rejected alternatives go through the ADR process in `specs/decisions/`.
