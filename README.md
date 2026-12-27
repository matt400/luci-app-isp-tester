# luci-app-isp-tester

**English** | [Polski](README.pl.md)

An OpenWrt package with a LuCI web interface that watches your Internet connection, IPTV stream and switch ports, and logs every problem with a timestamp. It is built for intermittent faults – like IPTV freezing at random times – so you have concrete evidence when you contact your ISP.

- **Target:** OpenWrt 24.10 (opkg) and 25.12+ (apk)
- **Stack:** ucode + rpcd + LuCI JS, architecture-independent; optional C helper `isp-tester-tsmon` for IPTV picture quality
- **UI languages:** English, Polish

![Overview: status banner, probable cause and live cards](docs/screenshots/overview.png)

## Features

- **Status at a glance** – green / yellow / red banner and cards for Internet, IPTV and ports.
- **Probable cause** – verdict *ISP*, *router / home network* or *mixed*, with the findings behind it.
- **History (up to 24 h) and timeline** – ping with loss bands, IPTV bitrate with freeze bands, interface errors; click an event to zoom in.
- **IPTV test** – an observation, a quick check and active tests that confirm or rule out the causes of TV freezes ([below](#iptv-test)).
- **Cause of an outage** – when the Internet stops, one sentence says what does not work, since when, where it breaks and what to do ([below](#why-the-internet-is-gone)).
- **⚑ Problem now** – mark the moment the TV freezes; the analysis tells you whether the router saw anything.
- **Report for the ISP** – printable summary (coverage, outages, freezes, verdict, event log), filterable by days and hours; CSV export.
- **Maintenance mode** – flag your own work on the network so it is not counted as an outage. A fault still there when it ends is logged again and counted from then on.
- **Notifications** – ntfy, Telegram or a webhook.

The package does not duplicate what OpenWrt already does: ping comes from collectd, session state from netifd, messages from the system log. Its own measurements are the 1-second IPTV bitrate and the optional picture-quality measurement.

<details>
<summary>Screenshots</summary>

Probable cause:

![Probable cause panel](docs/screenshots/probable-cause.png)

History, last 24 h:

![24 h history](docs/screenshots/history-24h.png)

Zoomed to one hour – periodic IPTV freezes:

![1 h zoom on IPTV freezes](docs/screenshots/history-zoom.png)

Timeline:

![Timeline](docs/screenshots/timeline.png)

</details>

## What it monitors

| Area | Source | Example events |
|------|--------|----------------|
| Internet | collectd Ping plugin | packet loss, high latency/jitter, Internet down |
| WAN session | netifd | PPPoE/DHCP session lost, WAN address changed |
| IPv6 | netifd (`wan6`) + collectd IPv6 ping | IPv6 down, prefix lost/changed, no router advertisement |
| DNS | dnsmasq metrics | DNS failing, upstream server retrying/failing |
| Optical signal (SFP/ONT) | `ethtool -m` | no light, weaker signal, module alarm |
| System log | `logread` | LCP timeouts, DHCP lease lost, driver hang, conntrack full |
| IPTV | bridge per-VLAN counters (1 s) | stream stopped/resumed, decoder switched off |
| IGMP | bridge MDB, querier state, operator queries and the reports going back | membership dropped, no query from the operator, query left unanswered, querier hand-over |
| Picture quality *(optional)* | `isp-tester-tsmon` | MPEG-TS continuity errors (lost packets) |
| Channel names | DVB SDT/PAT or manual | channel named in events and reports |
| Decoders | bridge MAC table, port link, IGMP reports | decoder restarted / switched off / back |
| Ports | the switch / network chip's own counters (`ethtool -S`, driver table below), `/sys/class/net`, kernel link announcements (`ucode-mod-rtnl`) | link down / flapping (to the second), speed change or below the expected speed, half duplex, duplex mismatch (collisions on a full-duplex link), autonegotiation off, CRC and other errors, drops for lack of room in the switch, pause frames, use in % of the link speed (busiest second on links up to 100 Mbit/s), multicast share |
| Cable *(on request)* | `ethtool --cable-test` (`ethtool-full`) | open / shorted pair and the distance to the fault; a port whose chip or driver cannot do it is named as such |
| Router's queues | `tc -s qdisc` of the WAN device (and its SQM `ifb`) | packets the router's own queue dropped |
| Line load at a loss | WAN counters read every second | loss on an idle line (ISP) vs. on a full one (own traffic) |
| TV stream *(optional)* | `isp-tester-tsmon` | MDI (RFC 4445: delay factor, media loss rate), TR 101 290 (PAT / PMT missing, PCR gaps, PCR accuracy – only on a constant-rate stream, "not applicable" on the usual variable-rate IPTV), channel change time (to the first packet and to the first PMT) |
| Router | `/proc` | CPU/RAM overload, conntrack table full |
| ISP's port during an outage | per-VLAN counters of the port, `isp-tester-tsmon` for single frames, bridge, ARP, routes, firewall | nothing arrives although the link is up, for all VLANs or one; data is back after … |
| Address from the ISP | DHCP messages in the system log, netifd | renewal unanswered, not tried in time or refused; WAN restarted, and by whom |
| Devices at home | connection table | the router has Internet, the devices (all, one, Wi-Fi, behind the second router) do not |
| Changes on the router | versions, package list, checksums of settings files | OpenWrt, a package or a settings file changed (the name only, never the content) |
| Path | `mtr` or `traceroute` on loss | hop where the loss starts |
| Bufferbloat | ping vs. WAN load | ping rises only when the link is full |
| Gaps | boot id, `alive.json`, procd watchdog | router restarted, not measured from X to Y |
| Second router *(optional)* | UDP push from another router | its events on the same timeline |

### Port counters per driver

On many switch chips the kernel's interface counters (`/sys/class/net/<port>/statistics`) count only what passes the router's CPU: a driver without `get_stats64` leaves the DSA software counters there, so `rx_crc_errors` stays 0 whatever the cable does, and traffic the chip forwards by itself (multicast TV) is missing. The tester reads the chip's own counters with `ethtool -S` and maps the driver's names; a counter a driver does not have is shown as "no data", never 0. The ports card says where a port's counters come from and what is missing.

| Driver (kernel file) | Examples | `/sys` has the chip's counters | CRC | Pause rx / tx | Drops | Half-duplex symptoms | Bytes |
|---|---|---|---|---|---|---|---|
| mt7530 / mt7531 DSA (`dsa/mt7530.c`) | MT7621, Filogic: ASUS TUF-AX6000, Xiaomi AX3000T | no before 6.16 (24.10 = 6.6, 25.12 = 6.12), yes from 6.16 | `RxCrcErr` | `RxPause` / `TxPause`; from 6.16 only the standard eth-ctrl group (`ethtool-full`) | `TxDrop` (no room), `RxDrop`, `RxCtrlDrop`; `RxIngressDrop`, `RxArlDrop`, `RxFiltering` are rules, not faults | `TxDeferred`, `TxCollision`, `TxLateCollision` | `RxBytes` / `TxBytes` |
| qca8k DSA (`dsa/qca/qca8k-common.c`) | IPQ806x / QCA9563 + QCA8337 | no | `RxFcsErr` | `RxPause` / `TxPause` | `RxOverFlow` | `TxDefer`, `TxCollision`, `TxLateCol`... | `RxGoodByte` / `TxByte` |
| b53 DSA (`dsa/b53/b53_common.c`) | Broadcom BCM53xx, Northstar | no | `RxFCSErrors` | `RxPausePkts` / `TxPausePkts` | `TxDropPkts`, `RxDropPkts` | `TxCollisions`, `TxLateCollision`... | `RxOctets` / `TxOctets` |
| mv88e6xxx DSA (`dsa/mv88e6xxx/chip.c`) | Turris Omnia, Espressobin, WRT3200ACM | no | `in_fcs_error` | `in_pause` / `out_pause` | `in_discards` | `deferred`, `collisions`, `late` | `in_good_octets` / `out_octets` |
| rtl8365mb DSA (`dsa/realtek/rtl8365mb.c`) | RTL8365MB / RTL8367S | yes | `dot3StatsFCSErrors` | `dot3InPauseFrames` / `dot3OutPauseFrames` | `ifOutDiscards`, `etherStatsDropEvents` | `dot3StatsDeferredTransmissions`... | `ifInOctets` / `ifOutOctets` |
| rtl83xx DSA (OpenWrt target realtek, `files-6.6`, `files-6.12`) | RTL838x/839x/930x/931x switches | no on 24.10 (6.6), yes on 25.12 (6.12) | from `/sys`; 24.10: `CRCAlignErrors` | `ethtool -I -a` (`ethtool-full`); 24.10: `.3InPauseFrames` / `.3OutPauseFrames` | `DropEvents`, `ifOutDiscards`... | – | from `/sys` |
| mtk_eth_soc (`ethernet/mediatek/mtk_eth_soc.c`) | the SoC's port towards the ISP (e.g. `eth1`) | yes | `rx_fcs_errors` | `rx_flow_control_packets` / – | `rx_overflow`, `tx_skip` | `tx_collisions` | from `/sys` |
| stmmac, mvneta, mvpp2, bgmac | various | yes | yes | yes | yes | yes | from `/sys` |

With **ethtool-full** (netlink) the kernel's standard statistics (`ethtool -S <dev> --all-groups`, `ethtool -I -a <dev>`) fill what a driver's own names lack; it is needed for pause frames on mt7530 from kernel 6.16 and on rtl83xx (25.12), and for the cable test. Not checked yet (shown as "unknown driver", raw counters only, no events): ar8216/ar8327 (swconfig), qca-nss-dp / qca-ssdk (IPQ807x/IPQ60xx), ipqess / qca8k-ipq4019. One `ethtool -S` per port per interval (*Settings → Ports → Read the chip counters every*, advanced).

## Install

Prebuilt packages are attached to every [release](https://github.com/matt400/luci-app-isp-tester/releases). `isp-tester-tsmon` (picture quality, channel names, IGMP queries, VLAN scan) is optional and built per architecture.

**OpenWrt 24.10 (opkg):**

```sh
opkg update
opkg install https://github.com/matt400/luci-app-isp-tester/releases/latest/download/luci-app-isp-tester.ipk
. /etc/os-release
opkg install https://github.com/matt400/luci-app-isp-tester/releases/latest/download/isp-tester-tsmon_${OPENWRT_ARCH}.ipk   # optional
opkg install https://github.com/matt400/luci-app-isp-tester/releases/latest/download/luci-i18n-isp-tester-pl.ipk          # Polish UI, optional
```

**OpenWrt 25.12+ (apk):**

```sh
apk update
base=https://github.com/matt400/luci-app-isp-tester/releases/latest/download
. /etc/os-release
for p in luci-app-isp-tester isp-tester-tsmon_${OPENWRT_ARCH} luci-i18n-isp-tester-pl; do
  wget -O /tmp/$p.apk $base/$p.apk && apk add --allow-untrusted /tmp/$p.apk
done
```

`--allow-untrusted` is needed because the packages are not signed with an OpenWrt key.

**Upgrading from v0.2.25 – v0.2.32 on OpenWrt 24.10** with *Always feed TV to these ports* set (and `ip-full` installed): the old version can wait for ever while `opkg` stops it. Run this first, or from a second SSH session when `opkg` already hangs:

```sh
kill "$(cat /var/run/iptv-tvport.pid)"
```

The upgrade starts that process again. With `apk` (25.12+) the new package does this by itself; removing one of those versions needs the command on both.

Released `tsmon` architectures: `aarch64_cortex-a53`, `aarch64_cortex-a72`, `aarch64_generic`, `arm_cortex-a7_neon-vfpv4`, `arm_cortex-a9_vfpv3-d16`, `arm_cortex-a15_neon-vfpv4`, `mipsel_24kc`, `mips_24kc`, `x86_64`. For others, build it yourself (see below).

## Configuration

On a new install the overview offers a **setup wizard** (Internet interface → IPTV VLAN → ports to watch); it can be run again from *Settings → General*. The settings have six tabs – *General*, *Internet (WAN)*, *IPTV*, *Ports*, *Notifications*, *Integrations* – and show only what most users need; tick **Show advanced options** for thresholds and special cases. Each of the first tabs has **Restore defaults**. An option that needs a package which is not installed says so, with the install command (`opkg` or `apk`).

### 1. Ping (collectd)

```sh
opkg install luci-app-statistics collectd-mod-ping collectd-mod-unixsock   # 24.10
apk add luci-app-statistics collectd-mod-ping collectd-mod-unixsock        # 25.12+
```

In *Statistics → Setup → Network plugins → Ping* add the ISP gateway and one or two far hosts (e.g. `1.1.1.1`, `8.8.8.8`; for IPv6 e.g. `2606:4700:4700::1111`) and set *Interval for pings* to 1 s: with the default of one ping per reading (30 s) the loss can only be 0 or 100 %. Enable *UnixSock* so the tester gets live values. Loss to the gateway points at the line/access network; loss only to far hosts points deeper into the ISP's network.

### 2. IPTV

*Services → ISP Tester → Settings → IPTV*:

- **IPTV VLAN** (recommended) – for a VLAN bridged to the decoders. The bridge, ISP port and decoder ports are found automatically; the bitrate comes from the bridge's per-VLAN counters.
- **IPTV device** (advanced options) – a device carrying only IPTV: a VLAN subinterface from the ISP (direction *incoming*) or the decoder's port (direction *outgoing*).

Turn the TV on and check that the overview shows a few Mbit/s, then set *stream threshold* below the lowest normal bitrate (default 500 kbit/s).

### 3. Optional

| Setting | What it does |
|---|---|
| *Picture quality*, *Identify channel names* | needs `isp-tester-tsmon` |
| *Watch the operator's IGMP queries* | warns when the ISP stops sending IGMP queries, and when a query gets no report back from the decoders for a channel that plays (needs `tsmon`) |
| *IGMP querier → Who asks* | writes a system hotplug script `/etc/hotplug.d/iface/99-iptv-querier` (kept after removing the package and over sysupgrade). Modes: *Do not manage* (default), *The ISP alone*, *The ISP, the router as a backup*, *Only the router* (drops the ISP's queries). *backup* and *router* need `ip-full` and `kmod-nft-bridge` (the router's own queries, sent from 0.0.0.0, are kept from the ISP so its router does not stop asking). On OpenWrt 24.10 iproute2 (6.11) does not print which querier the bridge elected: who asks is worked out from the queries `isp-tester-tsmon` sees, and is not shown without it. |
| *Always feed TV to these ports* | for several IGMPv2 decoders on one channel where one freezes while another plays (they silence each other's reports, and the switch chip passes those reports in hardware): each chosen port becomes a permanent multicast router port of the IPTV VLAN (`mcast_router 2`, only that VLAN) and gets every channel watched at home – usually some tens of Mbit/s. Shown only with IGMP snooping on in the IPTV VLAN, and in effect only with per-VLAN snooping (*IGMP querier* in the backup or router mode switches it on); the port towards the ISP cannot be chosen. Do not choose a port with a switch without snooping and other devices behind it. Written into `/etc/hotplug.d/iface/98-iptv-tvport` (kept after removing the package and over sysupgrade), set again on ifup and when a chosen port's link comes up (`ip-full`); a port taken off the list gets `mcast_router 1` back. The overview suggests it, with the ports, when a port loses a channel that another port keeps |
| *Keep data on* | folder on a mounted USB stick, so data survives a reboot |
| *Keep measurements for* | 6, 12, 24 or 48 h of measurements in RAM (or the USB folder), whatever the interval |
| *Send data to another device* | periodic `.tar.gz` upload over SSH (dropbear `dbclient`) for a longer history |
| *Router role* | *Main router* (default) or *Access point*, chosen by hand. On an access point Internet (WAN), DNS, the operator's IGMP queries, the querier and *Always feed TV to these ports* are greyed out, because the main router does them – *Enable anyway* unlocks each of them. The role switches nothing off by itself: what was on keeps working |
| *Second router* | an AP behind the main router sends its events over UDP (port 51477, HMAC key) to one shared timeline |
| *Notifications* | ntfy / Telegram / webhook; with `ucode-mod-uclient` secrets stay out of the process list |
| *Decoders* | names for decoder MAC addresses |

### 4. Config-only options

Fine-tuning of the heuristics is not on the settings page; the defaults suit most connections. It still works when set with `uci set isp_tester.<section>.<option>=…; uci commit isp_tester; /etc/init.d/isp_tester restart`:

| Section | Options |
|---|---|
| `general` | `max_samples` (rows, used when `keep_h` is not set), `max_events`, `history` (chart points; not set = one hour), `warn_window`, `err_cooldown`, `drop_warn` |
| `wan` | `device`, `jitter_warn`, `ra_after`, `trace_cooldown`, `bloat_ms`, `bloat_load`, `sfp_device`, `sfp_interval`, `sfp_drop_db`, `sfp_rx_min`, `collectd_socket`, `rrd_dir` |
| `iptv` | `sample_interval`, `idle_after`, `off_after`, `dip_pct`, `svc_kbps`, `q_gap`, `dec_silence` |
| `dns` | `min_queries`, `dump` |

See the comments in `/etc/config/isp_tester` for what each does.

The **VLANs from the ISP** tab lists the VLAN tags the ISP actually sends on a port (needs `tsmon`). Frames without a tag that only keep the link itself (LLDP, STP, loop detection…) are named and listed last: they are not a VLAN. With hardware flow offloading most Internet traffic passes the CPU by and is not counted.

## IPTV test

The **TV** half of the **Tests** tab (on the main router) finds out which of the possible causes of TV freezes is there. It needs `isp-tester-tsmon` and the IPTV VLAN set; the active tests also `kmod-nft-bridge`. Nothing starts by itself, and closing the page stops nothing.

**Check the TV** does the quick check and goes on observing for 24 hours; it sends nothing. Below it is one answer: who is probably to blame, the most important number and what to do. As long as too little is known it says *Not known yet*, never *OK*. A problem seen only by the quick check is named too, with the note that the freezes need not come from it. The rows *ISP*, *Router and cables* and *Decoders* say how many causes are ruled out and unfold into the causes and checks behind it. **How the ISP reacts** runs the full set of the active tests with a channel it proposes itself. The single tests, the table of the observation and the comparison are under *Advanced*.

| Part | What it does | Time |
|---|---|---|
| **Observation** | Sends nothing. Follows every question of the ISP about one channel: whether somebody at home left it just before, whether a decoder answered in time, and whether the channel stopped all the same | 1 h / 24 h / until switched off |
| **Quick check** | Sends nothing. Querier, answers to the general query, the way of the reports from the LAN ports to the ISP, decoders silencing each other, the channel on the ports, port errors, stream quality, load | about 70 s, at most 150 s |
| **Active tests** (A1–A11) | `isp-tester-igmp` asks for and leaves a channel nobody at home watches and measures how the ISP reacts: start time, time limit, cuts in spite of an answer, coming back | full set about 5 min |

Every result is *OK*, *problem*, *undetermined* or *not applicable*; the causes are *confirmed*, *probable*, *ruled out* or *undetermined*, with the numbers. One case never confirms anything.

**Limits**

- A neighbour leaving a channel cannot be simulated from your own line. The active tests show how the ISP reacts to your messages; the case from outside is caught only by the observation.
- It is seen that an answer left the router, not whether it reached the ISP.
- The tests send only IGMPv2 reports and leaves, never queries, with the address 0.0.0.0 (on request that of your own decoder that is on). The limits are in the code: at least 2 s between leaves, at most 80 per run, one full set per 30 min.
- Both "test viewers" share one address. An ISP that counts viewers by address stops the channel without asking – A3, A6 and A11 are *undetermined* then.
- The line carries about 5–12 Mbit/s more during a test. The test channel does not get into your home: an nft rule, which expires by itself, drops it where it enters the bridge. If the port towards the ISP belongs to the router's switch chip, the chip may pass it on past that rule – the page asks for your consent then.
- When a decoder chooses the test channel, the test ends and the decoder goes on watching.

The last 5 results are kept in `/etc/isp-tester/tvtest.json` (they survive a sysupgrade); two can be put side by side, e.g. from before and after an OpenWrt update. The results are in the report too, and *Report for the ISP* is a short version without addresses, MACs and VLANs.

### Simulate a fault

Shows what a certain fault looks like on your TV and whether the tester recognizes it. It works on the channel somebody watches now, so **the picture may really freeze**. Choose what you want to check (the picture stops, it breaks up, a decoder loses the network, the ISP cuts the channel); before the start the page says what to expect on the TV, for how long, and what happens to the Internet. All faults, also two at once or several one after the other (the next one only when the TV is back, at most 5 min), are under *Advanced*.

| Where | Faults |
|---|---|
| From the ISP (real IGMP) | the ISP checks whether anybody watches, once or many times; it switches the channel off; a late answer; one more channel on the line |
| Messages at home | a decoder does not answer; the router passes no reports on; the ISP's questions do not reach the decoders; the router forgets who watches; IGMP snooping off |
| Picture and network | the channel does not reach a port or the second router; lost packets; short gaps; uneven delivery; wrong order or doubled packets; a port too slow |
| Hardware | lost link of a port or of the ISP (the Internet too); port at 100 Mbit/s; overloaded router |

- The result says when the channel stopped and came back, and whether the tester recognized it: *recognized it*, *was wrong*, *noticed nothing* or *visible only on the TV*. What happens behind the port towards the ISP on its way to the TV often is not. It also asks whether the picture froze.
- It is marked on the timeline and counts nowhere: not in the statistics, the conclusion, the notifications nor the report. The observation has a gap there. A second router notes on its own timeline what it saw; there it is not marked.
- At most 60 s per fault (up to 6 min for those about messages), the limits for leaves as above. Everything is put back at the end, after *Stop*, after an error and when the monitor ends; a separate process does it when the monitor was killed. Nothing is written to the settings, so a restart puts it back too.
- Traffic the switch chip forwards by itself cannot be disturbed by rules. The page then says that the fault *did not happen*.
- Uneven delivery and wrong order need `tc-tiny` and `kmod-netem`, the 100 Mbit/s port `ethtool`. They are not installed along; without them these faults are greyed out.
- It cannot simulate: a neighbour leaving the channel, a fault in the ISP's network, real CRC errors on a cable, a decoder that hangs.

![IPTV test](docs/screenshots/iptv-test.png)

## Why the Internet is gone

![Cause of an outage](docs/screenshots/outage-cause.png)

The card is at the top of **Tests → Internet**; while something is wrong it is under the banner of the overview, too. It follows the connection layer by layer: cable, port, VLAN, gateway, address (DHCP / PPPoE), route, the ISP's network, firewall, passing on (offloading), DNS, home network, device. Each one *works*, *does not work* or has *no data*; touch it to see the evidence. A table of rules (`lib/wancause.uc`) turns this into one cause:

- **confirmed** – direct evidence, or the same thing three times; **probable**; **undetermined** – the card then says what is missing and how to get it. Signs that fit no rule are called an unknown combination, not forced into one.
- An outage can have **phases** with a cause each, e.g. first the whole line is silent, then TV is back and only the Internet session is missing.
- A link that is up proves nothing about the ISP: a port of the router that hangs looks the same. Without evidence neither side is blamed. Single frames that arrive during the silence show that the port was receiving (needs `isp-tester-tsmon`).
- Afterwards it says how long it took and what brought the Internet back. The last 50 outages and 50 changes on the router are kept, with patterns (same hour, steady distance, after a DHCP renewal…) and a comparison *before and after* a change. Those are hints, not proof.
- **I have no Internet** – the router takes a snapshot (addresses, MACs and VLANs masked) and checks itself, while the page tries from your device to reach 1.1.1.1, 8.8.8.8 and openwrt.org. When the browser may not do that, it shows two commands to type.

Unless *Repair by itself* is on, the router only looks; it sends a few pings and one traceroute once something is wrong. Switch it off in Settings → Internet (WAN) → *Find the cause of an outage*. It does not run on an access point.

### Seen from outside

From inside a silent line always looks the same. From outside you can see how far the way still works:

| During the silence | Where |
|---|---|
| the gateway answers, the router does not | between the ISP's gateway and your home |
| the gateway is silent, the hop before it answers | the gateway or close to it |
| not even the way into the ISP's network answers | a wider outage of the ISP |
| the router answers | the line works, look at home |

A gateway that never answers from outside proves nothing, and behind CGNAT the router cannot be reached at all. The result is a segment, not the kind of fault: only the ISP's log can tell a loss of power from a configuration.

- **Check from your phone over LTE** – a button during an outage, with the addresses to try and a field for the result. It uses [globalping.io](https://globalping.io); that service learns the addresses you type in. It has no scheduled measurements, so it cannot watch the line by itself.
- **Witness from outside** (off by default) – a script of your own on a machine somewhere else, once a minute ([docs/witness](docs/witness/)). **That machine, and whoever runs it, learns your public address.** Its answers are fetched after the outage.

### Tests that decide

**Tests → Internet** says of each what it interrupts, why it is not possible right now, and what came out last. The test with a computer appears in a complete silence only.

![Tests, Internet](docs/screenshots/tests-internet.png)

| Test | What it tells | What it interrupts |
|---|---|---|
| **Simulate an outage** | does the tester notice, and name the right cause? Either nothing is let in from the Internet, or the ISP's port is switched off | the Internet, or Internet **and TV**; it ends once a cause was named, after 3 min at most |
| **Test the port** | the router sends frames to itself through the ISP's port: back = the port works, the fault is beyond it | Internet **and TV** for about 15 s |
| **Test with a computer** | the ISP's cable in a computer: it works there = most likely the router. A step-by-step guide; the ISP may refuse an unknown device | all, while the cable is out |
| **Test the offloading** | a long connection from the second router with and without offloading, twice | nothing; up to 10 min some traffic may be slower. Needs a [second router](#3-optional) that reports |

A simulated outage is marked on the timeline and counts nowhere: not in the statistics, the history, the notifications nor the report, and nothing is repaired. It is taken back like a simulated TV fault; the rule in the firewall runs out by itself on top of that. With offloading in hardware, connections that were open before may go on. A second router notes on its own timeline what it saw.

> **The port test does not work on every router.** On an ASUS TUF-AX6000 the frames do not come back even on a good line. It is in the `isp-tester-tsmon` package and touches only ports with a MaxLinear GPY21x chip; every other one is left alone and reported as *cannot do it*. Not every port gives its frames back, so try it once while the line works: only then does a later "did not come back" mean anything. When they do not come back then either, the test is no longer offered until OpenWrt is updated. When the port does not take the test mode, the page says so and nothing was interrupted.

### Repair by itself

Off by default: Settings → Internet (WAN) → *Repair by itself*. After 2 min without Internet the router tries one step after another and waits up to a minute each time to see whether it helped: 1. ask for the gateway again (ARP), 2. renew the address, 3. put back a missing VLAN, route or firewall, 4. restart the WAN interface, 5. only in a complete silence: switch the ISP's port off and on (**interrupts TV**, at most 6 times a day). In a complete silence the port is tested first, if that test is known to work here. One round in 10 min, none during maintenance; the settings of the router are not changed.

- What helped is on the card and in the history. A reset of the port also resets the ISP's side of the cable, so it does not prove whose fault it was.
- A script of your own with `wan-watchdog` in its name in `/etc/crontabs/root` restarts the WAN too. The two would get in each other's way, so the repair does nothing until that line is removed; the card says so.

## How the probable cause is decided

The analysis looks at what happened at the same time (within 30 s). A few examples:

| Observation | Points to |
|---|---|
| Loss already at the ISP gateway, session drops | ISP |
| Internet down with WAN link up | the side of its [cause](#why-the-internet-is-gone); nobody when that is undetermined |
| Optical power fell / no light | ISP line (fibre, connector) |
| Lost packets in the incoming IPTV stream, freeze while still subscribed | ISP multicast |
| IPTV freezes at a regular interval (~125 s / ~260 s) | IGMP timeout – router configuration |
| Freeze after the ISP got no IGMP report for the channel in time | router or decoder (the answer did not reach the ISP) |
| Freeze together with a LAN port drop or errors | cable / switch at home |
| Problems during CPU/RAM/conntrack overload | router |
| Freeze during a decoder restart or switch-off | not counted against the ISP |

Repeated findings count up to 5×. The verdict is *ISP* or *home* when one side has at least twice the weight of the other, otherwise *mixed*. It is a hint, not proof – the timeline is the evidence for the ISP.

## Data storage

| Path | Content |
|------|---------|
| `/var/run/isp-tester/state.json` | current state + last hour of 10 s samples (RAM) |
| `/tmp/isp-tester/history.json` | 24 h of 1-minute aggregates |
| `/tmp/isp-tester/events.json` | timeline (ring buffer, default 1000 entries) |
| `/tmp/isp-tester/samples.csv` | one row per interval (*Keep measurements for*, default 24 h); when full it becomes `samples.prev.csv` and a new one starts – the export joins the two |
| `/tmp/isp-tester/channels.json` | learned channel names |
| `/var/run/isp-tester/snaps/` | the last 5 snapshots of an outage, masked |
| `/etc/isp-tester/outages.json` | the last 50 outages and changes (flash, kept over a sysupgrade) |

Everything measured is in RAM by default – flash is written only when you save the settings, close a suggestion, end an IPTV test or start *Working on the network* (so that it lasts over a reboot), and at an outage or a change on the router (at most 20 times a day). Download the CSVs before rebooting, or set *Keep data on* to a USB folder.

## Command line

```sh
/etc/init.d/isp_tester restart
logread -e isp-tester
ubus call luci.isp_tester status
ubus call luci.isp_tester events '{"limit":20}'
```

## Development

### Build

In the OpenWrt SDK:

```sh
git clone https://github.com/matt400/luci-app-isp-tester package/luci-app-isp-tester
./scripts/feeds update -a && ./scripts/feeds install -a
make package/luci-app-isp-tester/compile V=s
cp -r package/luci-app-isp-tester/tsmon package/isp-tester-tsmon
make package/isp-tester-tsmon/compile V=s
```

Packages end up in `bin/packages/*/base/`. A release is made by pushing a tag like `v0.2.0` – GitHub Actions builds `.ipk`, `.apk` and `tsmon` for each architecture.

### Quick test (copy files)

```sh
ROUTER=root@192.168.1.1
ssh $ROUTER 'opkg update && opkg install ucode-mod-fs ucode-mod-uloop ucode-mod-uci ucode-mod-ubus ucode-mod-socket ucode-mod-digest ucode-mod-rtnl rpcd-mod-ucode ip-bridge'
scp -O -r root/* $ROUTER:/
scp -O -r htdocs/luci-static/resources/* $ROUTER:/www/luci-static/resources/
ssh $ROUTER 'chmod +x /etc/init.d/isp_tester && sh /etc/uci-defaults/80_luci-isp-tester'
```

This overwrites `/etc/config/isp_tester` and installs no translations.

### Off-device

The collector runs on any Linux with ucode against fake data (`ISP_TESTER_RUNDIR`, `ISP_TESTER_SYSNET`, `ISP_TESTER_CONFIG`, `ISP_TESTER_VARDIR`, `ISP_TESTER_PROC`, …):

```sh
ISP_TESTER_RUNDIR=/tmp/t/run ISP_TESTER_SYSNET=/tmp/t/sys \
ISP_TESTER_CONFIG=/tmp/t/cfg.json ISP_TESTER_VARDIR=/tmp/t/var \
ISP_TESTER_ROUTE=/tmp/t/route ucode root/usr/share/isp-tester/collector.uc
```

`isp-tester-tsmon -r capture.pcap` analyses a `tcpdump -w` capture and prints JSON.

### Lint and tests

CI runs `.github/workflows/test.yml` on every push and PR. Locally (needs ucode, shellcheck, gcc, python3, node):

```sh
npm install --no-save eslint@9 @eslint/js@9 globals
sh tests/run.sh          # or: sh tests/run.sh lint | test
```

A bug found on the router is best added as a test first (capture, log line, event list), then fixed.

## License

Apache-2.0
