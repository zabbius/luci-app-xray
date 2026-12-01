#!/usr/bin/env bash
#
# qemu-harness for gen_config.uc: runs the merged-config generator under the
# target mips ucode interpreter (qemu-user) inside a bwrap namespace and
# validates the produced JSON structurally (python3 on the host side).
# No network access, no root.
#
# Requires: bwrap, qemu-mips-static, python3, and an OpenWrt build tree
# containing the mips target root (set OPENWRT=..., default: ../openwrt).
#
# Host mode (CI): set UCODE=<path-to-host-ucode-binary> to run under a host
# ucode interpreter (no OpenWrt tree, no qemu); the fs and uci modules come
# from the interpreter's build tree. The qemu-only "xray run -test" scenario
# skips in host mode.
#
# Usage: tests/gen_config.sh [-v]

set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
GEN="$REPO/luci-app-xray/root/usr/share/xray-app/gen_config.uc"
OPENWRT="${OPENWRT:-$REPO/../openwrt}"
TROOT="$OPENWRT/build_dir/target-mips_24kc_musl"
ROOT="$TROOT/root-ath79"
TC="$(ls -d "$OPENWRT"/staging_dir/toolchain-mips_24kc_gcc-*/bin 2>/dev/null | head -1)"
QEMU="${QEMU:-qemu-mips-static}"
BWRAP="${BWRAP:-bwrap}"
UCODE="${UCODE:-}"	# set to a host ucode binary for host mode (no qemu/mips)
UCODE_DIR=""
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

die_setup() { echo "FATAL: $*" >&2; exit 2; }

[ -f "$GEN" ] || die_setup "$GEN missing"
if [ -n "$UCODE" ]; then
	[ -x "$UCODE" ] || die_setup "host ucode binary not executable: $UCODE"
	UCODE_DIR="$(cd "$(dirname "$UCODE")" && pwd)"
else
	[ -f "$ROOT/usr/bin/ucode" ] || die_setup "$ROOT/usr/bin/ucode missing — build the mips target first (or set OPENWRT=)"
	[ -n "$TC" ] && [ -x "$TC/mips-openwrt-linux-readelf" ] || die_setup "mips readelf not found under $OPENWRT/staging_dir"
	command -v "$QEMU" >/dev/null || die_setup "$QEMU not found"
fi
command -v "$BWRAP" >/dev/null || die_setup "$BWRAP not found"
command -v python3 >/dev/null || die_setup "python3 not found"

WORK="$(mktemp -d /tmp/xrayapp-gentest.XXXXXX)"
trap '[ -n "${KEEP:-}" ] || rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------- sysroot
SYS="$WORK/sysroot"
mkdir -p "$SYS"/{lib,usr/bin,xlibs,etc/config,var/run} "$WORK/mods"

if [ -n "$UCODE" ]; then
	# host mode: interpreter and modules run natively — take fs/uci from the
	# interpreter's build tree instead of the target root
	for m in fs.so uci.so; do
		src="$(find "$UCODE_DIR" -name "$m" 2>/dev/null | head -1)"
		[ -n "$src" ] || die_setup "$m not found next to $UCODE"
		cp "$src" "$WORK/mods/$m"
	done
else
	cp "$ROOT/lib/libc.so" "$SYS/lib/"
	ln -sf libc.so "$SYS/lib/ld-musl-mips-sf.so.1"
	cp "$ROOT/usr/bin/ucode" "$SYS/usr/bin/"
	cp "$ROOT/usr/lib/ucode/fs.so" "$ROOT/usr/lib/ucode/uci.so" "$WORK/mods/"

	copy_lib() {
		local soname="$1" src dep
		[ "$soname" = "libc.so" ] && return 0
		[ -e "$SYS/xlibs/$soname" ] && return 0
		src="$(find "$TROOT" -name "$soname" -not -path '*host*' 2>/dev/null | head -1)"
		[ -n "$src" ] || die_setup "lib '$soname' not found under $TROOT"
		cp -L "$src" "$SYS/xlibs/$soname" || die_setup "cannot copy $src"
		for dep in $("$TC/mips-openwrt-linux-readelf" -d "$SYS/xlibs/$soname" 2>/dev/null |
				sed -n 's/^.*Shared library: \[\([^]]*\)\]/\1/p'); do
			copy_lib "$dep"
		done
	}
	for so in "$SYS/usr/bin/ucode" "$WORK/mods/fs.so" "$WORK/mods/uci.so"; do
		for dep in $("$TC/mips-openwrt-linux-readelf" -d "$so" 2>/dev/null |
				sed -n 's/^.*Shared library: \[\([^]]*\)\]/\1/p'); do
			copy_lib "$dep"
		done
	done
fi

# ---------------------------------------------------------------- helpers
UCI_CFG="$SYS/etc/config/xray-app"
GENDST="$SYS/var/run/xray-app"
OUT="$GENDST/config.json"

PASS=0
FAIL=0
say() { printf '%s\n' "$*"; }
ok() { PASS=$((PASS + 1)); say "  ok - $1"; }
bad() {
	FAIL=$((FAIL + 1))
	say "  FAIL - $1"
	local n
	for n in "${@:2}"; do say "    $n"; done
}
assert_eq() {
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got:  [$2]" "want: [$3]"; fi
}
assert_has() {
	case "$2" in
	*"$3"*) ok "$1" ;;
	*) bad "$1" "missing: [$3]" "in: [$(printf '%s' "$2" | head -c 300)]" ;;
	esac
}
# run a python3 check; the snippet must exit non-zero on failure and may print details
check_py() { # desc snippet
	local out rc
	out="$(python3 -c "$2" "$OUT" 2>&1)"
	rc=$?
	if [ "$rc" -eq 0 ]; then
		ok "$1"
	else
		bad "$1" "$out"
	fi
}

# set_fixture <fixture-file-content>
set_fixture() {
	printf '%s\n' "$1" >"$UCI_CFG"
}

# run_gen: runs gen_config.uc with the current fixture; only the previous
# output is removed — subscription caches placed into GENDST survive the run
run_gen() {
	rm -f "$OUT"
	if [ -n "$UCODE" ]; then
		(
			"$BWRAP" --dev-bind / / \
				--ro-bind "$SYS/etc" /etc \
				--bind "$SYS/var/run" /run \
				env LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$UCODE_DIR" \
				XROOT="$SYS" \
				"$UCODE" -L "$WORK/mods" "$GEN"
		) >"$WORK/out" 2>"$WORK/err"
	else
		(
			"$BWRAP" --dev-bind / / \
				--ro-bind "$SYS/etc" /etc \
				--bind "$SYS/var/run" /run \
				env LD_LIBRARY_PATH=/xlibs \
				XROOT="$SYS" \
				"$QEMU" -L "$SYS" "$SYS/usr/bin/ucode" \
				-L "$WORK/mods" "$GEN"
		) >"$WORK/out" 2>"$WORK/err"
	fi
	echo $?
}
STDOUT="$(cat "$WORK/out" 2>/dev/null)"
STDERR="$(cat "$WORK/err" 2>/dev/null)"

# subscription cache fixture (two servers; profile home picks the second)
CACHE='{"fetched": 1730000000, "servers": [
 {"id":"vless|9.10.11.12|443|tcp|tls|one","remark":"srv-one","address":"9.10.11.12","port":443,"outbound":{"tag":"proxy","protocol":"vless","settings":{"vnext":[{"address":"9.10.11.12","port":443,"users":[{"id":"cache-vless-uuid","encryption":"none"}]}]},"streamSettings":{"network":"tcp","security":"tls","tlsSettings":{"serverName":"one.example.com"}}}},
 {"id":"vmess|9.10.11.13|8443|ws|tls","remark":"srv-two","address":"9.10.11.13","port":8443,"outbound":{"tag":"proxy","protocol":"vmess","settings":{"vnext":[{"address":"9.10.11.13","port":8443,"users":[{"id":"cache-vmess-uuid","alterId":0,"security":"auto"}]}]},"streamSettings":{"network":"ws","security":"tls","tlsSettings":{"serverName":"two.example.com"},"wsSettings":{"path":"/wspath","headers":{"Host":"two.example.com"}}}}}
]}'

FIXTURE_MAIN='config general '"'"'general'"'"'
	option log_level '"'"'warning'"'"'

config subscription '"'"'main_sub'"'"'
	option url '"'"'http://panel.example/sub'"'"'

config inbound '"'"'lan_socks'"'"'
	option type '"'"'socks'"'"'
	option listen '"'"'127.0.0.1'"'"'
	option port '"'"'1080'"'"'

config inbound '"'"'trans_redir'"'"'
	option type '"'"'dokodemo'"'"'
	option listen '"'"'0.0.0.0'"'"'
	option port '"'"'12345'"'"'
	option sniffing '"'"'1'"'"'

config inbound '"'"'alt_socks'"'"'
	option type '"'"'socks'"'"'
	option port '"'"'2080'"'"'

config profile '"'"'home'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'subscription'"'"'
	option subscription '"'"'main_sub'"'"'
	option server '"'"'vmess|9.10.11.13|8443|ws|tls'"'"'
	list inbounds '"'"'lan_socks'"'"'
	list inbounds '"'"'trans_redir'"'"'

config profile '"'"'alt'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'vless'"'"'
	option address '"'"'8.8.8.8'"'"'
	option port '"'"'443'"'"'
	option uuid '"'"'0aaabbcc-1111-2222-3333-444455556666'"'"'
	option network '"'"'ws'"'"'
	option security '"'"'tls'"'"'
	option sni '"'"'alt.example.com'"'"'
	option ws_path '"'"'/alt'"'"'
	list inbounds '"'"'alt_socks'"'"'

config profile '"'"'blocker'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'blackhole'"'"'

config profile '"'"'off'"'"'
	option enabled '"'"'0'"'"'
	option outbound_type '"'"'freedom'"'"'
	option address '"'"'1.1.1.1'"'"'
	option port '"'"'1'"'"'
	list inbounds '"'"'lan_socks'"'"'
'

# ---------------------------------------------------------------- scenarios
say "== merged config of subscription + vless + blackhole profiles =="
set_fixture "$FIXTURE_MAIN"
mkdir -p "$GENDST"
printf '%s\n' "$CACHE" >"$GENDST/sub-main_sub.json"
EXIT="$(run_gen)"
STDOUT="$(cat "$WORK/out")"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 0" "$EXIT" "0"
assert_eq "stderr (only the no-inbounds warning)" "$STDERR" 'gen_config: profile "blocker" has no inbounds'
assert_has "progress: home" "$STDOUT" "ok: home -> home-proxy"
assert_has "progress: alt" "$STDOUT" "ok: alt -> alt-proxy"
assert_has "progress: blocker" "$STDOUT" "ok: blocker -> block"
assert_has "disabled profile skipped" "$STDOUT" "3 profile(s)"
assert_eq "output mode 0600" "$(stat -c '%a' "$OUT")" "600"

check_py "config: valid JSON, tags and dedupe" '
import json, sys
c = json.load(open(sys.argv[1]))
tags = [o["tag"] for o in c["outbounds"]]
assert sorted(tags) == ["alt-proxy", "block", "direct", "home-proxy"], tags
assert len(tags) == len(set(tags)), "duplicate outbound tags"
by = {o["tag"]: o for o in c["outbounds"]}
assert by["direct"]["protocol"] == "freedom"
assert by["block"]["protocol"] == "blackhole"
assert by["home-proxy"]["protocol"] == "vmess"
assert by["home-proxy"]["settings"]["vnext"][0]["address"] == "9.10.11.13"
assert by["home-proxy"]["settings"]["vnext"][0]["port"] == 8443
assert by["home-proxy"]["settings"]["vnext"][0]["users"][0]["id"] == "cache-vmess-uuid"
assert by["alt-proxy"]["protocol"] == "vless"
assert by["alt-proxy"]["settings"]["vnext"][0]["users"][0]["id"] == "0aaabbcc-1111-2222-3333-444455556666"
assert by["alt-proxy"]["streamSettings"]["security"] == "tls"
assert by["alt-proxy"]["streamSettings"]["tlsSettings"]["serverName"] == "alt.example.com"
assert by["alt-proxy"]["streamSettings"]["wsSettings"]["path"] == "/alt"
assert c["log"]["loglevel"] == "warning"
' "$OUT"

check_py "config: inbounds, namespaced tags, defaults" '
import json, sys
c = json.load(open(sys.argv[1]))
inb = {i["tag"]: i for i in c["inbounds"]}
assert sorted(inb) == ["alt/alt_socks", "home/lan_socks", "home/trans_redir"], sorted(inb)
assert inb["home/lan_socks"]["protocol"] == "socks"
assert inb["home/lan_socks"]["port"] == 1080
assert inb["home/trans_redir"]["protocol"] == "dokodemo-door"
assert inb["home/trans_redir"]["settings"]["followRedirect"] is True
assert inb["home/trans_redir"]["sniffing"]["enabled"] is True
assert inb["alt/alt_socks"]["listen"] == "127.0.0.1", "default listen"
assert inb["alt/alt_socks"]["port"] == 2080
' "$OUT"

check_py "config: rules — anti-loop first, then inbound->outbound" '
import json, sys
c = json.load(open(sys.argv[1]))
rules = c["routing"]["rules"]
anti = [r for r in rules if "ip" in r or "domain" in r]
links = [r for r in rules if "inboundTag" in r]
assert len(anti) == 2, anti
assert len(links) == 2, links
assert all(r["outboundTag"] == "direct" for r in anti)
anti_addrs = sorted(r["ip"][0] for r in anti if "ip" in r)
assert anti_addrs == ["8.8.8.8", "9.10.11.13"], anti_addrs
first_link = min(i for i, r in enumerate(rules) if "inboundTag" in r)
last_anti = max(i for i, r in enumerate(rules) if "ip" in r or "domain" in r)
assert last_anti < first_link, "anti-loop rules must precede every inbound rule"
home_rule = next(r for r in links if r["outboundTag"] == "home-proxy")
assert sorted(home_rule["inboundTag"]) == ["home/lan_socks", "home/trans_redir"]
assert all(r["outboundTag"] != "off-proxy" for r in rules)
assert c["routing"]["domainStrategy"] == "AsIs"
' "$OUT"

say "== vmess/trojan/shadowsocks constructors + http inbound =="
set_fixture 'config general '"'"'general'"'"'
	option log_level '"'"'info'"'"'

config inbound '"'"'s1'"'"'
	option type '"'"'http'"'"'
	option listen '"'"'127.0.0.1'"'"'
	option port '"'"'8080'"'"'

config inbound '"'"'s2'"'"'
	option type '"'"'socks'"'"'
	option port '"'"'2080'"'"'

config inbound '"'"'s3'"'"'
	option type '"'"'dokodemo'"'"'
	option port '"'"'12346'"'"'
	option sniffing '"'"'0'"'"'

config profile '"'"'p_vmess'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'vmess'"'"'
	option address '"'"'5.5.5.5'"'"'
	option port '"'"'8443'"'"'
	option uuid '"'"'aaaa-bbbb'"'"'
	option alter_id '"'"'0'"'"'
	option cipher '"'"'auto'"'"'
	option network '"'"'grpc'"'"'
	option security '"'"'tls'"'"'
	option sni '"'"'v.example.com'"'"'
	option grpc_service_name '"'"'svc'"'"'
	list inbounds '"'"'s1'"'"'

config profile '"'"'p_trojan'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'trojan'"'"'
	option address '"'"'6.6.6.6'"'"'
	option port '"'"'443'"'"'
	option password '"'"'pw'"'"'
	option network '"'"'ws'"'"'
	option sni '"'"'t.example.com'"'"'
	option ws_path '"'"'/trp'"'"'
	list inbounds '"'"'s2'"'"'

config profile '"'"'p_ss'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'shadowsocks'"'"'
	option address '"'"'7.7.7.7'"'"'
	option port '"'"'8388'"'"'
	option method '"'"'aes-256-gcm'"'"'
	option password '"'"'sspass'"'"'
	list inbounds '"'"'s3'"'"'
'
EXIT="$(run_gen)"
assert_eq "exit 0" "$EXIT" "0"
check_py "config: vmess/grpc, trojan/ws+tls, shadowsocks structures" '
import json, sys
c = json.load(open(sys.argv[1]))
by = {o["tag"]: o for o in c["outbounds"]}
vm = by["p_vmess-proxy"]
assert vm["protocol"] == "vmess"
assert vm["settings"]["vnext"][0]["users"][0] == {"id": "aaaa-bbbb", "alterId": 0, "security": "auto"}
assert vm["streamSettings"]["network"] == "grpc"
assert vm["streamSettings"]["grpcSettings"]["serviceName"] == "svc"
assert vm["streamSettings"]["tlsSettings"]["serverName"] == "v.example.com"
tr = by["p_trojan-proxy"]
assert tr["protocol"] == "trojan"
assert tr["settings"]["servers"][0]["password"] == "pw"
assert tr["streamSettings"]["security"] == "tls"
assert tr["streamSettings"]["wsSettings"]["path"] == "/trp"
ss = by["p_ss-proxy"]
assert ss["settings"]["servers"][0]["method"] == "aes-256-gcm"
inb = {i["tag"]: i for i in c["inbounds"]}
assert inb["p_vmess/s1"]["protocol"] == "http"
assert inb["p_ss/s3"]["sniffing"]["enabled"] is False
assert c["log"]["loglevel"] == "info"
anti = [r for r in c["routing"]["rules"] if "ip" in r or "domain" in r]
assert sorted(r["ip"][0] for r in anti) == ["5.5.5.5", "6.6.6.6", "7.7.7.7"]
' "$OUT"

say "== port conflict between enabled profiles is fatal =="
set_fixture 'config inbound '"'"'a'"'"'
	option type '"'"'socks'"'"'
	option listen '"'"'127.0.0.1'"'"'
	option port '"'"'1080'"'"'

config inbound '"'"'b'"'"'
	option type '"'"'http'"'"'
	option listen '"'"'127.0.0.1'"'"'
	option port '"'"'1080'"'"'

config profile '"'"'p1'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'freedom'"'"'
	list inbounds '"'"'a'"'"'

config profile '"'"'p2'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'vless'"'"'
	option address '"'"'2.2.2.2'"'"'
	option port '"'"'443'"'"'
	option uuid '"'"'u'"'"'
	list inbounds '"'"'b'"'"'
'
EXIT="$(run_gen)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_has "conflict message" "$STDERR" "port conflict: 127.0.0.1:1080"
[ -e "$OUT" ] && bad "no config on failure" || ok "no config on failure"

say "== no enabled profiles: nothing generated =="
set_fixture 'config profile '"'"'off'"'"'
	option enabled '"'"'0'"'"'
	option outbound_type '"'"'freedom'"'"'
'
EXIT="$(run_gen)"
STDOUT="$(cat "$WORK/out")"
assert_eq "exit 0" "$EXIT" "0"
assert_eq "stdout" "$STDOUT" "no enabled profiles, nothing to generate"
[ -e "$OUT" ] && bad "no config written" || ok "no config written"

say "== profile without an enabled option is skipped (default 0, like init.d/the view) =="
set_fixture 'config profile '"'"'p1'"'"'
	option outbound_type '"'"'freedom'"'"'
'
EXIT="$(run_gen)"
STDOUT="$(cat "$WORK/out")"
assert_eq "exit 0" "$EXIT" "0"
assert_eq "stdout" "$STDOUT" "no enabled profiles, nothing to generate"
[ -e "$OUT" ] && bad "no config written" || ok "no config written"

say "== subscription cache missing is fatal =="
set_fixture 'config profile '"'"'p1'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'subscription'"'"'
	option subscription '"'"'main_sub'"'"'
'
rm -rf "$GENDST"
EXIT="$(run_gen)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_has "cache-missing message" "$STDERR" 'subscription "main_sub" has no cache, fetch it first'

say "== unknown server id falls back to the first server with a warning =="
set_fixture "$FIXTURE_MAIN"
mkdir -p "$GENDST"
printf '%s\n' "$CACHE" >"$GENDST/sub-main_sub.json"
sed -i "s/option server 'vmess|9.10.11.13|8443|ws|tls'/option server 'no-such-server'/" "$UCI_CFG"
EXIT="$(run_gen)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 0" "$EXIT" "0"
assert_has "fallback warning" "$STDERR" "not found in subscription"
check_py "config: first server used" '
import json, sys
c = json.load(open(sys.argv[1]))
home = next(o for o in c["outbounds"] if o["tag"] == "home-proxy")
assert home["settings"]["vnext"][0]["users"][0]["id"] == "cache-vless-uuid"
' "$OUT"

say "== unknown outbound type is fatal =="
set_fixture 'config profile '"'"'p1'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'wireguard'"'"'
	option address '"'"'2.2.2.2'"'"'
	option port '"'"'51820'"'"'
'
EXIT="$(run_gen)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_has "unknown-type message" "$STDERR" 'unknown outbound type "wireguard"'
[ -e "$OUT" ] && bad "no config on failure" || ok "no config on failure"

say "== empty subscription cache is fatal =="
set_fixture 'config profile '"'"'p1'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'subscription'"'"'
	option subscription '"'"'main_sub'"'"'
'
mkdir -p "$GENDST"
printf '%s\n' '{"fetched": 1730000000, "servers": []}' >"$GENDST/sub-main_sub.json"
EXIT="$(run_gen)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_has "empty-cache message" "$STDERR" 'subscription "main_sub" cache is empty, fetch it first'
[ -e "$OUT" ] && bad "no config on failure" || ok "no config on failure"

say "== duplicate inbound tag (same inbound listed twice) is fatal =="
set_fixture 'config inbound '"'"'a'"'"'
	option type '"'"'socks'"'"'
	option port '"'"'1080'"'"'

config profile '"'"'p1'"'"'
	option enabled '"'"'1'"'"'
	option outbound_type '"'"'freedom'"'"'
	list inbounds '"'"'a'"'"'
	list inbounds '"'"'a'"'"'
'
EXIT="$(run_gen)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_has "duplicate-tag message" "$STDERR" 'duplicate tag "p1/a"'
[ -e "$OUT" ] && bad "no config on failure" || ok "no config on failure"

say "== merged config passes xray run -test (real mips xray under qemu) =="
XRAY="$(ls "$OPENWRT"/build_dir/target-mips_24kc_musl/Xray-core-*/ipkg-mips_24kc/xray-core/usr/bin/xray 2>/dev/null | head -1)"
if [ -z "$UCODE" ] && [ -n "$XRAY" ] && [ -x "$XRAY" ]; then
	# two profiles with different outbound types (subscription + vless), merged
	set_fixture "$FIXTURE_MAIN"
	mkdir -p "$GENDST"
	printf '%s\n' "$CACHE" >"$GENDST/sub-main_sub.json"
	EXIT="$(run_gen)"
	assert_eq "exit 0 (regenerate)" "$EXIT" "0"
	xout="$("$QEMU" -L "$ROOT" "$XRAY" run -test -c "$OUT" 2>&1)"
	assert_eq "xray run -test exit 0" "$?" "0"
	assert_has "xray confirms the config" "$xout" "Configuration OK"
else
	if [ -n "$UCODE" ]; then
		say "  SKIP - xray run -test needs qemu/mips (host mode: structural checks only)"
	else
		say "  SKIP - no xray binary under OPENWRT=$OPENWRT (structural checks only)"
	fi
fi

# ---------------------------------------------------------------- summary
say ""
if [ "$FAIL" -eq 0 ]; then
	say "ALL PASS: $PASS assertions"
	exit 0
else
	say "FAILED: $FAIL of $((PASS + FAIL)) assertions (passed: $PASS)"
	exit 1
fi
