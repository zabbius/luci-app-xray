# ADR-009: Release CI Builds in the Official OpenWrt 25.12 SDK Container

## Status

Accepted

## Context

The feed has no distribution channel of its own: a release is an `.apk` file the
user installs on a router (`apk add --allow-untrusted`, as `deploy.sh` does).
Producing that apk requires the OpenWrt build system — the local buildroot is a
developer machine convenience and cannot exist on a CI runner (a full toolchain
build is gigabytes and hours per job). The package manager of the supported
target platform is apk (OpenWrt 25.12 and newer; opkg/ipk is retired), and the
package itself carries no compiled code: `luci.mk` derives `LUCI_PKGARCH=all`
from the absence of a package `src/Makefile` ([ADR-004](004-package-naming-xray-app.md)
names the package), so one build covers every device architecture. Adding
compiled code (a `src/Makefile`) makes the package arch-dependent and requires
a target matrix.

## Decision

Releases are produced by the GitHub Actions workflow `.github/workflows/release.yml`:

- triggered only by pushing a tag matching `v*`;
- the tag must equal `PKG_VERSION` in `luci-app-xray/Makefile` (`v0.2.0` ⇔
  `0.2.0`) — the workflow fails otherwise;
- the package is built by [openwrt/gh-action-sdk](https://github.com/openwrt/gh-action-sdk)
  in the official release SDK container `openwrt/sdk:x86_64-openwrt-25.12`
  (single build — the package is `arch=all`);
- the resulting `.apk` is published twice: as a workflow-run artifact and as an
  asset of the GitHub Release created for the tag (release notes auto-generated).

Action versions are pinned (`actions/checkout`, `actions/upload-artifact`,
`openwrt/gh-action-sdk`, `softprops/action-gh-release`); packages are unsigned
(consumers install with `--allow-untrusted`).

## Consequences

- Positive: every release apk is reproducibly built against the same official
  SDK release, independent of any developer's buildroot state.
- Positive: the version contract (tag ⇔ `PKG_VERSION`) is enforced mechanically;
  a mismatched tag cannot produce a release.
- Positive: no secrets or signing infrastructure are required.
- Negative: the release pipeline is coupled to the OpenWrt 25.12 SDK line; when
  the project retargets a newer OpenWrt release, the workflow's `ARCH` value and
  this record must be updated together ([architecture/ci-release.md](../architecture/ci-release.md)).
- Negative: first-time contributors cannot produce a release locally and get the
  exact CI artifact without the SDK (the local buildroot produces a compatible
  apk, but the release artifact is the CI one).

## Alternatives Considered

- **Full buildroot on the CI runner** — rejected: compiling a toolchain is
  gigabytes and hours; there is no supported way to run the project's own
  `src-link` buildroot on a hosted runner reproducibly.
- **Snapshot (main) SDK container** — rejected: a floating base produces
  non-reproducible artifacts and can break the pipeline at any upstream commit;
  the release artifact must correspond to a stable platform line.
- **Build ipk against OpenWrt 24.10** — rejected: ipk is the retired package
  manager; the target platform (25.12+) cannot install it without conversion.
- **Hand-rolled SDK download script instead of gh-action-sdk** — rejected:
  duplicates an OpenWrt-maintained action (feeds wiring, artifacts relocation,
  log capture are already handled), with more code to keep in sync.
- **Signed package feeds (`PRIVATE_KEY`/`KEY_BUILD`)** — deferred: signing buys
  integrity only for feed-based installation; releases are installed directly
  from the Release asset with `--allow-untrusted`. Can be added later without
  changing the pipeline shape.
