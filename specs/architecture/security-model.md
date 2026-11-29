# Security Model

## Context

The package runs root-owned tooling on a home router and handles credentials (VLESS UUIDs, passwords) fetched from remote subscriptions. Trust boundaries: the browser session (authenticated LuCI user), rpcd (root), the subscription provider (untrusted input), and the LAN network (partially trusted). The model below states what protects each boundary; changes to ACL, file modes, or exec paths must preserve it.

## Privileges and Execution Paths

- **`fetch.uc` via rpcd**: the ACL (`luci-app-xray/root/usr/share/rpcd/acl.d/luci-app-xray.json`) grants `exec` on exactly one file — `/usr/share/xray-app/fetch.uc` — to sessions holding the `luci-app-xray` ACL (both read and write scopes). Executing it through `fs.exec` needs *two* grants that must stay in sync: the path grant (`file` → `"/usr/share/xray-app/fetch.uc": ["exec"]`) and the ubus method grant (`write` → `ubus` → `"file": ["exec"]`, added in the write scope only, matching luci-mod-system convention) — rpcd denies the `file exec` call with 403 when either is missing. rpcd executes the script as root. No other script is reachable from the web session; `gen_config.uc` and the init script are deliberately NOT in the ACL — the web session cannot trigger generation directly.
- **Argument handling**: every externally supplied value is untrusted input, regardless of its source — the subscription URL (always from UCI), `device_id` (`--device-id` flag or UCI), and every `extra_headers` entry (`--header` flags or UCI; [ADR-007](../decisions/007-fetch-without-apply.md)). All of them are shell-quoted with `shq()` before being interpolated into the `system()` call, and CR/LF in any of them is rejected outright (`reject_crlf`) before the command line is built, so a crafted value cannot smuggle additional request headers into the subscription request. The User-Agent, timeout, and file paths are code constants. `curl` runs with `-fsSL` (no `-k`; system CA verification stays on).
- **Subscription names** become file paths (`sub-<name>.json`) and parts of xray tags: both the view (LuCI `uciname` datatype) and `fetch.uc`/`gen_config.uc` validate `[A-Za-z0-9_]+` before any path is built, so a crafted section name cannot traverse directories.
- **`gen_config.uc`**: invoked only by `luci-app-xray/root/etc/init.d/xray-app` (root, boot/reload context). Constructor field values arrive from UCI, which only the view writes with datatype validation; the generator still re-validates every endpoint, credential and cache entry before use.
- **Subscription payload**: untrusted input. Parsing is structured only — `json()` inside try/catch, string splits/regexes for links; nothing is evaluated or executed from the payload. Response headers (the `-D` dump: `x-hwid-*`, `announce`) are untrusted input too — matched case-insensitively and split on `:`; a `base64:`-prefixed `announce` is only decoded to text for the error message, never executed.

## File Permissions and Credential Handling

| Path | Mode | Contents | Protection |
| ---- | ---- | -------- | ---------- |
| `/var/run/xray-app/` | 0700 (mkdir) | tmpfs runtime dir | root-only; wiped on reboot |
| `/var/run/xray-app/sub-<name>.json` | inherited | server list incl. UUIDs/passwords inside `outbound` objects | root-only directory |
| `/var/run/xray-app/config.json` | 0600 (chmod after write) | merged xray config with all credentials | root-only file; tmpfs — never in backups of `/etc`, nothing persists after reboot or uninstall |
| `/etc/config/xray-app` | UCI conffiles | options; constructor credentials the operator typed by hand (e.g. a hand-built vless profile); no fetched server credentials | readable via LuCI UCI ACL by design |

Fetched server credentials live only on tmpfs; UCI stores only what the operator typed (subscription URLs, device IDs, hand-entered constructor fields). The LuCI view receives the full server list (remarks, addresses; credential-bearing `outbound` objects stay server-side) through `fetch.uc --list <sub>` executed by its own authorized rpcd session.

## Network Exposure

- **Transparent (`dokodemo-door`) inbounds** default to `0.0.0.0` — required because iptables REDIRECT rewrites the destination to the LAN interface address. Such a port MUST be closed to direct LAN connections by operator firewall rules (mark redirected packets in `mangle PREROUTING`, accept `--dport <port>` in `filter INPUT` only with that mark). The LuCI help text and README document this operator contract ([ADR-003](../decisions/003-redirect-tcp-only.md)).
- **socks/http inbounds** default to `127.0.0.1`, `auth: noauth` — safe only because binding is loopback by default; moving one to a LAN address exposes an unauthenticated proxy (the UI keeps the default and documents the risk).
- **Outbound loop protection**: for every enabled proxy profile the generator's first routing rule sends the proxy server's address (IP literal/CIDR or domain) to the `direct` outbound so xray never tunnels into itself. In `OUTPUT`-based REDIRECT setups this rule alone is insufficient; the operator must exclude the xray process/user in `OUTPUT` (documented in README).
- Multiple profiles share one daemon: a profile that binds `0.0.0.0` widens exposure for the whole instance — port conflicts are rejected, exposure choices are the operator's.

## Invariants

- The ACL grants exec on `fetch.uc` only; `gen_config.uc` and the init script are unreachable from web sessions.
- All externally supplied strings reaching `system()` (URL, device ID, extra-header values — from argv flags and from UCI alike) are shell-quoted **and** newline-free; only `fetch.uc` constructs such command lines.
- Section names are validated `[A-Za-z0-9_]+` before they reach any file path or tag.
- Credential-bearing artifacts (`sub-<name>.json`, `config.json`) live in root-only tmpfs paths (0700 dir / 0600 file); nothing copies them to world-readable or persistent locations.
- The subscription payload is only ever parsed with structured parsers (`json()` with try/catch, string operations) — never executed.
- socks/http inbounds remain noauth **and** loopback-bound by default; relaxing either requires an explicit spec update here.

## Anti-Patterns

- **Widening the ACL** (e.g. exec on `gen_config.uc` or generic file access) to "simplify" the UI — breaks the privilege split between web-triggered fetch and service-owned generation.
- **Running `curl` without quoting or with `-k`** to make odd subscriptions work — silently lowers transport security.
- **Moving the caches or the generated config to persistent, world-readable locations** — leaks credentials and breaks the tmpfs lifecycle; regeneration-on-every-start makes persistence unnecessary.
- **Baking fetched server credentials into UCI options** — UCI stores only operator-typed values; credentials arrive through the fetched subscriptions. The opt-in exception is constructor fields the operator fills by hand (e.g. a manually built vless profile) and `extra_headers`: values the operator explicitly puts there stay readable via the UCI ACL by design.
