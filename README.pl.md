# luci-app-isp-tester

[English](README.md) | **Polski**

Pakiet OpenWrt ze stroną w LuCI, który pilnuje Internetu, IPTV i portów switcha, a każdą usterkę zapisuje z dokładnym czasem. Powstał dla usterek, które pojawiają się i znikają, np. IPTV zacinającej się w losowych momentach, żeby mieć dowody dla operatora.

Działa na OpenWrt 24.10 i 25.12+.

![Przegląd](docs/screenshots/overview.png)

## Funkcje

- **Stan i prawdopodobna przyczyna** – operator czy router / sieć domowa?
- **Historia i oś czasu** – ping, bitrate IPTV, błędy portów, awarie.
- **Przyczyna zaniku** – co nie działa, od kiedy i co zrobić.
- **Testy** – szukają przyczyny zacięć TV i zaników, potrafią też zasymulować usterkę.
- **Wypróbuj zmianę** – zmienia jedno ustawienie (IGMP snooping, querier, rozsyłanie multicastu, offloading, SQM) gdy gra TV, na kilka minut albo na dobę, porównuje i cofa. Odpowiada też, czy w Twoim układzie IGMP snooping ma być włączony.
- **Raport dla operatora** – do druku, a także eksport CSV, każdy plik z sumą SHA-256.
- **Gdzie giną pakiety** – zapisuje nagłówki pakietów z chwili zacięcia (PCAP, ukryte adresy, domyślnie wyłączone) i potrafi mierzyć przed routerem, przez switch z port mirroringiem.
- **Samodiagnoza** – jeden przycisk mówi, czy sam tester na Twoim routerze działa, mierzy i ocenia prawidłowo.
- **Powiadomienia** – ntfy, Telegram albo webhook.

<details>
<summary>Więcej zrzutów ekranu</summary>

![Prawdopodobna przyczyna](docs/screenshots/probable-cause.png)
![Test IPTV](docs/screenshots/iptv-test.png)
![Przyczyna zaniku](docs/screenshots/outage-cause.png)
![Oś czasu](docs/screenshots/timeline.png)

</details>

## Instalacja

**OpenWrt 24.10:**

```sh
base=https://github.com/matt400/luci-app-isp-tester/releases/latest/download
. /etc/os-release
opkg update
opkg install luci-app-statistics collectd-mod-ping collectd-mod-unixsock
cd /tmp && wget -O SHA256SUMS $base/SHA256SUMS
# dwa ostatnie są opcjonalne: jakość obrazu IPTV i polski interfejs
for p in luci-app-isp-tester isp-tester-tsmon_${OPENWRT_ARCH} luci-i18n-isp-tester-pl; do
  wget -O $p.ipk $base/$p.ipk && grep " $p.ipk\$" SHA256SUMS | sha256sum -c && opkg install ./$p.ipk
done
```

**OpenWrt 25.12+** (pakiety nie są podpisane kluczem OpenWrt, stąd `--allow-untrusted`):

```sh
base=https://github.com/matt400/luci-app-isp-tester/releases/latest/download
. /etc/os-release
apk update
apk add luci-app-statistics collectd-mod-ping collectd-mod-unixsock
cd /tmp && wget -O SHA256SUMS $base/SHA256SUMS
# dwa ostatnie są opcjonalne: jakość obrazu IPTV i polski interfejs
for p in luci-app-isp-tester isp-tester-tsmon_${OPENWRT_ARCH} luci-i18n-isp-tester-pl; do
  wget -O $p.apk $base/$p.apk && grep " $p.apk\$" SHA256SUMS | sha256sum -c && apk add --allow-untrusted ./$p.apk
done
```

`SHA256SUMS` wykrywa uszkodzone lub ucięte pobranie. Nie chroni przed przejęciem konta na GitHubie: sumy pochodzą z tego samego miejsca.

`isp-tester-tsmon` dodaje jakość obrazu, nazwy kanałów i testy TV. Jeśli Twojej architektury nie ma w [wydaniu](https://github.com/matt400/luci-app-isp-tester/releases), [zbuduj go](#budowanie).

<details>
<summary>Aktualizacja z v0.2.25 – v0.2.32: opkg może się zawiesić</summary>

Dotyczy 24.10 z ustawionym *Zawsze podawaj TV na te porty* i zainstalowanym `ip-full`. Wykonaj to przed aktualizacją, a jeśli już wisi, z drugiej sesji SSH:

```sh
kill "$(cat /var/run/iptv-tvport.pid)"
```

Przy usuwaniu jednej z tych wersji też jest to potrzebne, także na 25.12+.

</details>

## Konfiguracja

1. **Ping:** w *Statystyki → Konfiguracja → Wtyczki sieciowe → Ping* dodaj bramę operatora i `1.1.1.1`, a odstęp ustaw na 1 s. Włącz *UnixSock*.
2. **Kreator:** otwórz *Usługi → ISP Tester* i wybierz interfejs Internetu, VLAN IPTV i porty.
3. **Sprawdzenie:** włącz telewizor. Przegląd powinien pokazać kilka Mbit/s IPTV.

Pozostałe ustawienia są opcjonalne i opisane na stronie. Na drugim routerze ustaw *Rola routera* na *Access point*.

## Warto wiedzieć

- **Restart routera kasuje pomiary**, bo są w RAM. Najpierw pobierz CSV albo ustaw *Zapisuj dane w* na pendrive.
- **Część testów i symulacji przerywa Internet lub TV.** Strona uprzedza o tym przed startem.
- ***Naprawiaj samodzielnie*** (domyślnie wyłączone) może zrestartować WAN, a przy zupełnej ciszy także port operatora, co przerywa też TV.
- ***Querier IGMP*** i ***Zawsze podawaj TV na te porty*** zapisują skrypty w `/etc/hotplug.d/iface/` (`99-iptv-querier`, `98-iptv-tvport`). Zostają one po usunięciu pakietu.
- **[Świadek z zewnątrz](docs/witness/)** (domyślnie wyłączony): komputer, na którym działa, i każdy, kto nim zarządza, pozna Twój publiczny adres.
- **Prawdopodobna przyczyna to wskazówka, nie dowód.** Operatorowi pokaż oś czasu.

Logi: `logread -e isp-tester`. Wszystkie opcje: komentarze w `/etc/config/isp_tester`.

## Budowanie

W OpenWrt SDK:

```sh
git clone https://github.com/matt400/luci-app-isp-tester package/luci-app-isp-tester
cp -r package/luci-app-isp-tester/tsmon package/isp-tester-tsmon
./scripts/feeds update -a && ./scripts/feeds install -a
make package/luci-app-isp-tester/compile V=s
make package/isp-tester-tsmon/compile V=s
```

Testy: `sh tests/run.sh` (wymaga ucode, shellcheck, gcc, python3, node).

## Licencja

Apache-2.0
