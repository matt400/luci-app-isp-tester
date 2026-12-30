# luci-app-isp-tester

**English** | [Polski](README.pl.md)

An OpenWrt package with a LuCI page that watches your Internet connection, IPTV and switch ports, and logs every fault with a timestamp. Made for faults that come and go, like IPTV freezing at random times, so you have evidence for your ISP.

Works on OpenWrt 24.10 and 25.12+.

![Overview](docs/screenshots/overview.png)

## Features

- **Status and probable cause** – is it the ISP, or your router / home network?
- **History and timeline** – ping, IPTV bitrate, port errors, outages.
- **Outage cause** – what does not work, since when and what to do.
- **Tests** – look for the cause of TV freezes and outages, or simulate a fault.
- **Try a change** – changes one setting (IGMP snooping, querier, multicast flooding, offloading, SQM) while the TV plays, for a few minutes or a whole day, compares and puts it back. Also answers whether IGMP snooping should be on in your setup.
- **Report for the ISP** – printable, plus CSV export, each file with its SHA-256.
- **Where packets are lost** – saves the packet headers around a freeze (PCAP, addresses hidden, off by default) and can measure before the router, through a switch with port mirroring.
- **Self-check** – one button tells whether the tester itself works, measures and judges rightly on your router.
- **Notifications** – ntfy, Telegram or a webhook.

<details>
<summary>More screenshots</summary>

![Probable cause](docs/screenshots/probable-cause.png)
![IPTV test](docs/screenshots/iptv-test.png)
![Outage cause](docs/screenshots/outage-cause.png)
![Timeline](docs/screenshots/timeline.png)

</details>

## Install

**OpenWrt 24.10:**

```sh
base=https://github.com/matt400/luci-app-isp-tester/releases/latest/download
. /etc/os-release
opkg update
opkg install luci-app-statistics collectd-mod-ping collectd-mod-unixsock
cd /tmp && wget -O SHA256SUMS $base/SHA256SUMS
# the last two are optional: IPTV picture quality and the Polish UI
for p in luci-app-isp-tester isp-tester-tsmon_${OPENWRT_ARCH} luci-i18n-isp-tester-pl; do
  wget -O $p.ipk $base/$p.ipk && grep " $p.ipk\$" SHA256SUMS | sha256sum -c && opkg install ./$p.ipk
done
```

**OpenWrt 25.12+** (the packages are not signed with an OpenWrt key, hence `--allow-untrusted`):

```sh
base=https://github.com/matt400/luci-app-isp-tester/releases/latest/download
. /etc/os-release
apk update
apk add luci-app-statistics collectd-mod-ping collectd-mod-unixsock
cd /tmp && wget -O SHA256SUMS $base/SHA256SUMS
# the last two are optional: IPTV picture quality and the Polish UI
for p in luci-app-isp-tester isp-tester-tsmon_${OPENWRT_ARCH} luci-i18n-isp-tester-pl; do
  wget -O $p.apk $base/$p.apk && grep " $p.apk\$" SHA256SUMS | sha256sum -c && apk add --allow-untrusted ./$p.apk
done
```

`SHA256SUMS` catches a broken or cut download. It does not protect you if the GitHub account is taken over: the sums come from the same place.

`isp-tester-tsmon` adds picture quality, channel names and the TV tests. If your architecture is not in the [release](https://github.com/matt400/luci-app-isp-tester/releases), [build it](#build).

<details>
<summary>Upgrading from v0.2.25 – v0.2.32: opkg may hang</summary>

This happens on 24.10 with *Always feed TV to these ports* set and `ip-full` installed. Run this before the upgrade, or from a second SSH session if it already hangs:

```sh
kill "$(cat /var/run/iptv-tvport.pid)"
```

Removing one of these versions needs it too, also on 25.12+.

</details>

## Setup

1. **Ping:** in *Statistics → Setup → Network plugins → Ping* add your ISP's gateway and `1.1.1.1`, and set the interval to 1 s. Enable *UnixSock*.
2. **Wizard:** open *Services → ISP Tester* and choose the Internet interface, the IPTV VLAN and the ports.
3. **Check:** turn the TV on. The overview should show a few Mbit/s of IPTV.

The other settings are optional and described on the page. On a second router set *Router role* to *Access point*.

## Good to know

- **A reboot clears the measurements**, because they are kept in RAM. Download the CSV first, or set *Keep data on* to a USB stick.
- **Some tests and simulations interrupt the Internet or TV.** The page says so before the start.
- ***Repair by itself*** (off by default) may restart the WAN and, in a complete silence, the ISP's port, which interrupts TV too.
- ***IGMP querier*** and ***Always feed TV to these ports*** write scripts to `/etc/hotplug.d/iface/` (`99-iptv-querier`, `98-iptv-tvport`). They stay after the package is removed.
- **[Witness from outside](docs/witness/)** (off by default): the machine it runs on, and whoever runs it, learns your public address.
- **The probable cause is a hint, not proof.** Show your ISP the timeline.

Logs: `logread -e isp-tester`. All options: comments in `/etc/config/isp_tester`.

## Build

In the OpenWrt SDK:

```sh
git clone https://github.com/matt400/luci-app-isp-tester package/luci-app-isp-tester
cp -r package/luci-app-isp-tester/tsmon package/isp-tester-tsmon
./scripts/feeds update -a && ./scripts/feeds install -a
make package/luci-app-isp-tester/compile V=s
make package/isp-tester-tsmon/compile V=s
```

Tests: `sh tests/run.sh` (needs ucode, shellcheck, gcc, python3, node).

## License

Apache-2.0
