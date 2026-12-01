# luci-app-xray

A full LuCI app for [xray-core](https://github.com/XTLS/Xray-core) on OpenWrt.
Manage **xray profiles** (one outbound plus one or more inbounds each), build
inbounds and outbounds with **typed UI constructors**, and connect to panels
through **subscriptions** — all rules are generated for you, and everything
runs as a **single supervised xray instance**.

* **Profiles** — as many as you like, each with its own outbound and a set of
  inbounds. Every enabled profile becomes part of one generated config; the
  routing is automatic: all inbounds of a profile go to its outbound, and the
  proxy server address is sent `direct` first (loop protection).
* **Constructors** — outbound types `freedom` (direct), `blackhole` (block),
  `vless`, `vmess`, `trojan`, `shadowsocks` and a special **subscription**
  type; inbound types socks, http and transparent (`dokodemo-door` for an
  iptables REDIRECT).
* **Subscriptions** — a separate tab: create a subscription (URL, device ID,
  extra headers), let the router fetch it, then pick one of its cached
  servers from a profile's subscription-type outbound. Only **servers** are
  taken from a subscription — the routing, DNS and inbounds a provider ships
  are discarded.
* **One instance** — all enabled profiles are merged into a single
  `/var/run/xray-app/config.json` (tmpfs, rebuilt and validated with
  `xray run -test` on every start) and run by one procd-supervised process.

## Install from release

Every `vX.Y.Z` tag is built by CI against the official OpenWrt 25.12 SDK and
published as an `.apk` asset on the
[releases page](https://github.com/zabbius/luci-app-xray/releases). Copy the
asset to the router and install it (OpenWrt 25.12 or newer):

```
apk add --allow-untrusted ./luci-app-xray-0.0.1-r1.apk
```

Release packages are unsigned — `--allow-untrusted` is required (the same
flag `deploy.sh` uses for staging installs).

## Hooking into the build

The repository is a regular feed: the package lives in the
`luci-app-xray/` subdirectory of the feed root. Add to `feeds.conf.default`
of your fork:

```
src-git xrayapp https://github.com/<you>/luci-app-xray.git;master
```

or, for local development (no push needed per iteration):

```
src-link xrayapp /home/zab/Git/luci-app-xray
```

Then:

```
./scripts/feeds update xrayapp
./scripts/feeds install luci-app-xray
make menuconfig            # LuCI -> Applications -> luci-app-xray
make package/feeds/xrayapp/luci-app-xray/compile V=s
```

`xray-core` comes from the `packages` feed (`net/xray-core`) and provides the
`/usr/bin/xray` binary; its own init script is not used — the app ships its
own `xray-app` service (xray-core's script stays installed but disabled).

## Data model

Everything lives in the UCI config `xray-app` (`/etc/config/xray-app`):

| Section type | Purpose | Key options |
|---|---|---|
| `general` | service switch and global xray options | `enabled`, `log_level` |
| `subscription` | one named section per subscription | `url`, `device_id`, `extra_headers` (list) |
| `profile` | one named section per xray profile | `enabled`, `outbound_type`, constructor fields, `inbounds` (ordered list of inbound names), for `subscription` type: `subscription` + `server` |
| `inbound` | one named section per listener | `type` (`socks` / `http` / `dokodemo`), `listen`, `port`, `sniffing` for dokodemo |

Section names are UCI names (letters, digits, underscores) — they become
parts of xray tags and cache file names. Outbound constructor fields are flat
options on the profile section (`address`, `port`, `uuid`, `network`,
`security`, `ws_path`, …); the LuCI form shows only the fields that belong to
the selected `outbound_type`.

Runtime state is tmpfs only:

* `/var/run/xray-app/sub-<name>.json` — fetched server cache of each
  subscription (written by `fetch.uc`);
* `/var/run/xray-app/config.json` — the generated merged xray config
  (0600, written by `gen_config.uc`, wiped on reboot — UCI is the single
  source of truth and generation happens on every start).

## How it works

| File | Role |
|---|---|
| `luci-app-xray/root/etc/config/xray-app` | UCI schema (factory `general` section) |
| `luci-app-xray/root/usr/share/xray-app/fetch.uc` | `curl` → parse → `/var/run/xray-app/sub-<name>.json` (`--list <sub>` prints a cache for LuCI) |
| `luci-app-xray/root/usr/share/xray-app/gen_config.uc` | UCI + caches → merged `/var/run/xray-app/config.json` |
| `luci-app-xray/root/etc/init.d/xray-app` | procd: generate → `xray run -test` → start; reload on `uci commit xray-app` |
| `luci-app-xray/htdocs/.../view/xray-app/main.js` | LuCI page: Profiles and Subscriptions tabs |

Flow: create a subscription on the **Subscriptions** tab → **Fetch** (the
router downloads and parses it itself; the browser never visits the URL and
never reads the cache — the button passes the form values as command-line
flags, so fetching does not require Save & Apply) → open the **Profiles**
tab, add a profile, pick the outbound type and fill the constructor — for the
`subscription` type choose the subscription and one of its cached servers —
then reference one or more inbounds, tick *Enabled*, and **Save & Apply**.
`uci commit xray-app` triggers `reload_service`: the merged config of all
enabled profiles is regenerated, validated with `xray run -test`, and xray
restarts. Generation or test errors go to `logread` (tag `xray-app`) and the
instance is not started in that case.

Generated config rules, per enabled profile:

1. outbound `<name>-proxy` (or the shared `direct`/`block` service outbound
   for the `freedom`/`blackhole` types — deduplicated across profiles);
2. anti-loop rule first: the proxy server address (IP/CIDR or domain) →
   `direct`;
3. routing rule: all inbound tags of the profile (`<name>/<inbound>`) →
   its outbound.

A `direct` freedom outbound always exists as the fallback route. Duplicate
listen ports among inbounds of enabled profiles are a fatal generation error
(the UI warns, `logread` explains).

## Subscriptions

Accepted formats: base64 or plain lists of `vless://`, `vmess://`,
`trojan://`, `ss://` links, and Xray JSON documents with `outbounds`
(`vless`/`vmess`/`trojan`/`shadowsocks`). Unsupported entries (e.g. `ss://`
with a SIP003 plugin) are skipped with a warning; a document with no usable
servers fails the fetch and leaves the previous cache intact.

`fetch.uc <sub>` reads `url`, `device_id` and `extra_headers` from the UCI
section of `<sub>`; staged-but-uncommitted values are visible too, so the
LuCI Fetch button works without Save & Apply. Per-run overrides:

```
/usr/share/xray-app/fetch.uc <sub>                          # everything from UCI
/usr/share/xray-app/fetch.uc <sub> --device-id 'owrt-0123...' \
    --header 'Authorization: Bearer <token>'                # per-run overrides
/usr/share/xray-app/fetch.uc --list <sub>                   # print the cached list
```

A flag given on the command line — even with an empty value — replaces the
UCI value for that run; options without a flag fall back to UCI.
`--device-id ''` fetches without any device headers, and any `--header`
(repeatable, kept in order) replaces the whole UCI `extra_headers` list for
that run. Run it by hand or from cron for scheduled refreshes.

### Device ID and extra headers (Remnawave HWID)

Panels with per-device subscriptions refuse clients they cannot identify.
Each subscription has its own **Device ID** (generated automatically when the
subscription is created, `owrt-` + 32 random hex chars; editable
afterwards). When set, every fetch of that subscription sends
`x-hwid: <id>` plus automatic metadata (`x-device-os: OpenWRT`,
`x-ver-os` from `/etc/openwrt_release`, `x-device-model` from
`/tmp/sysinfo/model` — the latter two only when present). Extra headers go
into the subscription's `extra_headers` list; `user-agent`/`x-hwid` cannot be
overridden, newline characters are rejected. Panel rejections
(`x-hwid-not-supported`, `x-hwid-max-devices-reached`) are detected from
response headers before parsing, so a rejected document never touches the
cache; reasons surface in the UI notification and `logread`.

## Firewall (transparent inbound)

`dokodemo-door` with `followRedirect` receives iptables `REDIRECT` traffic.
REDIRECT in `PREROUTING` rewrites the destination to the address of the
incoming interface (br-lan), which is why the transparent inbound should
listen on `0.0.0.0`. Port `12345` (or your choice) must be closed to direct
connections from LAN — for example, mark redirected packets in
`mangle PREROUTING` and, in `filter INPUT`, accept `--dport 12345` only when
that mark is present.

REDIRECT is TCP-only. For UDP you need TPROXY (`"network": "tcp,udp"`,
`sockopt.tproxy`).

## Limitations (not implemented)

* `ss://` entries with SIP003 plugins (obfs, v2ray-plugin) are skipped.
* No wireguard/dns outbound constructors yet; no TPROXY/UDP transparent
  inbound; no per-profile routing-rule editor (rules are generated).
* No built-in subscription auto-refresh — run `fetch.uc <sub>` from cron.
* No translations (`po/`) yet.
