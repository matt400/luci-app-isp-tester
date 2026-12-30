# What the package is meant to do

One sentence each, taken from the README, the comments in the code and in
`/etc/config/isp_tester`. Nothing was added that is not written there.

Proof:

- `check x`: the self-check looks at it on the router (*Services → ISP Tester → Tests → Tester*).
- `tests/…: text`: that test, or that line of it.
- `manual`: only by hand on a router. Beside a test: the test covers only a part.
- `unverified`: nothing shows it. Beside a test: that part of the sentence.

`tests/consistency` holds the names against the tests and the checks.

## Runs and stores

| | What | Where it is said | Proof |
|---|---|---|---|
| R1 | Exactly one collector runs; the one the system started ends any other. | collector.uc | check service; tests/selfcheck/test_selfcheck.py: test_two_of_them |
| R2 | A collector that hangs or crashes is restarted by the system. | init.d/isp_tester | check watchdog; manual |
| R3 | Switched off in the settings, nothing is measured, and it stays off after a reboot. | config `general.enabled` | manual |
| R4 | The state is written once per measuring interval. | config `general.interval` | check fresh |
| R5 | Timeline, history and CSV are in RAM unless a mounted folder is set; an empty folder where the stick is missing is not used. | config `general.data_dir`, README | check folder; tests/init/test_data_dir.sh |
| R6 | What was collected in RAM is joined to what is on the stick, nothing is overwritten. | init.d/isp_tester | tests/collector/test_collector.py: test_data_from_ram_joined_to_the_stick |
| R7 | The CSV keeps the hours that were set, in the current file and the one before it. | config `general.keep_h` | tests/uc/test_config.uc: keep 24 h at 10 s; tests/collector/test_collector.py: test_csv_rotates_without_rewriting |
| R8 | The files stay readable: events in order, as many columns as the header has. | collector.uc | check files; tests/collector/test_collector.py: test_csv_new_column_without_room |
| R9 | A reboot and any time without measuring are entries of the timeline. | collector.uc `gap_check` | tests/uc/test_review24.uc: gap over a reboot: its end and the boot |
| R10 | Times are put right when the clock is set after the start; an unsynchronized clock is reported. | clock.uc | check clock; tests/uc/test_boot.uc: restart after the step: every entry of run 1 moved |
| R11 | The package works on OpenWrt 24.10 and 25.12+, installed with opkg or apk. | README | manual |
| R12 | Both packages are used in the same version. | README (one release) | check versions; tests/selfcheck/test_selfcheck.py: test_versions |
| R13 | Without isp-tester-tsmon everything but picture quality, channel names and the TV tests works. | README, tsmon/Makefile | tests/selfcheck/test_selfcheck.py: test_tsmon; manual |
| R14 | Its own load is shown, and there is one wake-up a second at most. | collector.uc | tests/collector/test_collector.py: test_one_wakeup_a_second |

## Internet

| | What | Where it is said | Proof |
|---|---|---|---|
| R15 | The ping comes from collectd; the tester does not send its own all the time. | collector.uc, README | check collectd; check ping |
| R16 | Loss, round-trip time and jitter above the limits turn the status yellow or red. | config `wan.loss_warn`, `loss_fail`, `rtt_warn`, `jitter_warn` | tests/uc/test_wan.uc: a heavy loss, another lost a ping: marked so; unverified |
| R17 | One lost ping is not an outage. | config `wan.loss_warn` | tests/uc/test_wan.uc: one lost ping each: a lost ping, no outage |
| R18 | The interface, its session and the gateway are taken from netifd. | collector.uc | check wan |
| R19 | A traceroute is made when a loss begins, not more often than set. | config `wan.trace`, `trace_cooldown` | tests/uc/test_parsers.uc: judge first bad skips the silent hop; unverified |
| R20 | Bufferbloat is found from the ping under load. | config `wan.bloat*` | tests/uc/test_wan.uc: another target under load: no bufferbloat from the old base |
| R21 | IPv6 is watched: prefix, default route, ping. | config `wan.ipv6` | tests/uc/test_review27.uc: gone at two readings: lost |
| R22 | The optical signal of an SFP module is watched when the module tells it. | config `wan.sfp*` | tests/uc/test_parsers.uc: sfp values; manual |
| R23 | DNS servers that fail are named, only those of the WAN. | config `dns` | tests/uc/test_wan.uc: not entered (the ISP; tests/uc/test_review28_03.uc: a bad server is found with dnsmasq in a jail |
| R24 | The cause of an outage is named, layer by layer, with what to do. | README, config `outage` | check cause; tests/uc/test_wancause.uc: one of every layer; tests/js/outage.test.js |
| R25 | A few damaged frames do not hide the real cause. | wancause.uc | check cause; tests/uc/test_wancause.uc: one damaged frame, three flaps an hour ago: notes |
| R26 | *Repair by itself* is off by default, goes from the mildest step on, resets the port at most 6 times a day. | config `outage.repair`, README | tests/uc/test_repair.uc: never more than six; tests/uc/test_repair.uc: one round in ten minutes |

## TV

| | What | Where it is said | Proof |
|---|---|---|---|
| R27 | The bitrate is read every second, so short freezes are seen. | config `iptv.sample_interval`, `stall_after` | tests/uc/test_iptv.uc: freeze: stall and resume; check tvflow |
| R28 | The channel watched is recognized and named from the stream or by hand. | config `iptv.names`, `channel` | check tvch; tests/tsmon/test_tsmon.py: test_euro_in_a_channel_name |
| R29 | Changing the channel or switching the decoder off is not a freeze. | config `iptv.off_after` | tests/uc/test_iptv.uc: zap: no stall, no resume; tests/uc/test_review28_01.uc: a channel change |
| R30 | What the decoders fetch in standby is not a freeze. | config `iptv.svc_kbps` | tests/uc/test_iptv.uc: data fetch: no freeze, logged as one start |
| R31 | Lost packets are counted all the time; a changed order or a packet that comes twice is not a loss. | config `iptv.quality` | check loss; tests/cases/run.py |
| R32 | One lost packet now and then is noted without a warning. | config `iptv.q_repeat` | tests/uc/test_round29.uc: one packet lost: noted, no warning |
| R33 | Delivery jitter is told apart from loss. | config `iptv.df_warn` | tests/uc/test_quality.uc: with lost packets it is a loss (ts_errors), not jitter |
| R34 | A loss inside the router is told apart from one before it. | config `iptv.out_check` | tests/uc/test_outwatch.uc: only on the way out: inside the router; manual |
| R35 | The packets' headers around a loss are kept as PCAP, off by default, and downloaded with other addresses. | README, config `iptv.capture` | tests/tsmon/test_tsmon.py: test_no_real_address_goes_out; tests/uc/test_rpcd.uc: the original only when it was confirmed |
| R36 | Restarts and DHCP of the decoders are noted. | config `iptv.decoders`, `dhcp` | tests/uc/test_iptv.uc: hourly DISCOVER at the lease end is a renewal, not dhcp_new |
| R37 | It is noted who sends the IGMP queries, and when they stop. | config `iptv.igmp_query` | tests/uc/test_review26.uc: it reports and there was no query: silent |
| R38 | The IGMP querier setting is in a system script, stays without the package, and a difference is shown. | config `querier`, README | check querier; tests/querier/test_querier_gen.sh |
| R39 | *Always feed TV to these ports* sets the ports, never the one towards the ISP, and gives a removed one its default back. | config `tvport` | check tvport; tests/tvport/test_tvport_gen.sh; tests/js/tvport.test.js: the uplink is never offered nor accepted |

## Ports

| | What | Where it is said | Proof |
|---|---|---|---|
| R40 | Link, speed and duplex are those of the port; a link that drops is an event. | config `port` | check ports; tests/collector/test_collector.py: test_half_duplex_and_speed |
| R41 | CRC errors and drops come from the switch chip where the system does not have them; without them there is "no data", not 0. | collector.uc, config `portq` | tests/collector/test_collector.py: test_crc_of_a_dsa_port_comes_from_the_chip; tests/collector/test_collector.py: test_no_ethtool_no_data_not_zero |
| R42 | The traffic shown is the traffic of the port. | collector.uc | check rate |
| R43 | A port that may be unplugged and a device in standby are not faults. | config `port.expect_up` | tests/collector/test_collector.py: test_device_in_standby_is_one_entry |
| R44 | The router's own start is not logged as faults. | boot.uc | tests/uc/test_boot.uc: start: a port without link too |

## Verdict and report

| | What | Where it is said | Proof |
|---|---|---|---|
| R45 | The analysis says whether it was the ISP or the home, and says so only with evidence. | README | check who; tests/cases/run.py; tests/js/diagnose.test.js |
| R46 | The report and the CSV show every time in the router's zone; each file has its SHA-256. | README | tests/js/export.test.js: summer time is applied per row; tests/js/sha256.test.js |
| R47 | What was caused by the tester's own tests is not counted as a fault. | outage.js, tvtext.js | tests/js/export.test.js: the timeline export says what was only a test; tests/lab/test_lab.py |
| R48 | The viewer can say what was on the screen; found, missed and made-up freezes are counted. | usermark.uc | tests/js/timeline.test.js: the tester against the viewer; manual |

## Tests and changes

| | What | Where it is said | Proof |
|---|---|---|---|
| R49 | Tests that interrupt something say so first and need a yes. | README | tests/uc/test_outage_rpcd.uc: no simulation without a yes |
| R50 | Everything a test or a simulated fault has changed is put back, also when it is killed. | tvfault-run.uc, outage-run.uc | tests/fault/test_fault.py: killed in the middle, started again; tests/outage/test_run.py: test_killed |
| R51 | *Try a change* changes one setting, compares, and takes it back, also after a crash. | README | tests/lab/test_lab.py |
| R52 | Seeing nothing is never a pass of *Try a change*. | lab.uc | tests/uc/test_lab.uc: nothing seen is never a PASS |

## Notifications, second router, data

| | What | Where it is said | Proof |
|---|---|---|---|
| R53 | Notifications go to ntfy, Telegram or a webhook; at most one message per cooldown, the rest in one. | README, config `notify` | tests/uc/test_notify.uc: a long list: as much as fits; manual |
| R54 | Without Internet a message waits and is sent later with the right time. | notify.uc | tests/uc/test_review28_05.uc: no Internet: waits; tests/uc/test_review28_05.uc: the clock set after a restart of the monitor: sent with the right time |
| R55 | The events of a second router come signed and into one timeline; one fault is one entry. | config `peer` | tests/uc/test_round29.uc: seen here first: one entry; manual |
| R56 | On an access point the parts it has no use for are not judged. | config `general.role` | tests/selfcheck/test_selfcheck.py: test_access_point; tests/js/role.test.js |
| R57 | The data is sent to another device over SSH as often as set. | config `push` | manual |
| R58 | The view from outside is off by default. | README, config `outage.witness` | unverified |
| R59 | An account that may only read sees no secrets and can start nothing. | acl.d, settings.js | tests/js/readonly.test.js: settings: read-only account; tests/uc/test_rpcd.uc: secrets: set or not |
| R60 | Addresses are taken out of what is meant to be passed on. | mask.uc | tests/outage/test_netstate.py: test_picture; tests/selfcheck/test_selfcheck.py: test_no_address_in_the_text_to_pass_on |
| R61 | The self-check changes nothing and comes to its end whatever hangs. | selfcheck.uc | tests/selfcheck/test_selfcheck.py: test_in_order_and_nothing_is_changed; tests/selfcheck/test_selfcheck.py: test_a_command_that_never_ends |

## Questions

Said in one place and not clear enough to test:

1. `outage.witness`: is anybody using it? Nothing in `tests/` runs `docs/witness/witness.sh`, only shellcheck reads it.
2. `wan.trace`: "when a loss starts". Is one traceroute per outage enough, or one more while it lasts? Only the reading of its output is tested.
