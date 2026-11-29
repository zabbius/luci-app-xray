# ADR-003: Transparent Proxy via REDIRECT, TCP Only

## Status

Accepted

## Context

LAN clients reach the proxy transparently: dnsmasq selects domains into an ipset, and iptables redirects matching TCP traffic into an Xray inbound. Linux offers two mechanisms — NAT `REDIRECT` into a `dokodemo-door` inbound with `followRedirect`, or `TPROXY` (mangle table + policy routing + `sockopt.tproxy`). REDIRECT rewrites the destination address to the incoming interface address (br-lan), which dictates where the inbound must listen. UDP transparent proxying is only achievable with TPROXY.

## Decision

TCP-only transparent proxying via iptables `REDIRECT` into the dokodemo-door inbound. Because REDIRECT delivers packets to the LAN interface address, its listen address defaults to `0.0.0.0`. Direct connections to the redirect port from LAN must be blocked by operator firewall rules (e.g. mark redirected packets in `mangle PREROUTING` and accept `--dport` only with that mark) — the UCI config comments and README document this operator contract. UDP (TPROXY) is out of scope; local SOCKS5 inbounds remain available for non-TCP needs.

## Consequences

- Positive: simple operator setup — one dnsmasq ipset + one REDIRECT rule pointed at the redirect port.
- Positive: no policy routing or mangle complexity is required for the basic TCP path.
- Negative: no transparent UDP handling (QUIC, DoH via UDP bypass the proxy and go direct).
- Negative: the redirect port must be protected from direct LAN access; the listen address cannot safely be `127.0.0.1` in the PREROUTING scenario (documented in the UCI file and LuCI field help text).
- Negative: router's own traffic needs care — REDIRECT in `OUTPUT` targets `127.0.0.1`, and the `ip → direct` anti-loop rule alone does not break that loop (README documents excluding the xray process/user in `OUTPUT`).

## Alternatives Considered

- **TPROXY (TCP+UDP)** — rejected for now: requires mangle-table rules, policy routing, and `sockopt.tproxy` on the inbound; significantly more operator setup for the primary TCP use case. It is the documented path for future UDP support (`"network": "tcp,udp"`).
- **Redirect in `OUTPUT` for router-local traffic as the primary mode** — rejected as default: the app targets LAN clients via PREROUTING/dnsmasq; OUTPUT-mode users must adapt listen address and loop prevention themselves (documented in README).
