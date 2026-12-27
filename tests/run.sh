#!/bin/sh
# Lint and tests of the whole package, the same as CI (.github/workflows/test.yml).
#
#   sh tests/run.sh            everything
#   sh tests/run.sh lint       only the linters
#   sh tests/run.sh test       only the tests
#
# Needs: ucode (with the fs module; uloop for the collector test, which is
# skipped without it), shellcheck, gcc, python3, node + npm.
# UCODE may carry options, e.g. UCODE="ucode -L /path/to/ucode/build".

set -u
cd "$(dirname "$0")/.." || exit 1
UCODE=${UCODE:-ucode}
WHAT=${1:-all}
FAILED=

step() { echo; echo "==== $1"; }
bad() { FAILED="$FAILED
  - $1"; }

# empty native modules stand in for the ones only a router has (uloop, uci,
# ubus): enough to compile, the tests do not load them
STUB=$(mktemp -d)
trap 'rm -rf "$STUB"' EXIT
for m in uloop uci ubus; do : > "$STUB/$m.so"; done

if [ "$WHAT" = all ] || [ "$WHAT" = lint ]; then
	step "ucode: syntax and imports"
	for f in root/usr/share/isp-tester/*.uc root/usr/share/rpcd/ucode/luci.isp_tester; do
		$UCODE -L "$STUB" -c -o /dev/null "$f" || bad "ucode $f"
	done
	for f in root/usr/share/isp-tester/lib/*.uc; do
		# (through an import: the ucode of OpenWrt 24.10 does not know -cmodule)
		$UCODE -L "$STUB" -c -o /dev/null -e "import * as m from '$PWD/$f';" || bad "ucode $f"
	done

	step "ucode: names used before they are declared"
	node tests/lint/uclint.mjs root/usr/share/isp-tester/*.uc root/usr/share/isp-tester/lib/*.uc \
		root/usr/share/rpcd/ucode/luci.isp_tester || bad "ucode undeclared names"

	step "shellcheck"
	shellcheck -S warning \
		root/etc/init.d/isp_tester \
		root/etc/uci-defaults/80_luci-isp-tester \
		root/etc/hotplug.d/ntp/90-isp-tester \
		root/usr/share/isp-tester/push.sh docs/witness/witness.sh \
		tests/run.sh tests/init/test_data_dir.sh tests/querier/test_querier_gen.sh tests/tvport/test_tvport_gen.sh || bad shellcheck

	step "eslint"
	npx --no-install eslint htdocs || bad eslint

	step "tsmon, igmp: gcc -Werror"
	gcc -std=gnu99 -O2 -Wall -Wextra -Wformat=2 -Wshadow -Werror -fsyntax-only tsmon/src/tsmon.c || bad "tsmon warnings"
	gcc -std=gnu99 -O2 -Wall -Wextra -Wformat=2 -Wshadow -Werror -fsyntax-only tsmon/src/igmp.c || bad "igmp warnings"
	gcc -std=gnu99 -O2 -Wall -Wextra -Wformat=2 -Wshadow -Werror -fsyntax-only tsmon/src/loop.c || bad "loop warnings"
	# OpenWrt builds against musl, which does not pull in what glibc does
	# (struct timeval without <sys/time.h>); the kernel headers come from the host
	if command -v musl-gcc >/dev/null 2>&1; then
		step "tsmon, igmp: musl-gcc -Werror"
		MH=$(mktemp -d)
		for h in linux asm-generic; do ln -s "/usr/include/$h" "$MH/$h"; done
		ln -s "/usr/include/$(gcc -print-multiarch)/asm" "$MH/asm"
		musl-gcc -std=gnu99 -Os -I"$MH" -Wall -Wextra -Werror -D_FORTIFY_SOURCE=1 -fsyntax-only tsmon/src/tsmon.c || bad "tsmon on musl"
		musl-gcc -std=gnu99 -Os -I"$MH" -Wall -Wextra -Werror -D_FORTIFY_SOURCE=1 -fsyntax-only tsmon/src/igmp.c || bad "igmp on musl"
		musl-gcc -std=gnu99 -Os -I"$MH" -Wall -Wextra -Werror -D_FORTIFY_SOURCE=1 -fsyntax-only tsmon/src/loop.c || bad "loop on musl"
		rm -rf "$MH"
	fi
fi

if [ "$WHAT" = all ] || [ "$WHAT" = test ]; then
	step "tsmon: tests on synthetic captures (ASan + UBSan)"
	TSMON_BIN=$STUB/isp-tester-tsmon
	if gcc -std=gnu99 -O1 -g -Wall -Wextra -fsanitize=address,undefined -fno-sanitize-recover=undefined \
		-fno-omit-frame-pointer -o "$TSMON_BIN" tsmon/src/tsmon.c; then
		TSMON=$TSMON_BIN python3 tests/tsmon/test_tsmon.py || bad "tsmon tests"
	else
		bad "tsmon build"
	fi

	step "igmp: tests against a simulated operator (ASan + UBSan)"
	# (it builds the helper itself: once as shipped, once with short times)
	IGMP_BUILD=$STUB UCODE="$UCODE" python3 tests/igmp/test_igmp.py || bad "igmp tests"

	step "ucode unit tests"
	# (a folder of their own: some modules write to VARDIR)
	for f in tests/uc/test_*.uc; do
		case "$f" in */test_outage.uc|*/test_repair.uc)
			# (a router of its own made of files: the outage goes through all of it)
			rm -rf "$STUB/ot"; mkdir -p "$STUB/ot/sys" "$STUB/ot/etc" "$STUB/ot/proc/net"
			# (called udhcpc, the program the repair looks for; the stand-ins come
			# before the real modules UCODE may name)
			U=${UCODE%% *}; O=${UCODE#"$U"}
			ln -s "$(command -v "$U")" "$STUB/ot/udhcpc"
			TZ=UTC ISP_TESTER_LOOP=LOOP ISP_TESTER_IP=/sbin/ip ISP_TESTER_BRIDGE=/bin/false ISP_TESTER_NFT=/bin/false \
				ISP_TESTER_RUN="$STUB/ot" ISP_TESTER_CRONTAB="$STUB/ot/cron" ISP_TESTER_CONFIG=/dev/null ISP_TESTER_VARDIR="$STUB/ot" ISP_TESTER_ETC="$STUB/ot/etc" ISP_TESTER_SYSNET="$STUB/ot/sys" \
				ISP_TESTER_PROC="$STUB/ot/proc" ISP_TESTER_DNSMASQ="$STUB/ot/dns" ISP_TESTER_ROOT="$STUB/ot/none" ISP_TESTER_SYSUPGRADE="$STUB/ot/su" \
				ISP_TESTER_TRACEROUTE=/bin/false "$STUB/ot/udhcpc" -L "$PWD/tests/uc/stub/*.uc" $O "$f" || bad "$f"
			continue ;;
		esac
		TZ=UTC ISP_TESTER_VARDIR="$STUB" ISP_TESTER_ETC="$STUB/etc" $UCODE -L "$PWD/tests/uc/stub/*.uc" "$f" || bad "$f"
	done

	step "is the router in order, the picture of an outage (needs root, bridge, nft)"
	UCODE="$UCODE" python3 tests/outage/test_netstate.py || bad "netstate"

	step "loop test, offload off and on, the port down and up (needs root, nft)"
	UCODE="$UCODE" python3 tests/outage/test_run.py || bad "outage-run"

	step "init script: the data folder"
	sh tests/init/test_data_dir.sh || bad "init data folder"
	step "querier-gen"
	UCODE="$UCODE" sh tests/querier/test_querier_gen.sh || bad querier-gen

	step "tvport-gen"
	UCODE="$UCODE" sh tests/tvport/test_tvport_gen.sh || bad tvport-gen

	step "probable-cause analysis (diagnose.js)"
	node --test tests/js/*.test.js || bad diagnose.js

	step "translations and event types"
	python3 tests/consistency/test_consistency.py || bad consistency

	step "the collector on a simulated router (needs ucode with uloop)"
	UCODE="$UCODE" python3 tests/collector/test_collector.py || bad collector

	step "failures brought about by hand, on a real bridge (needs root, nft, tc)"
	UCODE="$UCODE" python3 tests/fault/test_fault.py || bad "failures by hand"

	step "the IPTV test tab in the collector"
	UCODE="$UCODE" python3 tests/collector/test_tvtest.py || bad "IPTV test tab"
fi

echo
if [ -n "$FAILED" ]; then
	echo "FAILED:$FAILED"
	exit 1
fi
echo "all passed"
