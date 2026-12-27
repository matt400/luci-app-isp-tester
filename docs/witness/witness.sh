#!/bin/sh
# A look at your line from outside, for the outage part of ISP Tester.
# Runs on a machine of your own somewhere else (a VPS, a friend's server), from
# cron once a minute:
#
#   * * * * * /path/witness.sh ROUTER GATEWAY BEFORE /var/www/html/SECRET/witness.json
#
#   ROUTER   the public address (or DynDNS name) of your router
#   GATEWAY  the ISP's gateway, as ISP Tester shows it
#   BEFORE   the hop before the gateway on the way from this machine, or "-"
#            (traceroute GATEWAY shows it)
#   the last one: a file your web server serves. Its address goes into
#            ISP Tester -> Settings (witness_url). Use a name nobody can guess.
#
# This machine learns your public address. Behind CGNAT, or when the router does
# not answer pings from the Internet, the column "router" is always 0 - then
# only the gateway can tell something, and only if it answers from outside when
# all is well. Two days of minutes are kept.
[ $# -eq 4 ] || { sed -n '2,20p' "$0"; exit 2; }
KEEP=2880
LOG="$4.log"
up() { [ "$1" != - ] && ping -c 2 -W 2 "$1" >/dev/null 2>&1 && echo 1 || echo 0; }
echo "$(date +%s) $(up "$1") $(up "$2") $(up "$3")" >> "$LOG"
if [ "$(wc -l < "$LOG")" -gt $((KEEP + 60)) ]; then tail -n "$KEEP" "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"; fi
awk 'BEGIN { printf "{\"v\":1,\"list\":[" } { printf "%s{\"ts\":%d,\"router\":%d,\"gw\":%d,\"before\":%d}", (NR > 1 ? "," : ""), $1, $2, $3, $4 } END { print "]}" }' "$LOG" > "$4.tmp" && mv "$4.tmp" "$4"
