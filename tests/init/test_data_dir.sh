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

echo
if [ "$FAILS" -ne 0 ]; then echo "test_data_dir: $FAILS failed"; exit 1; fi
echo "test_data_dir: all passed"
