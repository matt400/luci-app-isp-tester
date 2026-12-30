#!/bin/sh
# Tests of keep_ram_data (root/etc/init.d/isp_tester): the data collected in
# RAM moves to the USB folder without replacing what is there. The function is
# cut out of the init script.
#
#   sh tests/init/test_data_dir.sh

set -u
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
FAILS=0

check() { # name, command...
	n=$1; shift
	if "$@"; then echo "ok   $n"; else echo "FAIL $n"; FAILS=$((FAILS + 1)); fi
}
is() { [ "$(cat "$1" 2>/dev/null)" = "$2" ]; }

sed -n '/^keep_ram_data() {/,/^}/p' "$HERE/../../root/etc/init.d/isp_tester" > "$T/fn"
check "the function is there" [ -s "$T/fn" ]
# shellcheck disable=SC2034 # used by the function
DATA=$T/ram
# shellcheck disable=SC1091
. "$T/fn"

mkdir -p "$T/ram" "$T/empty" "$T/stick"
echo ram > "$T/ram/events.json"; echo now > "$T/ram/alive.json"

keep_ram_data "$T/empty"
check "an empty folder gets all of it" is "$T/empty/events.json" ram

echo stick > "$T/stick/events.json"; echo old > "$T/stick/alive.json"
keep_ram_data "$T/stick"
check "the stick's timeline stays" is "$T/stick/events.json" stick
check "the RAM data aside, for the collector" is "$T/stick/ram/events.json" ram
check "this boot's sign of life" is "$T/stick/alive.json" now

# the copy fails (stick full): not taken as done
mkdir -p "$T/bad"; echo stick > "$T/bad/events.json"
cp() { return 1; }
if keep_ram_data "$T/bad"; then r=0; else r=1; fi
check "a failed copy: not done" [ "$r" = 1 ]
check "nothing half copied is left" [ ! -e "$T/bad/ram" ]

# ---- the folder changed or cleared in the settings: the timeline goes along
unset -f cp
sed -n '/^setup_data_dir() {/,/^}/p' "$HERE/../../root/etc/init.d/isp_tester" |
	grep -v '/tmp|/tmp/' > "$T/fn2"        # (this test's own folder is in /tmp)
check "the setup function is there" [ -s "$T/fn2" ]
# shellcheck disable=SC1091
. "$T/fn2"
# shellcheck disable=SC2034 # read through eval
CONF=
config_get() { eval "$1=\$CONF"; }
on_own_mount() { :; }
logger() { :; }
DATA=$T/data
mkdir -p "$DATA" "$T/a" "$T/b"; echo tl > "$DATA/events.json"
CONF=$T/a; setup_data_dir
check "folder set: the data is there" is "$T/a/isp-tester/events.json" tl
CONF=$T/b; setup_data_dir
check "another folder: the data goes along" is "$T/b/isp-tester/events.json" tl
check "... and is linked" [ "$(readlink "$DATA")" = "$T/b/isp-tester" ]
# shellcheck disable=SC2034
CONF=; setup_data_dir
check "folder cleared: in RAM again, with the timeline" is "$DATA/events.json" tl
check "... no link" [ ! -L "$DATA" ]
check "... the folder keeps its copy" is "$T/b/isp-tester/events.json" tl

# ---- monitoring switched off: the folder is linked all the same
sed -n '/^start_service() {/,/^}/p' "$HERE/../../root/etc/init.d/isp_tester" |
	sed 's|/usr/bin/ucode|:|' > "$T/fn3"
check "the start function is there" [ -s "$T/fn3" ]
(
	# shellcheck disable=SC1091
	. "$T/fn3"
	config_load() { :; }
	config_get_bool() { eval "$1=0"; }
	stats_sum() { :; }
	RUN=$T/run
	procd_open_instance() { echo started > "$T/started"; }
	rm -rf "$DATA"
	# shellcheck disable=SC2034
	CONF=$T/b
	start_service
)
check "off: the timeline on the stick is still read" is "$DATA/events.json" tl
check "... and nothing is started" [ ! -e "$T/started" ]
rm -f "$DATA"

# ---- what a generator leaves running (tvport-gen.uc: the link watcher) must not
# keep procd's lock of the service (rc.common / procd.sh: flock on fd 1000):
# the next reload waited for it for ever. (dash knows no fd above 9)
LSH=
if command -v busybox >/dev/null 2>&1; then LSH="busybox ash"
elif command -v bash >/dev/null 2>&1; then LSH=bash; fi
if [ -n "$LSH" ] && command -v flock >/dev/null 2>&1; then
	printf '#!/bin/sh\nsleep 20 < /dev/null > /dev/null 2>&1 &\necho $! >> "%s"\n' "$T/left" > "$T/gen"
	chmod +x "$T/gen"
	sed -n '/^start_service() {/,/^}/p' "$HERE/../../root/etc/init.d/isp_tester" |
		sed "s|/usr/bin/ucode|$T/gen|" > "$T/fn4"
	cat > "$T/locked.sh" <<EOF
. "$T/fn4"
config_load() { :; }
config_get_bool() { eval "\$1=0"; }
setup_data_dir() { :; }
stats_sum() { :; }
RUN="$T/run"
exec 1000>"$T/lock"
flock 1000
start_service
EOF
	$LSH "$T/locked.sh"
	check "both generators ran" [ "$(wc -l < "$T/left")" = 2 ]
	check "a process they leave does not hold the service's lock" flock -n "$T/lock" true
	while read -r p; do kill "$p" 2>/dev/null; done < "$T/left"
fi

# ---- the interval as the shell takes it: "08" is an octal error, and the
# service did not start at all
sed -n '/config_get interval general interval/,/wd=60/p' "$HERE/../../root/etc/init.d/isp_tester" > "$T/iv"
check "the interval code is there" [ -s "$T/iv" ]
wd_of() { # the setting -> the watchdog's seconds
	cat > "$T/run.sh" <<EOF
config_get() { interval="$1"; }
. "$T/iv"
echo "\$wd"
EOF
	sh "$T/run.sh" 2>/dev/null
}
check "interval 08" [ "$(wd_of 08)" = 60 ]
check "interval 030" [ "$(wd_of 030)" = 180 ]
check "interval 30" [ "$(wd_of 30)" = 180 ]
check "interval 0" [ "$(wd_of 0)" = 60 ]
check "interval 10s" [ "$(wd_of 10s)" = 60 ]

# ---- push.sh: a transfer ended by the time limit says so
mkdir -p "$T/bin" "$T/run" "$T/var"
echo '[]' > "$T/run/events.json"; echo key > "$T/key"
cat > "$T/bin/uci" <<EOF
#!/bin/sh
case "\$*" in *.host) echo 192.0.2.9 ;; *.user) echo u ;; *.key) echo "$T/key" ;; *) exit 1 ;; esac
EOF
printf '#!/bin/sh\nexit 124\n' > "$T/bin/dbclient"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/logger"
chmod +x "$T/bin/uci" "$T/bin/dbclient" "$T/bin/logger"
PATH="$T/bin:$PATH" ISP_TESTER_RUNDIR="$T/run" ISP_TESTER_VARDIR="$T/var" sh "$HERE/../../root/usr/share/isp-tester/push.sh" send > "$T/push.out" 2>&1
check "push: a timeout is a timeout ($(cat "$T/push.out"))" grep -q '"err":"timeout"' "$T/var/push.json"

# ---- the lock of a send that was killed, its number now another process's
sleep 20 & other=$!
echo "$other" > "$T/var/push.lock"; rm -f "$T/var/push.json"
PATH="$T/bin:$PATH" ISP_TESTER_RUNDIR="$T/run" ISP_TESTER_VARDIR="$T/var" sh "$HERE/../../root/usr/share/isp-tester/push.sh" send > "$T/push.out" 2>&1
check "push: a stale lock is taken over ($(cat "$T/push.out"))" [ -s "$T/var/push.json" ]
kill "$other" 2>/dev/null

# ---- F6: the archive: every file the manifest names, their sums, no secret.
# With the tar and the gzip of this machine, and with busybox's when it is there
echo '[{"ts":100,"type":"a"},{"ts":900,"type":"b"}]' > "$T/run/events.json"
printf 'ts,rtt\n1,2\n' > "$T/run/samples.csv"
mkdir -p "$T/run/lab" "$T/var/snaps" "$T/etc"
echo '{"r":1}' > "$T/run/lab/123.json"; echo '[]' > "$T/var/snaps/list.json"; echo 'masked' > "$T/var/snaps/77.txt"; echo '{"v":1,"out":[]}' > "$T/etc/outages.json"
echo '{"list":[]}' > "$T/etc/lab.json"; echo '{"list":[]}' > "$T/etc/tvtest.json"; echo 'secret-token' > "$T/etc/peer.key"
pack() { PATH="$1$T/bin:$PATH" ISP_TESTER_RUNDIR="$T/run" ISP_TESTER_VARDIR="$T/var" ISP_TESTER_ETC="$T/etc" sh "$HERE/../../root/usr/share/isp-tester/push.sh" pack "$T/$2" > "$T/pack.out" 2>&1; }
for how in system busybox; do
	P=; if [ $how = busybox ]; then command -v busybox >/dev/null 2>&1 || continue; mkdir -p "$T/bb"; for c in tar gzip sha256sum head wc; do ln -sf "$(command -v busybox)" "$T/bb/$c"; done; P="$T/bb:"; fi
	pack "$P" "$how.tar.gz"
	rm -rf "$T/un"; mkdir "$T/un"
	check "pack ($how): readable by tar ($(cat "$T/pack.out"))" tar -xzf "$T/$how.tar.gz" -C "$T/un"
	check "pack ($how): what is in it" [ "$(cd "$T/un" && find . -type f | sort | tr '\n' ' ')" = "./change-tests.json ./events.json ./lab/123.json ./manifest.json ./outages.json ./samples.csv ./snaps/77.txt ./snaps/list.json ./tv-tests.json " ]
	check "pack ($how): the sums are right" python3 - "$T/un" <<'PY'
import hashlib, json, os, sys
d = sys.argv[1]
m = json.load(open(os.path.join(d, 'manifest.json')))
have = {os.path.relpath(os.path.join(p, f), d) for p, _, fs in os.walk(d) for f in fs} - {'manifest.json'}
assert {f['name'] for f in m['files']} == have, m
for f in m['files']:
	assert hashlib.sha256(open(os.path.join(d, f['name']), 'rb').read()).hexdigest() == f['sha256'], f
assert (m['from'], m['to']) == (100, 900), m
PY
	check "pack ($how): no key or token" [ -z "$(grep -rl secret-token "$T/un")" ]
	check "pack ($how): nothing is left behind" [ -z "$(ls -d "$T"/var/push.*.d "$T/$how".tar.gz.* 2>/dev/null)" ]
done

# ---- the archive of a send that was killed does not stay in RAM
echo x > "$T/var/push.1.tar.gz"
PATH="$T/bin:$PATH" ISP_TESTER_RUNDIR="$T/run" ISP_TESTER_VARDIR="$T/var" sh "$HERE/../../root/usr/share/isp-tester/push.sh" send > "$T/push.out" 2>&1
check "push: the archive of a killed send is removed" [ ! -e "$T/var/push.1.tar.gz" ]

# ---- the user's own key may be an ECDSA one
printf '#!/bin/sh\necho "Public key portion is:"\necho "ecdsa-sha2-nistp256 AAAA root@r"\necho "Fingerprint: SHA256:x"\n' > "$T/bin/dropbearkey"
chmod +x "$T/bin/dropbearkey"
PATH="$T/bin:$PATH" ISP_TESTER_VARDIR="$T/var" sh "$HERE/../../root/usr/share/isp-tester/push.sh" pubkey > "$T/push.out" 2>&1
check "push: an ECDSA public key ($(cat "$T/push.out"))" grep -q '"pubkey":"ecdsa-sha2-nistp256 AAAA root@r"' "$T/push.out"

# ---- "Save & Apply" in Statistics: only for what is read there, and not in the
# middle of a test
sed -n '/^stats_sum() {/,/^}/p; /^stats_changed() {/,/^}/p' "$HERE/../../root/etc/init.d/isp_tester" > "$T/fn3"
# shellcheck disable=SC1091
. "$T/fn3"
# shellcheck disable=SC2034
RUN=$T/var PID=$T/pid
reload() { DONE=$((DONE + 1)); }
uci() { printf "luci_statistics.collectd_ping.Hosts='%s'\nluci_statistics.collectd_cpu.enable='%s'\n" "$HOSTS" "$CPU"; }
HOSTS=192.0.2.1 CPU=0 DONE=0
stats_sum > "$RUN/stats.sum"
CPU=1; stats_changed
check "statistics: another plugin's setting restarts nothing" [ "$DONE" = 0 ]
HOSTS=192.0.2.2; stats_changed
check "statistics: the ping hosts do" [ "$DONE" = 1 ]
echo $$ > "$PID"; : > "$RUN/lab.run"
stats_changed
check "statistics: not while a change is tried, but noted" [ "$DONE$(ls "$RUN/stats.wait" 2>/dev/null)" = "1$RUN/stats.wait" ]
echo 999999999 > "$PID"; stats_changed
check "statistics: a test of a monitor that is gone holds up nothing" [ "$DONE" = 2 ]
unset -f uci reload

echo
if [ "$FAILS" -ne 0 ]; then echo "test_data_dir: $FAILS failed"; exit 1; fi
echo "test_data_dir: all passed"
