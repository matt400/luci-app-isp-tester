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

# ---- the tests: side by side, as they mostly wait in real time. What a step
# prints is shown when it is over.
await() { for a in "$@"; do while [ ! -e "$STUB/done.$a" ]; do sleep 0.5; done; done; }
N=0
job() {      # job <nice level> <title> <command...>
	N=$((N + 1))
	prio=$1; title=$2; shift 2
	(
		t=$(date +%s)
		renice -n "$prio" "$(exec sh -c 'echo $PPID')" > /dev/null
		# (this one only computes, on every processor: when those that measure
		# time, igmp and the collector, are over; the change lab has routers of
		# its own, like the simulated failures: after them, not beside them)
		case "$prio" in
		19) await 1 3 ;;
		1) await 2 ;;
		esac
		if "$@"; then r=ok; else r=FAILED; fi
		: > "$STUB/done.$N"
		# they measure real time, and a machine of the CI stands still for ten
		# seconds now and then. What failed runs once more when all the others are
		# over, one at a time: a fault of the code fails there too
		if [ $r = FAILED ]; then
			while [ ! -e "$STUB/total" ]; do sleep 0.5; done
			# shellcheck disable=SC2046
			await $(seq "$(cat "$STUB/total")")
			while ! mkdir "$STUB/alone" 2>/dev/null; do sleep 0.5; done
			echo "==== $title: FAILED, once more with the machine to itself"
			if "$@"; then r='ok the second time'; fi
			rmdir "$STUB/alone"
		fi
		echo "==== $title: $r, $(($(date +%s) - t)) s"
		[ "$r" != FAILED ]
	) > "$STUB/out.$N" 2>&1 &
	eval "PID_$N=\$! TITLE_$N=\$title"
}

t_tsmon() {
	gcc -std=gnu99 -O1 -g -Wall -Wextra -fsanitize=address,undefined -fno-sanitize-recover=undefined \
		-fno-omit-frame-pointer -o "$STUB/isp-tester-tsmon" tsmon/src/tsmon.c || return 1
	gcc -std=gnu99 -O1 -g -Wall -Wextra -fsanitize=address,undefined -fno-sanitize-recover=undefined \
		-o "$STUB/tsmon-unit" tests/tsmon/unit.c && "$STUB/tsmon-unit" || return 1
	env TSMON="$STUB/isp-tester-tsmon" JOBS=16 python3 tests/par.py tests/tsmon/test_tsmon.py tests/tsmon/test_copy.py
}

# one ucode unit test, in a folder of its own (some modules write to VARDIR)
t_uc() {
	d=$(mktemp -d "$STUB/uc.XXXXXX")
	# many take time() once and compare whole seconds with it: they start with a
	# fresh second, so it does not change in the middle of a short test
	ns=$(date +%N)
	case "$ns" in
	*[!0-9]*|''|[01]*) ;;
	*) sleep "$(awk -v n="$ns" 'BEGIN { printf "%.3f", 1.005 - n / 1e9 }')" ;;
	esac
	case "$1" in */test_outage.uc|*/test_repair.uc|*/test_proof.uc|*/test_trace.uc)
		# (a router of its own made of files: the outage goes through all of it)
		mkdir -p "$d/sys" "$d/etc" "$d/proc/net"
		# (called udhcpc, the program the repair looks for; the stand-ins come
		# before the real modules UCODE may name)
		U=${UCODE%% *}; O=${UCODE#"$U"}
		ln -s "$(command -v "$U")" "$d/udhcpc"
		# shellcheck disable=SC2086
		TZ=UTC ISP_TESTER_LOOP=LOOP ISP_TESTER_IP=/sbin/ip ISP_TESTER_BRIDGE=/bin/false ISP_TESTER_NFT=/bin/false \
			ISP_TESTER_RUN="$d" ISP_TESTER_CRONTAB="$d/cron" ISP_TESTER_CONFIG=/dev/null ISP_TESTER_VARDIR="$d" ISP_TESTER_ETC="$d/etc" ISP_TESTER_SYSNET="$d/sys" \
			ISP_TESTER_PROC="$d/proc" ISP_TESTER_DNSMASQ="$d/dns" ISP_TESTER_ROOT="$d/none" ISP_TESTER_SYSUPGRADE="$d/su" \
			ISP_TESTER_TRACEROUTE=/bin/false "$d/udhcpc" -L "$PWD/tests/uc/stub/*.uc" $O "$1" && return 0 ;;
	*)
		TZ=UTC ISP_TESTER_RUNDIR="$d" ISP_TESTER_VARDIR="$d" ISP_TESTER_ETC="$d/etc" $UCODE -L "$PWD/tests/uc/stub/*.uc" "$1" && return 0 ;;
	esac
	echo "FAILED: $1"
	return 1
}

t_cases() {
	gcc -std=gnu99 -O2 -o "$STUB/tsmon-cases" tsmon/src/tsmon.c || return 1
	env TSMON="$STUB/tsmon-cases" python3 tests/cases/run.py
}

t_selfcheck() {
	gcc -std=gnu99 -O2 -o "$STUB/tsmon-self" tsmon/src/tsmon.c || return 1
	env TSMON="$STUB/tsmon-self" JOBS=8 python3 tests/par.py tests/selfcheck/test_selfcheck.py
}

t_units() {
	for w in 0 1 2 3 4 5; do
		(
			k=0 rc=0
			for f in tests/uc/test_*.uc; do
				case "$f" in */test_wancause.uc) continue ;; esac      # (a step of its own)
				[ $(((k += 1) % 6)) = "$w" ] || continue
				# (some wait for other programs: once more, as in par.py)
				t_uc "$f" || { echo "again: $f"; t_uc "$f"; } || rc=1
			done
			exit $rc
		) &
		eval "W$w=\$!"
	done
	rc=0
	for w in "$W0" "$W1" "$W2" "$W3" "$W4" "$W5"; do wait "$w" || rc=1; done
	return $rc
}

if [ "$WHAT" = all ] || [ "$WHAT" = test ]; then
	export UCODE
	# (the ones that measure milliseconds go before those that only compute)
	job 0 "igmp: tests against a simulated operator (ASan + UBSan)" env IGMP_BUILD="$STUB" python3 tests/igmp/test_igmp.py
	job 0 "failures brought about by hand, on a real bridge (needs root, nft, tc)" python3 tests/fault/test_fault.py
	job 5 "the collector on a simulated router, the IPTV test tab in it (needs ucode with uloop)" \
		env JOBS=32 python3 tests/par.py tests/collector/test_collector.py tests/collector/test_tvtest.py tests/collector/test_lab.py
	job 1 "a change tried and taken back, also on a real bridge (needs root, nft, tc)" python3 tests/lab/test_lab.py
	job 5 "loop test, offload off and on, the port down and up (needs root, nft)" python3 tests/outage/test_run.py
	job 5 "is the router in order, the picture of an outage (needs root, bridge, nft)" python3 tests/outage/test_netstate.py
	job 5 "the self-check: every check in order, broken and without data" t_selfcheck
	job 10 "tsmon: tests on synthetic captures (ASan + UBSan)" t_tsmon
	job 5 "init script: the data folder" sh tests/init/test_data_dir.sh
	job 5 "querier-gen" sh tests/querier/test_querier_gen.sh
	job 5 "tvport-gen" sh tests/tvport/test_tvport_gen.sh
	job 5 "ucode unit tests" t_units
	job 10 "probable-cause analysis (diagnose.js)" node --test tests/js/*.test.js
	job 10 "translations and event types" python3 tests/consistency/test_consistency.py
	job 10 "cases with a known truth: found, missed, made up" t_cases
	job 19 "why the Internet is gone: every combination" t_uc tests/uc/test_wancause.uc
	echo "$N" > "$STUB/total"
	i=0
	while [ $((i += 1)) -le $N ]; do
		p='' t=''
		eval "p=\$PID_$i t=\$TITLE_$i"
		wait "$p" || bad "$t"
		echo; cat "$STUB/out.$i"
	done
fi

echo
if [ -n "$FAILED" ]; then
	echo "FAILED:$FAILED"
	exit 1
fi
echo "all passed"
