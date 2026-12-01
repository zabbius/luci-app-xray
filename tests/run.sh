#!/usr/bin/env bash
#
# qemu-harness for fetch.uc: runs the script under the target mips ucode
# interpreter (qemu-user) inside a bwrap namespace that replaces /usr/bin/curl
# and /usr/bin/logger with capturing test doubles. No network access, no root.
#
# Requires: bwrap, qemu-mips-static, and an OpenWrt build tree containing the
# mips target root (set OPENWRT=..., default: ../openwrt).
#
# Host mode (CI): set UCODE=<path-to-host-ucode-binary> to run the scenarios
# under a host ucode interpreter instead of qemu/mips — no OpenWrt tree is
# needed; the fs and uci modules are taken from the interpreter's build tree
# and LD_LIBRARY_PATH may point at its lib directories (libucode, libuci).
#
# Usage: tests/run.sh [-v]   (-v prints curl argv of every scenario)

set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
FETCH="$REPO/luci-app-xray/root/usr/share/xray-app/fetch.uc"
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

[ -f "$FETCH" ] || die_setup "$FETCH missing"
if [ -n "$UCODE" ]; then
	[ -x "$UCODE" ] || die_setup "host ucode binary not executable: $UCODE"
	UCODE_DIR="$(cd "$(dirname "$UCODE")" && pwd)"
else
	[ -f "$ROOT/usr/bin/ucode" ] || die_setup "$ROOT/usr/bin/ucode missing — build the mips target first (or set OPENWRT=)"
	[ -n "$TC" ] && [ -x "$TC/mips-openwrt-linux-readelf" ] || die_setup "mips readelf not found under $OPENWRT/staging_dir"
	command -v "$QEMU" >/dev/null || die_setup "$QEMU not found"
fi
command -v "$BWRAP" >/dev/null || die_setup "$BWRAP not found"

WORK="$(mktemp -d /tmp/xrayapp-test.XXXXXX)"
trap '[ -n "${KEEP:-}" ] || rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------- sysroot
SYS="$WORK/sysroot"
mkdir -p "$SYS"/{lib,usr/bin,xlibs,etc/config,tmp/sysinfo,var/run} "$WORK/mods"

# guest file fixtures (/etc via the bwrap bind, /tmp/sysinfo via its own bind)
printf 'DISTRIB_RELEASE="24.10-fake"\n' >"$SYS/etc/openwrt_release"
printf 'FakeRouter\n' >"$SYS/tmp/sysinfo/model"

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

	# copy a mips shared lib and everything it needs (DT_NEEDED closure) into
	# xlibs; the guest looks there first via LD_LIBRARY_PATH, which sidesteps
	# same-named host libs that qemu -L cannot shadow
	copy_lib() {
		local soname="$1" src dep
		[ "$soname" = "libc.so" ] && return 0	# provided by the musl loader itself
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
CURLLOG="$WORK/curl.log"
LOGGERLOG="$WORK/logger.log"
UCI_CFG="$SYS/etc/config/xray-app"
RUNDST="$SYS/var/run/xray-app"

# subscription bodies (fixtures)
BODY_VLESS='vless://d1d1d1d1-d1d1-d1d1-d1d1-d1d1d1d1d1d1@1.2.3.4:443?security=tls&sni=ex.com#srv1'
VMESS_JSON='{"add":"5.6.7.8","port":"8443","id":"vms-uuid-1","aid":"0","scy":"auto","net":"ws","host":"cdn.example.com","path":"/wspath","tls":"tls","sni":"cdn.example.com","ps":"vmsrv"}'
BODY_VMESS="vmess://$(printf '%s' "$VMESS_JSON" | base64 -w0)"
BODY_TROJAN='trojan://passw0rd@9.9.9.9:443?security=tls&sni=t.example.com&type=tcp#trsrv'
SS_USERINFO_B64="$(printf 'aes-256-gcm:sspass' | base64 -w0)"
BODY_SS="ss://${SS_USERINFO_B64}@7.7.7.7:8388#sssrv"
BODY_SS_LEGACY="ss://$(printf 'aes-128-gcm:sspass2@6.6.6.6:9999' | base64 -w0)#ssleg"
BODY_SS_PLUGIN="ss://${SS_USERINFO_B64}@7.7.7.7:8388?plugin=obfs-local%3Bobfs%3Dhttp#ssplug"
BODY_MIX="${BODY_VLESS}
${BODY_VMESS}
${BODY_TROJAN}
${BODY_SS}"
BODY_JSON='{"outbounds":[{"protocol":"vless","tag":"jsonsrv","settings":{"vnext":[{"address":"4.4.4.4","port":443,"users":[{"id":"json-uuid","encryption":"none"}]}]}},{"protocol":"freedom","tag":"direct"}]}'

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
assert_eq() { # desc got want
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got:  [$2]" "want: [$3]"; fi
}
assert_has() { # desc haystack needle
	case "$2" in
	*"$3"*) ok "$1" ;;
	*) bad "$1" "missing: [$3]" "in: [$(printf '%s' "$2" | head -c 300)]" ;;
	esac
}
assert_lacks() { # desc haystack needle
	case "$2" in
	*"$3"*) bad "$1" "unexpected: [$3]" ;;
	*) ok "$1" ;;
	esac
}
# captured curl argv, one arg per line
curl_args() { grep '^arg[0-9]*=' "$CURLLOG" 2>/dev/null | sed 's/^arg[0-9]*=//'; }
logger_args() { grep '^arg[0-9]*=' "$LOGGERLOG" 2>/dev/null | sed 's/^arg[0-9]*=//'; }
curl_argv_one_line() { curl_args | paste -sd' | ' -; }

# set_uci <name> <url> <device_id> [extra_header ...]; empty string omits the option
set_uci() {
	local name="$1" url="$2" dev="$3"
	shift 3
	{
		printf "config subscription '%s'\n" "$name"
		[ -n "$url" ] && printf "\toption url '%s'\n" "$url"
		[ -n "$dev" ] && printf "\toption device_id '%s'\n" "$dev"
		for h in "$@"; do printf "\tlist extra_headers '%s'\n" "$h"; done
	} >"$UCI_CFG"
}

# run_fetch <xcurl_rc> <xcurl_body> <xcurl_hdrs> [fetch.uc args...]
run_fetch() {
	local rc="$1" body="$2" hdrs="$3"
	shift 3
	: >"$CURLLOG"
	: >"$LOGGERLOG"
	rm -rf "$RUNDST"
	if [ -n "$UCODE" ]; then
		(
			"$BWRAP" --unshare-net --dev-bind / / \
				--ro-bind "$SYS/etc" /etc \
				--ro-bind "$SYS/tmp/sysinfo" /tmp/sysinfo \
				--bind "$SYS/var/run" /run \
				--ro-bind "$REPO/tests/fake-curl" /usr/bin/curl \
				--ro-bind "$REPO/tests/fake-logger" /usr/bin/logger \
				env LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$UCODE_DIR" \
				XCURL_LOG="$CURLLOG" XLOGGER_LOG="$LOGGERLOG" XROOT="$SYS" \
				XCURL_RC="$rc" XCURL_BODY="$body" XCURL_HDRS="$hdrs" \
				"$UCODE" -L "$WORK/mods" "$FETCH" "$@"
		) >"$WORK/out" 2>"$WORK/err"
	else
		(
			"$BWRAP" --unshare-net --dev-bind / / \
				--ro-bind "$SYS/etc" /etc \
				--ro-bind "$SYS/tmp/sysinfo" /tmp/sysinfo \
				--bind "$SYS/var/run" /run \
				--ro-bind "$REPO/tests/fake-curl" /usr/bin/curl \
				--ro-bind "$REPO/tests/fake-logger" /usr/bin/logger \
				env LD_LIBRARY_PATH=/xlibs \
				XCURL_LOG="$CURLLOG" XLOGGER_LOG="$LOGGERLOG" XROOT="$SYS" \
				XCURL_RC="$rc" XCURL_BODY="$body" XCURL_HDRS="$hdrs" \
				"$QEMU" -L "$SYS" "$SYS/usr/bin/ucode" \
				-L "$WORK/mods" "$FETCH" "$@"
		) >"$WORK/out" 2>"$WORK/err"
	fi
	echo $?
}

# run_ucode <fetch.uc args...>: interpreter invocation for the --list contract
# (no fake curl/logger env needed; in target mode the qemu -L prefix resolves
# the sysroot paths, in host mode the sysroot dirs are bound explicitly)
run_ucode() {
	if [ -n "$UCODE" ]; then
		"$BWRAP" --dev-bind / / \
			--ro-bind "$SYS/etc" /etc \
			--ro-bind "$SYS/tmp/sysinfo" /tmp/sysinfo \
			--bind "$SYS/var/run" /run \
			env LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$UCODE_DIR" \
			"$UCODE" -L "$WORK/mods" "$FETCH" "$@"
	else
		"$BWRAP" --dev-bind / / \
			env LD_LIBRARY_PATH=/xlibs "$QEMU" -L "$SYS" "$SYS/usr/bin/ucode" \
			-L "$WORK/mods" "$FETCH" "$@"
	fi
}

EXIT=0
STDOUT="$(cat "$WORK/out" 2>/dev/null)"
STDERR="$(cat "$WORK/err" 2>/dev/null)"

show_argv() { [ "$VERBOSE" = 1 ] && say "    curl argv: $(curl_argv_one_line)"; return 0; }

# ---------------------------------------------------------------- scenarios
say "== no flags: url/device_id/headers from the subscription section =="
set_uci testsub 'http://uci.example/sub' 'uci-dev-123' 'X-Uci: one'
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub)"
STDOUT="$(cat "$WORK/out")"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 0" "$EXIT" "0"
assert_eq "stdout" "$STDOUT" "1 servers fetched"
assert_eq "stderr empty" "$STDERR" ""
show_argv
assert_eq "curl argv exact" "$(curl_args)" \
	"-fsSL
--max-time
30
-A
v2rayN/7.0
-H
x-hwid: uci-dev-123
-H
x-device-os: OpenWRT
-H
x-ver-os: 24.10-fake
-H
x-device-model: FakeRouter
-H
X-Uci: one
-D
/var/run/xray-app/hdrs
-o
/var/run/xray-app/body
http://uci.example/sub"
assert_has "sub cache written with parsed server" "$(cat "$RUNDST/sub-testsub.json" 2>/dev/null)" 'vless|1.2.3.4|443|tcp|tls|ex.com'
assert_eq "temp files removed" "$(ls "$RUNDST")" "sub-testsub.json"
assert_eq "no syslog on success" "$(logger_args)" ""

say "== --device-id X overrides UCI =="
set_uci testsub 'http://uci.example/sub' 'uci-dev-123'
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub --device-id argv-dev)"
show_argv
assert_has "x-hwid from argv" "$(curl_args)" "x-hwid: argv-dev"
assert_lacks "UCI device_id ignored" "$(curl_args)" "uci-dev-123"

say "== --device-id '' suppresses HWID headers despite non-empty UCI =="
set_uci testsub 'http://uci.example/sub' 'uci-dev-123'
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub --device-id '')"
assert_eq "exit 0" "$EXIT" "0"
show_argv
assert_lacks "no x-hwid" "$(curl_args)" "x-hwid"
assert_lacks "no x-device-os" "$(curl_args)" "x-device-os"
assert_lacks "no x-ver-os" "$(curl_args)" "x-ver-os"
assert_lacks "no x-device-model" "$(curl_args)" "x-device-model"
assert_eq "rest of argv intact" "$(curl_args)" \
	"-fsSL
--max-time
30
-A
v2rayN/7.0
-D
/var/run/xray-app/hdrs
-o
/var/run/xray-app/body
http://uci.example/sub"

say "== --header replaces UCI extra_headers =="
set_uci testsub 'http://uci.example/sub' '' 'X-Uci: one'
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub --header 'X-Arg: yes')"
show_argv
assert_has "argv header sent" "$(curl_args)" "X-Arg: yes"
assert_lacks "UCI header ignored" "$(curl_args)" "X-Uci: one"

say "== --header '' suppresses UCI extra_headers =="
set_uci testsub 'http://uci.example/sub' '' 'X-Uci: one'
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub --header '')"
show_argv
assert_lacks "UCI header ignored" "$(curl_args)" "X-Uci: one"
assert_eq "curl argv has no -H" "$(curl_args | grep -c -x -- '-H')" "0"

say "== repeated --header kept in order, verbatim =="
set_uci testsub 'http://uci.example/sub' '' 'X-Uci: one'
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub --header 'A-1: first' --header 'B-2: second')"
show_argv
assert_eq "header order verbatim" "$(curl_args | sed -n '/^-H$/{n;p}')" \
	"A-1: first
B-2: second"
assert_lacks "UCI header ignored" "$(curl_args)" "X-Uci"

say "== CR/LF in --header dies before curl =="
set_uci testsub 'http://uci.example/sub' ''
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub --header "$(printf 'X-E: a\nb')")"
STDOUT="$(cat "$WORK/out")"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" "fetch: extra_headers entry must not contain newline characters"
assert_eq "syslog reason" "$(logger_args)" "-t
xray-app
fetch failed: extra_headers entry must not contain newline characters"
assert_lacks "curl never invoked" "$(curl_args)" "-fsSL"
[ -e "$RUNDST/sub-testsub.json" ] && bad "cache untouched" || ok "cache untouched"

say "== CR/LF in --device-id dies before curl =="
set_uci testsub 'http://uci.example/sub' ''
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub --device-id "$(printf 'dev\nid')")"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" "fetch: device_id must not contain newline characters"

say "== hostile shell values stay intact and inert =="
U='http://h.example/$(reboot) `id` a&b;*'
set_uci testsub "$U" ''
H1="X-H: it's '; rm -rf /tmp/nowhere; #"
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub --device-id "d'; \$(x)" --header "$H1")"
STDOUT="$(cat "$WORK/out")"
assert_eq "fetch succeeded" "$EXIT/$(printf '%s' "$STDOUT" | tr -d '\n')" "0/1 servers fetched"
show_argv
assert_has "hostile url intact" "$(curl_args)" "$U"
assert_has "hostile device-id intact" "$(curl_args)" "d'; \$(x)"
assert_has "hostile header intact" "$(curl_args)" "$H1"

say "== flag value required =="
set_uci testsub 'http://uci.example/sub' ''
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub --device-id)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" "fetch: --device-id requires a value"
assert_has "syslog" "$(logger_args)" "fetch failed: --device-id requires a value"

EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub --header)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1 (--header)" "$EXIT" "1"
assert_eq "stderr (--header)" "$STDERR" "fetch: --header requires a value"

say "== unknown option / extra positional rejected =="
set_uci testsub 'http://uci.example/sub' ''
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub --bogus)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" "fetch: unknown option: --bogus"

EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub other)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" "fetch: unexpected argument: other"

say "== no subscription name =="
EXIT="$(run_fetch 0 "$BODY_VLESS" '')"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" "fetch: no subscription name given"

say "== invalid subscription names rejected (cache filename safety) =="
EXIT="$(run_fetch 0 "$BODY_VLESS" '' 'bad/name')"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1 (slash)" "$EXIT" "1"
assert_eq "stderr (slash)" "$STDERR" "fetch: invalid subscription name: bad/name"
assert_lacks "curl never invoked (slash)" "$(curl_args)" "-fsSL"

EXIT="$(run_fetch 0 "$BODY_VLESS" '' '..')"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1 (dotdot)" "$EXIT" "1"
assert_eq "stderr (dotdot)" "$STDERR" "fetch: invalid subscription name: .."

say "== --list contract =="
set_uci testsub 'http://uci.example/sub' 'uci-dev-123'
mkdir -p "$RUNDST"
printf '{"fetched": 1, "servers": []}\n' >"$RUNDST/sub-testsub.json"
run_ucode --list testsub >"$WORK/out" 2>"$WORK/err"
EXIT=$?
assert_eq "exit 0" "$EXIT" "0"
assert_eq "stdout is cache" "$(cat "$WORK/out")" '{"fetched": 1, "servers": []}'
rm -rf "$RUNDST"
run_ucode --list testsub >"$WORK/out" 2>"$WORK/err"
EXIT=$?
assert_eq "exit 0 without cache" "$EXIT" "0"
assert_eq "empty default" "$(cat "$WORK/out")" '{ "fetched": 0, "servers": [] }'

run_ucode --list >"$WORK/out" 2>"$WORK/err"
EXIT=$?
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1 without a name" "$EXIT" "1"
assert_eq "stderr" "$STDERR" "fetch: --list requires exactly one subscription name"

run_ucode --list 'bad/name' >"$WORK/out" 2>"$WORK/err"
EXIT=$?
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1 (bad --list name)" "$EXIT" "1"
assert_eq "stderr (bad --list name)" "$STDERR" "fetch: invalid subscription name: bad/name"

say "== curl failure: stderr/exit/syslog/cache contracts =="
set_uci testsub 'http://uci.example/sub' 'uci-dev-123'
EXIT="$(run_fetch 7 "$BODY_VLESS" '' testsub)"
STDOUT="$(cat "$WORK/out")"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" "fetch: curl exited with code 7"
assert_eq "stdout empty" "$STDOUT" ""
assert_has "syslog reason" "$(logger_args)" "fetch failed: curl exited with code 7"
[ -e "$RUNDST/sub-testsub.json" ] && bad "no cache on failure" || ok "no cache on failure"
[ -e "$RUNDST/hdrs" ] && bad "hdrs dump removed" || ok "hdrs dump removed"
[ -e "$RUNDST/body" ] && bad "body temp removed" || ok "body temp removed"

say "== subscription without url dies =="
set_uci testsub '' ''
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" 'fetch: subscription "testsub" has no url configured'
assert_has "syslog" "$(logger_args)" 'fetch failed: subscription "testsub" has no url configured'

say "== non-existent subscription section dies =="
set_uci testsub 'http://uci.example/sub' ''
EXIT="$(run_fetch 0 "$BODY_VLESS" '' nosuchsec)"
STDOUT="$(cat "$WORK/out")"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" 'fetch: subscription "nosuchsec" has no url configured'
assert_eq "stdout empty" "$STDOUT" ""
assert_has "syslog" "$(logger_args)" 'fetch failed: subscription "nosuchsec" has no url configured'
assert_lacks "curl never invoked" "$(curl_args)" "-fsSL"
[ -e "$RUNDST/sub-nosuchsec.json" ] && bad "cache for missing section" || ok "no cache for missing section"

say "== hwid rejection still detected with argv flags =="
set_uci testsub 'http://uci.example/sub' 'uci-dev-123'
EXIT="$(run_fetch 0 "$BODY_VLESS" "$(printf 'x-hwid-not-supported: true\r\nHTTP/1.1 200 OK\r\n\r\n')" testsub --device-id dev1)"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" "fetch: панель требует ID устройства (x-hwid): задайте Device ID в LuCI"
[ -e "$RUNDST/sub-testsub.json" ] && bad "rejection cached" || ok "rejection not cached"

say "== vmess:// link (base64 json) parsed =="
set_uci testsub 'http://vm.example/sub' ''
EXIT="$(run_fetch 0 "$BODY_VMESS" '' testsub)"
STDOUT="$(cat "$WORK/out")"
assert_eq "exit 0" "$EXIT" "0"
assert_eq "stdout" "$STDOUT" "1 servers fetched"
CACHE="$(cat "$RUNDST/sub-testsub.json")"
assert_has "vmess id" "$CACHE" 'vmess|5.6.7.8|8443|ws|tls'
assert_has "protocol" "$CACHE" '"protocol": "vmess"'
assert_has "uuid" "$CACHE" '"id": "vms-uuid-1"'
assert_has "alterId" "$CACHE" '"alterId": 0'
assert_has "security auto" "$CACHE" '"security": "auto"'
assert_has "ws path" "$CACHE" '"path": "/wspath"'
assert_has "ws Host header" "$CACHE" '"Host": "cdn.example.com"'
assert_has "tls serverName" "$CACHE" '"serverName": "cdn.example.com"'
assert_has "remark from ps" "$CACHE" '"remark": "vmsrv"'

say "== trojan:// link parsed =="
set_uci testsub 'http://tr.example/sub' ''
EXIT="$(run_fetch 0 "$BODY_TROJAN" '' testsub)"
assert_eq "exit 0" "$EXIT" "0"
CACHE="$(cat "$RUNDST/sub-testsub.json")"
assert_has "trojan id" "$CACHE" 'trojan|9.9.9.9|443|tcp|tls'
assert_has "protocol" "$CACHE" '"protocol": "trojan"'
assert_has "password" "$CACHE" '"password": "passw0rd"'
assert_has "sni" "$CACHE" '"serverName": "t.example.com"'

say "== ss:// link, SIP002 base64 userinfo =="
set_uci testsub 'http://ss.example/sub' ''
EXIT="$(run_fetch 0 "$BODY_SS" '' testsub)"
assert_eq "exit 0" "$EXIT" "0"
CACHE="$(cat "$RUNDST/sub-testsub.json")"
assert_has "ss id" "$CACHE" 'ss|7.7.7.7|8388|aes-256-gcm'
assert_has "protocol" "$CACHE" '"protocol": "shadowsocks"'
assert_has "method" "$CACHE" '"method": "aes-256-gcm"'
assert_has "password" "$CACHE" '"password": "sspass"'

say "== ss:// link, legacy whole-part base64 =="
EXIT="$(run_fetch 0 "$BODY_SS_LEGACY" '' testsub)"
assert_eq "exit 0" "$EXIT" "0"
CACHE="$(cat "$RUNDST/sub-testsub.json")"
assert_has "ss id" "$CACHE" 'ss|6.6.6.6|9999|aes-128-gcm'
assert_has "method" "$CACHE" '"method": "aes-128-gcm"'
assert_has "password" "$CACHE" '"password": "sspass2"'

say "== ss:// with plugin: warning + nothing usable =="
EXIT="$(run_fetch 0 "$BODY_SS_PLUGIN" '' testsub)"
STDOUT="$(cat "$WORK/out")"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stdout empty" "$STDOUT" ""
assert_has "plugin warning" "$STDERR" "ss:// entry skipped: SIP003 plugin not supported"
assert_has "no usable servers reason" "$STDERR" "fetch: no usable servers found in the subscription"
[ -e "$RUNDST/sub-testsub.json" ] && bad "skip-all run cached" || ok "skip-all run not cached"

say "== ss:// with plugin among valid entries: skipped individually =="
EXIT="$(run_fetch 0 "$BODY_SS_PLUGIN"$'\n'"$BODY_VLESS" '' testsub)"
STDOUT="$(cat "$WORK/out")"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 0" "$EXIT" "0"
assert_eq "1 server kept" "$STDOUT" "1 servers fetched"
assert_has "plugin warning still printed" "$STDERR" "ss:// entry skipped: SIP003 plugin not supported"
assert_has "vless entry kept" "$(cat "$RUNDST/sub-testsub.json")" 'vless|1.2.3.4|443'
assert_lacks "no plugin entry cached" "$(cat "$RUNDST/sub-testsub.json")" 'ssplug'

say "== broken vmess:// (base64 of invalid JSON) rejected =="
BODY_VMESS_BAD="vmess://$(printf '%s' '{not-json' | base64 -w0)"
EXIT="$(run_fetch 0 "$BODY_VMESS_BAD" '' testsub)"
STDOUT="$(cat "$WORK/out")"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" "fetch: no usable servers found in the subscription"
assert_eq "stdout empty" "$STDOUT" ""
[ -e "$RUNDST/sub-testsub.json" ] && bad "broken vmess cached" || ok "broken vmess not cached"

say "== broken vmess:// among valid entries skipped individually =="
EXIT="$(run_fetch 0 "$BODY_VMESS_BAD"$'\n'"$BODY_VLESS" '' testsub)"
STDOUT="$(cat "$WORK/out")"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 0" "$EXIT" "0"
assert_eq "1 server kept" "$STDOUT" "1 servers fetched"
assert_has "vless entry kept" "$(cat "$RUNDST/sub-testsub.json")" 'vless|1.2.3.4|443'
assert_lacks "no vmess entry cached" "$(cat "$RUNDST/sub-testsub.json")" '"protocol": "vmess"'

say "== empty subscription body rejected =="
EXIT="$(run_fetch 0 '' '' testsub)"
STDOUT="$(cat "$WORK/out")"
STDERR="$(cat "$WORK/err")"
assert_eq "exit 1" "$EXIT" "1"
assert_eq "stderr" "$STDERR" "fetch: no usable servers found in the subscription"
assert_eq "stdout empty" "$STDOUT" ""
[ -e "$RUNDST/sub-testsub.json" ] && bad "empty body cached" || ok "empty body not cached"

say "== mixed list: vless + vmess + trojan + ss =="
set_uci testsub 'http://mix.example/sub' ''
EXIT="$(run_fetch 0 "$BODY_MIX" '' testsub)"
STDOUT="$(cat "$WORK/out")"
assert_eq "stdout" "$STDOUT" "4 servers fetched"
CACHE="$(cat "$RUNDST/sub-testsub.json")"
assert_has "vless" "$CACHE" 'vless|1.2.3.4|443|tcp|tls|ex.com'
assert_has "vmess" "$CACHE" 'vmess|5.6.7.8|8443|ws|tls'
assert_has "trojan" "$CACHE" 'trojan|9.9.9.9|443|tcp|tls'
assert_has "ss" "$CACHE" 'ss|7.7.7.7|8388|aes-256-gcm'

say "== Xray JSON body: proxy outbounds only =="
set_uci testsub 'http://json.example/sub' ''
EXIT="$(run_fetch 0 "$BODY_JSON" '' testsub)"
STDOUT="$(cat "$WORK/out")"
assert_eq "stdout" "$STDOUT" "1 servers fetched"
CACHE="$(cat "$RUNDST/sub-testsub.json")"
assert_has "id from first hop" "$CACHE" '"id": "vless|4.4.4.4|443"'
assert_has "remark from tag" "$CACHE" '"tag": "jsonsrv"'
assert_lacks "no freedom entry" "$CACHE" '"protocol": "freedom"'

say "== two subscriptions -> two independent caches =="
{
	printf "config subscription 'testsub'\n\toption url 'http://a.example/sub'\n"
	printf "config subscription 'testsub2'\n\toption url 'http://b.example/sub'\n\toption device_id 'd2'\n"
} >"$UCI_CFG"
EXIT="$(run_fetch 0 "$BODY_VLESS" '' testsub)"
assert_eq "exit 0 (sub1)" "$EXIT" "0"
assert_has "sub1 curl url" "$(curl_args)" 'http://a.example/sub'
FIRST_CACHE="$(cat "$RUNDST/sub-testsub.json")"
EXIT="$(run_fetch 0 "$BODY_VMESS" '' testsub2)"
assert_eq "exit 0 (sub2)" "$EXIT" "0"
assert_has "sub2 curl url" "$(curl_args)" 'http://b.example/sub'
assert_has "sub2 hwid from own section" "$(curl_args)" 'x-hwid: d2'
assert_has "sub1 cache has vless host" "$FIRST_CACHE" '1.2.3.4'
assert_has "sub2 cache has vmess host" "$(cat "$RUNDST/sub-testsub2.json")" '5.6.7.8'
assert_eq "harness cleanup keeps only the latest cache" "$(ls "$RUNDST")" "sub-testsub2.json"

# ---------------------------------------------------------------- summary
say ""
if [ "$FAIL" -eq 0 ]; then
	say "ALL PASS: $PASS assertions"
	exit 0
else
	say "FAILED: $FAIL of $((PASS + FAIL)) assertions (passed: $PASS)"
	exit 1
fi
