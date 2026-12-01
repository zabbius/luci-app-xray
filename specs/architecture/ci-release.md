# CI Release Pipeline

## Context

The feed ships no packages of its own; a release is the `.apk` produced from a
`vX.Y.Z` tag by `.github/workflows/release.yml` on GitHub Actions. The apk is
built in the official OpenWrt 25.12 SDK container — the same package format and
dependency resolution a 25.12 router uses — and is installed directly from the
release asset (`apk add --allow-untrusted <file>.apk`, as `deploy.sh` does on a
staging router). Before building, the workflow runs the repository's ucode
test harnesses (`tests/run.sh`, `tests/gen_config.sh`) under a host ucode
interpreter; the build starts only after they pass. The pipeline owns the
release version contract; nothing else produces release artifacts.

## Pipeline

```
push tag v* ──▶ workflow release.yml
                │
                ├─▶ job test (ubuntu-latest): pinned OpenWrt libubox/libuci/ucode
                │      built on the host, then tests/run.sh + tests/gen_config.sh
                │        failure ──▶ no build, no release
                ▼
       job release (needs: test, contents: write)
                │
                ├─▶ guard: PKG_VERSION (luci-app-xray/Makefile) == tag minus 'v'
                │        mismatch ──▶ fail, no build, no release
                ▼
       openwrt/gh-action-sdk
        image  openwrt/sdk:x86_64-openwrt-25.12   (release SDK, apk-native)
        env    PACKAGES=luci-app-xray  FEEDNAME=xrayapp
                │  feeds.conf: default feeds + src-link xrayapp /feed/
                │  feeds update -a → feeds install -f → make package/…/compile
                ▼
       bin/packages/x86_64/xrayapp/luci-app-xray-<ver>-r<N>.apk
                ├──▶ actions/upload-artifact   (run artifact `luci-app-xray-apk`)
                └──▶ softprops/action-gh-release (Release of the tag, apk asset,
                                                 auto-generated notes)
```

On a failed build the SDK's `logs/` directory is uploaded as the run artifact
`build-logs` (best effort, `if-no-files-found: ignore`).

Both apk uploads target only the feed's own directory
(`bin/packages/*/xrayapp/`). The SDK also rebuilds dependency packages
(`xray-core`, `curl`, …) into `bin/packages/<arch>/base` and
`bin/packages/<arch>/packages`; those apks are never attached to the artifact
or the release. Uploads use `overwrite: true`, so re-running the same workflow
run replaces stale artifacts instead of failing on the fixed artifact names.

## Version Contract

- `PKG_VERSION` in `luci-app-xray/Makefile` is the single source of a released
  version. The guard strips the `v` prefix from the tag and requires equality.
- The match is exact, suffixes included: `v0.2.0-rc1` fails when `PKG_VERSION`
  is `0.2.0`. Pre-release distributions are out of scope — a tagged version is
  a release.
- The apk file name carries `PKG_VERSION` and the build release counter
  (`luci-app-xray-0.2.0-r1.apk`); `r<N>` comes from the build system, not from
  the tag.
- A release is identified by its tag; re-pushing an existing tag is not a
  supported release path (delete the release and re-tag from a fresh commit if a
  release must be redone).

## Configuration

| Workflow element | Value | Purpose |
| ---------------- | ----- | ------- |
| Trigger | `push: tags: ['v*']` | releases are tag-driven only |
| Test job | `UCODE=<host ucode>` + `LD_LIBRARY_PATH=/usr/local/lib`, then `tests/run.sh` + `tests/gen_config.sh` | gates the release on the ucode harnesses; libubox/libuci/ucode are built in-job from OpenWrt-pinned sources; `LD_LIBRARY_PATH` is required because the harness bwrap sandbox masks `/etc`, hiding `ld.so.cache`, and `/usr/local/lib` is not a loader default dir |
| Guard step | `sed -n 's/^PKG_VERSION:=//p' luci-app-xray/Makefile` | extracts the package version in the runner checkout |
| `ARCH` | `x86_64-openwrt-25.12` | selects the release SDK container tag; one build for all devices |
| `CONTAINER` | `openwrt/sdk` | pins the image registry to the verified Docker Hub repository |
| `PACKAGES` | `luci-app-xray` | builds exactly the feed's package |
| `FEEDNAME` | `xrayapp` | the repo-mounted feed's name inside the SDK; also the output subdir under `bin/packages/x86_64/` |
| Action pins | `checkout@v7.0.1`, `gh-action-sdk@v11`, `upload-artifact@v7.0.2`, `action-gh-release@v3.0.5` | reproducible pipeline; bump deliberately, in one change with this spec |
| Source pins | libubox `a396f38a8568a1d670c240465cd8d24fdfdf6463` (git.openwrt.org/project/libubox), uci `66127cd76c5d0bd46d5a90302cc6110f53a4e2f8` (github.com/openwrt/uci), ucode `dcfb42fce160eba72cb351875cf3380d6c00270e` (github.com/jow-/ucode) | exact commits the test job builds the host interpreter from; bump deliberately, in one change with this spec |

## Invariants

- Only tags matching `v*` trigger the release workflow; branches and PRs never
  build release artifacts.
- A release apk exists only if the tag matches `PKG_VERSION` — the guard runs
  before the build and fails the job otherwise.
- Release apks are built against the OpenWrt 25.12 release SDK container, one
  `x86_64` build; the package is `arch=all`, so no target matrix exists.
- The artifact is an `.apk` (OpenWrt ≥ 25.12 package format); the pipeline never
  produces `.ipk`.
- Release artifacts contain only the feed's own apk (`bin/packages/*/xrayapp/`);
  apks of SDK-rebuilt dependencies are never attached to the artifact or the
  release.
- The release job runs only after the test job passes (`needs: test`); a
  failing harness blocks the build and the release.
- Packages are unsigned; installation relies on `apk add --allow-untrusted`
  (documented in the README and `deploy.sh`).
- Action references in this workflow are pinned to specific versions, never
  `@main` or other floating refs; transitive actions invoked inside
  `openwrt/gh-action-sdk` are pinned by its maintainer.
- The host interpreter sources (libubox, uci, ucode) of the test job are
  checked out at the exact commits listed under Source pins; a floating
  checkout would let an upstream commit break the release gate outside any
  change in this repository.

## Anti-Patterns

- **Bumping `PKG_VERSION` without cutting the matching tag (or vice versa)** —
  the guard makes this a failed run, not a bad release; fix the tag, don't
  bypass the check.
- **Adding an arch matrix** — the package is `arch=all`; per-target builds
  duplicate byte-identical apks and waste runner time.
- **Switching the build to a snapshot/main SDK** — floating base, non-
  reproducible artifacts; retargeting is a decision that updates `ARCH`, this
  spec and the ADR together ([ADR-009](../decisions/009-release-ci-sdk-container.md)).
- **Producing ipk (24.10-style) artifacts** — retired package format; unsupported
  on the target platform.
- **Committing signing keys or secrets for the release** — none are needed;
  signing is a deferred decision (see ADR-009 alternatives).
- **Hand-uploading apk files to a Release** — bypasses the version contract and
  the SDK build; releases come from the workflow only.

## Related Specs

- [ADR-009](../decisions/009-release-ci-sdk-container.md) — why the SDK container
  build on tags, and the rejected alternatives
- [ADR-004](../decisions/004-package-naming-xray-app.md) — package naming the
  workflow builds (`luci-app-xray`)
- `deploy.sh` (repository root) — local build + staging-router install loop the
  release apk replaces for end users
