#!/usr/bin/env bash
#
# Shared setup and helpers for the ucode test harnesses (tests/run.sh,
# tests/gen_config.sh). Each harness sets REPO and UCODE_SCRIPT (the .uc file
# under test), sources this file, then drives the pipeline:
#
#	resolve_interpreter	validate the host (UCODE=...) or target setup
#	make_sysroot		create $SYS and the interpreter-modules dir
#	install_modules		stage fs.so/uci.so (+ the target-root loader closure)
#	setup_interp_argv	build INTERP_ENV/INTERP_ARGV for the bwrap runners
#
# Scenario bodies and bwrap bind sets (sysinfo mount, fake curl/logger,
# fixtures) stay in the harnesses on purpose — only the interpreter plumbing
# is shared here.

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

# resolve_interpreter: validate the mode selected by UCODE (host) or the
# OpenWrt build tree (target); sets UCODE_DIR for host mode
resolve_interpreter() {
	if [ -n "$UCODE" ]; then
		[ -x "$UCODE" ] || die_setup "host ucode binary not executable: $UCODE"
		UCODE_DIR="$(cd "$(dirname "$UCODE")" && pwd)"
	else
		[ -f "$ROOT/usr/bin/ucode" ] || die_setup "$ROOT/usr/bin/ucode missing — build the mips target first (or set OPENWRT=)"
		[ -n "$TC" ] && [ -x "$TC/mips-openwrt-linux-readelf" ] || die_setup "mips readelf not found under $OPENWRT/staging_dir"
		command -v "$QEMU" >/dev/null || die_setup "$QEMU not found"
	fi
}

# make_sysroot: guest filesystem skeleton plus the modules dir; the sysinfo
# directory is created for both harnesses, staying inert where nothing binds it
make_sysroot() {
	SYS="$WORK/sysroot"
	mkdir -p "$SYS"/{lib,usr/bin,xlibs,etc/config,tmp/sysinfo,var/run} "$WORK/mods"
}

# install_modules: place fs.so/uci.so into $WORK/mods. Target mode additionally
# stages the musl loader and copies the DT_NEEDED closure of every guest binary
# into xlibs; the guest looks there first via LD_LIBRARY_PATH, which sidesteps
# same-named host libs that qemu -L cannot shadow.
install_modules() {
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
}

# setup_interp_argv: environment and interpreter argv for the bwrap runners —
# INTERP_ENV prepends "env LD_LIBRARY_PATH=...", INTERP_ARGV is the interpreter
# with the modules dir and the script under test; runners append their own
# fetch/gen arguments
setup_interp_argv() {
	if [ -n "$UCODE" ]; then
		INTERP_ENV=(env LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$UCODE_DIR")
		INTERP_ARGV=("$UCODE" -L "$WORK/mods" "$UCODE_SCRIPT")
	else
		INTERP_ENV=(env LD_LIBRARY_PATH=/xlibs)
		INTERP_ARGV=("$QEMU" -L "$SYS" "$SYS/usr/bin/ucode" -L "$WORK/mods" "$UCODE_SCRIPT")
	fi
}
