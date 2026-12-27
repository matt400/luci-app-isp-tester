# luci-app-isp-tester

[English](README.md) | **Polski**

Pakiet OpenWrt z interfejsem LuCI, który pilnuje łącza internetowego, strumienia IPTV i portów switcha, i zapisuje każdy problem ze znacznikiem czasu. Powstał z myślą o usterkach sporadycznych – np. IPTV zawieszającej się w losowych momentach – żeby przy rozmowie z operatorem mieć konkretne dowody.

- **Wersje OpenWrt:** 24.10 (opkg) oraz 25.12+ (apk)
- **Technologia:** ucode + rpcd + LuCI JS, niezależny od architektury; opcjonalny pomocnik w C `isp-tester-tsmon` do pomiaru jakości obrazu IPTV
- **Języki interfejsu:** angielski, polski

![Przegląd: baner stanu, prawdopodobna przyczyna i karty na żywo](docs/screenshots/overview.png)

## Funkcje

- **Stan na pierwszy rzut oka** – zielony / żółty / czerwony baner oraz karty Internet, IPTV i porty.
- **Prawdopodobna przyczyna** – werdykt *operator*, *router / sieć domowa* albo *mieszane*, wraz z ustaleniami.
- **Historia (do 24 h) i oś czasu** – ping z pasmami strat, bitrate IPTV z pasmami zacięć, błędy interfejsów; kliknięcie zdarzenia przybliża wykresy.
- **Test IPTV** – obserwacja, szybkie sprawdzenie i testy aktywne, które potwierdzają albo wykluczają przyczyny zacięć TV ([niżej](#test-iptv)).
- **Przyczyna zaniku** – gdy Internet przestaje działać, jedno zdanie mówi, co nie działa, od kiedy, gdzie się urywa i co zrobić ([niżej](#dlaczego-nie-ma-internetu)).
- **⚑ Problem teraz** – zaznacz moment, gdy obraz się zawiesza; analiza powie, czy router coś wtedy zmierzył.
- **Raport dla operatora** – podsumowanie do druku (pokrycie pomiarem, awarie, zacięcia, werdykt, dziennik zdarzeń) z wyborem dni i godzin; eksport CSV.
- **Pracuję przy sieci** – oznacz własne prace, żeby nie zostały policzone jako awaria. Usterka, która trwa po ich zakończeniu, jest zapisywana ponownie i liczona od tej chwili.
- **Powiadomienia** – ntfy, Telegram albo webhook.

Pakiet nie dubluje tego, co OpenWrt już robi: ping pochodzi z collectd, stan sesji z netifd, komunikaty z logu systemowego. Własne pomiary to tylko bitrate IPTV co 1 s oraz opcjonalny pomiar jakości obrazu.

<details>
<summary>Zrzuty ekranu</summary>

Prawdopodobna przyczyna:

![Panel prawdopodobnej przyczyny](docs/screenshots/probable-cause.png)

Historia z ostatnich 24 h:

![Historia 24 h](docs/screenshots/history-24h.png)

Przybliżenie do godziny – okresowe zacięcia IPTV:

![Przybliżenie 1 h na zacięcia IPTV](docs/screenshots/history-zoom.png)

Oś czasu:

![Oś czasu](docs/screenshots/timeline.png)

</details>

## Co monitoruje

| Obszar | Źródło | Przykładowe zdarzenia |
|--------|--------|-----------------------|
| Internet | wtyczka Ping w collectd | straty pakietów, duże opóźnienie/jitter, brak Internetu |
| Sesja WAN | netifd | zerwana sesja PPPoE/DHCP, zmiana adresu WAN |
| IPv6 | netifd (`wan6`) + ping IPv6 z collectd | IPv6 nie działa, utrata/zmiana prefiksu, brak router advertisement |
| DNS | statystyki dnsmasq | DNS nie odpowiada, serwer nadrzędny ponawia/zawodzi |
| Sygnał optyczny (SFP/ONT) | `ethtool -m` | brak światła, słabszy sygnał, alarm modułu |
| Log systemowy | `logread` | timeouty LCP, utrata dzierżawy DHCP, zawieszony sterownik, pełna tablica conntrack |
| IPTV | liczniki VLAN mostka (co 1 s) | strumień zatrzymany/wznowiony, dekoder wyłączony |
| IGMP | MDB mostka, stan queriera, zapytania operatora i raporty wracające do niego | utrata członkostwa, brak zapytań od operatora, zapytanie bez odpowiedzi, zmiana queriera |
| Jakość obrazu *(opcja)* | `isp-tester-tsmon` | błędy ciągłości MPEG-TS (zgubione pakiety) |
| Nazwy kanałów | DVB SDT/PAT lub ręcznie | nazwa kanału w zdarzeniach i raportach |
| Dekodery | tablica MAC mostka, link portu, raporty IGMP | dekoder zrestartowany / wyłączony / wrócił |
| Porty | własne liczniki układu przełącznika / karty sieciowej (`ethtool -S`, tabela sterowników niżej), `/sys/class/net`, komunikaty jądra o łączu (`ucode-mod-rtnl`) | utrata / miganie linku (co do sekundy), zmiana prędkości lub prędkość niższa niż oczekiwana, half duplex, niedopasowanie duplexu (kolizje na łączu full duplex), wyłączona autonegocjacja, błędy CRC i inne, odrzucenia z braku miejsca w przełączniku, ramki pause, wykorzystanie w % prędkości łącza (najbardziej obciążona sekunda na łączach do 100 Mbit/s), udział multicastu |
| Kabel *(na żądanie)* | `ethtool --cable-test` (`ethtool-full`) | przerwana / zwarta para i odległość do usterki; gdy układ lub sterownik portu tego nie potrafi, panel to mówi |
| Kolejki routera | `tc -s qdisc` urządzenia WAN (i jego `ifb` z SQM) | pakiety odrzucone przez własną kolejkę routera |
| Obciążenie łącza przy stratach | liczniki WAN czytane co sekundę | strata przy pustym łączu (operator) vs. przy pełnym (własny ruch) |
| Strumień TV *(opcja)* | `isp-tester-tsmon` | MDI (RFC 4445: delay factor, media loss rate), TR 101 290 (brak PAT / PMT, przerwy PCR, dokładność PCR – tylko na strumieniu o stałej przepływności, „nie dotyczy” na zwykłym IPTV o zmiennej), czas zmiany kanału (do pierwszego pakietu i do pierwszej PMT) |
| Router | `/proc` | przeciążenie CPU/RAM, pełna tablica conntrack |
| Port operatora podczas zaniku | liczniki portu dla każdego VLAN-u, `isp-tester-tsmon` dla pojedynczych ramek, most, ARP, trasy, zapora | nic nie przychodzi, choć łącze jest: we wszystkich VLAN-ach lub w jednym; dane wróciły po … |
| Adres od operatora | komunikaty DHCP w logu systemowym, netifd | odnowienie bez odpowiedzi, bez próby na czas albo odrzucone; restart WAN i kto go zrobił |
| Urządzenia w domu | tablica połączeń | router ma Internet, a urządzenia (wszystkie, jedno, Wi-Fi, za drugim routerem) nie |
| Zmiany na routerze | wersje, lista pakietów, sumy kontrolne plików ustawień | zmienił się OpenWrt, pakiet lub plik ustawień (tylko nazwa, nigdy treść) |
| Trasa | `mtr` lub `traceroute` przy stratach | skok, od którego zaczynają się straty |
| Bufferbloat | ping vs. obciążenie WAN | ping rośnie tylko przy pełnym łączu |
| Luki | boot id, `alive.json`, watchdog procd | restart routera, brak pomiaru od X do Y |
| Drugi router *(opcja)* | zdarzenia przez UDP z innego routera | jego zdarzenia na tej samej osi czasu |

### Liczniki portów według sterownika

W wielu układach przełączników liczniki interfejsów w jądrze (`/sys/class/net/<port>/statistics`) liczą tylko to, co przechodzi przez procesor routera: sterownik bez `get_stats64` zostawia tam programowe liczniki DSA, więc `rx_crc_errors` stoi na 0 bez względu na kabel, a ruchu przełączanego sprzętowo (multicast TV) w nich brak. Tester czyta własne liczniki układu przez `ethtool -S` i tłumaczy nazwy sterownika; licznik, którego sterownik nie ma, jest pokazany jako „brak danych”, nigdy 0. Karta portów mówi, skąd pochodzą liczniki portu i czego brakuje.

| Sterownik (plik jądra) | Przykłady | `/sys` ma liczniki układu | CRC | Pause rx / tx | Odrzucenia | Objawy half duplex | Bajty |
|---|---|---|---|---|---|---|---|
| mt7530 / mt7531 DSA (`dsa/mt7530.c`) | MT7621, Filogic: ASUS TUF-AX6000, Xiaomi AX3000T | nie przed 6.16 (24.10 = 6.6, 25.12 = 6.12), tak od 6.16 | `RxCrcErr` | `RxPause` / `TxPause`; od 6.16 tylko standardowa grupa eth-ctrl (`ethtool-full`) | `TxDrop` (brak miejsca), `RxDrop`, `RxCtrlDrop`; `RxIngressDrop`, `RxArlDrop`, `RxFiltering` to reguły, nie usterki | `TxDeferred`, `TxCollision`, `TxLateCollision` | `RxBytes` / `TxBytes` |
| qca8k DSA (`dsa/qca/qca8k-common.c`) | IPQ806x / QCA9563 + QCA8337 | nie | `RxFcsErr` | `RxPause` / `TxPause` | `RxOverFlow` | `TxDefer`, `TxCollision`, `TxLateCol`... | `RxGoodByte` / `TxByte` |
| b53 DSA (`dsa/b53/b53_common.c`) | Broadcom BCM53xx, Northstar | nie | `RxFCSErrors` | `RxPausePkts` / `TxPausePkts` | `TxDropPkts`, `RxDropPkts` | `TxCollisions`, `TxLateCollision`... | `RxOctets` / `TxOctets` |
| mv88e6xxx DSA (`dsa/mv88e6xxx/chip.c`) | Turris Omnia, Espressobin, WRT3200ACM | nie | `in_fcs_error` | `in_pause` / `out_pause` | `in_discards` | `deferred`, `collisions`, `late` | `in_good_octets` / `out_octets` |
| rtl8365mb DSA (`dsa/realtek/rtl8365mb.c`) | RTL8365MB / RTL8367S | tak | `dot3StatsFCSErrors` | `dot3InPauseFrames` / `dot3OutPauseFrames` | `ifOutDiscards`, `etherStatsDropEvents` | `dot3StatsDeferredTransmissions`... | `ifInOctets` / `ifOutOctets` |
| rtl83xx DSA (target OpenWrt realtek, `files-6.6`, `files-6.12`) | przełączniki RTL838x/839x/930x/931x | nie na 24.10 (6.6), tak na 25.12 (6.12) | z `/sys`; 24.10: `CRCAlignErrors` | `ethtool -I -a` (`ethtool-full`); 24.10: `.3InPauseFrames` / `.3OutPauseFrames` | `DropEvents`, `ifOutDiscards`... | – | z `/sys` |
| mtk_eth_soc (`ethernet/mediatek/mtk_eth_soc.c`) | port SoC w stronę operatora (np. `eth1`) | tak | `rx_fcs_errors` | `rx_flow_control_packets` / – | `rx_overflow`, `tx_skip` | `tx_collisions` | z `/sys` |
| stmmac, mvneta, mvpp2, bgmac | różne | tak | tak | tak | tak | tak | z `/sys` |

Z **ethtool-full** (netlink) standardowe statystyki jądra (`ethtool -S <dev> --all-groups`, `ethtool -I -a <dev>`) uzupełniają to, czego brakuje w nazwach sterownika; jest potrzebny do ramek pause na mt7530 od jądra 6.16 i na rtl83xx (25.12) oraz do testu kabla. Jeszcze niesprawdzone (pokazywane jako „nieznany sterownik”, tylko surowe liczniki, bez zdarzeń): ar8216/ar8327 (swconfig), qca-nss-dp / qca-ssdk (IPQ807x/IPQ60xx), ipqess / qca8k-ipq4019. Jedno `ethtool -S` na port na interwał (*Ustawienia → Porty → Czytaj liczniki układu co*, opcje zaawansowane).

## Instalacja

Gotowe pakiety są dołączone do każdego [wydania](https://github.com/matt400/luci-app-isp-tester/releases). `isp-tester-tsmon` (jakość obrazu, nazwy kanałów, zapytania IGMP, skan VLAN) jest opcjonalny i budowany osobno dla każdej architektury.

**OpenWrt 24.10 (opkg):**

```sh
opkg update
opkg install https://github.com/matt400/luci-app-isp-tester/releases/latest/download/luci-app-isp-tester.ipk
. /etc/os-release
opkg install https://github.com/matt400/luci-app-isp-tester/releases/latest/download/isp-tester-tsmon_${OPENWRT_ARCH}.ipk   # opcjonalnie
opkg install https://github.com/matt400/luci-app-isp-tester/releases/latest/download/luci-i18n-isp-tester-pl.ipk          # polski interfejs, opcjonalnie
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

`--allow-untrusted` jest potrzebne, bo pakiety nie są podpisane kluczem OpenWrt.

**Aktualizacja z wersji v0.2.25 – v0.2.32 na OpenWrt 24.10** z ustawionym *Zawsze podawaj TV na ten port* (i zainstalowanym `ip-full`): stara wersja może czekać bez końca, gdy `opkg` ją zatrzymuje. Najpierw wykonaj to polecenie, a jeśli `opkg` już wisi – z drugiej sesji SSH:

```sh
kill "$(cat /var/run/iptv-tvport.pid)"
```

Aktualizacja uruchomi ten proces ponownie. Przy `apk` (25.12+) nowy pakiet robi to sam; przy usuwaniu jednej z tych wersji polecenie jest potrzebne w obu systemach.

Architektury `tsmon` w wydaniach: `aarch64_cortex-a53`, `aarch64_cortex-a72`, `aarch64_generic`, `arm_cortex-a7_neon-vfpv4`, `arm_cortex-a9_vfpv3-d16`, `arm_cortex-a15_neon-vfpv4`, `mipsel_24kc`, `mips_24kc`, `x86_64`. Dla innych trzeba go zbudować samemu (niżej).

## Konfiguracja

Po nowej instalacji przegląd proponuje **kreator konfiguracji** (interfejs Internetu → VLAN IPTV → porty do obserwacji); można go uruchomić ponownie w *Ustawienia → Ogólne*. Ustawienia mają sześć zakładek – *Ogólne*, *Internet (WAN)*, *IPTV*, *Porty*, *Powiadomienia*, *Integracje* – i pokazują tylko to, czego potrzebuje większość użytkowników; zaznacz **Pokaż opcje zaawansowane**, by zobaczyć progi i przypadki szczególne. Pierwsze zakładki mają przycisk **Przywróć domyślne**. Opcja wymagająca niezainstalowanego pakietu mówi o tym i podaje polecenie instalacji (`opkg` albo `apk`).

### 1. Ping (collectd)

```sh
opkg install luci-app-statistics collectd-mod-ping collectd-mod-unixsock   # 24.10
apk add luci-app-statistics collectd-mod-ping collectd-mod-unixsock        # 25.12+
```

W *Statystyki → Konfiguracja → Wtyczki sieciowe → Ping* dodaj bramę operatora i jeden–dwa odległe hosty (np. `1.1.1.1`, `8.8.8.8`; dla IPv6 np. `2606:4700:4700::1111`) i ustaw *Odstępy dla pingów* na 1 s: przy domyślnym jednym pingu na odczyt (30 s) strata może wynosić tylko 0 albo 100 %. Włącz *UnixSock*, żeby tester dostawał wartości na bieżąco. Straty już do bramy wskazują na linię/sieć dostępową; straty tylko do odległych hostów – na głębszą część sieci operatora.

### 2. IPTV

*Usługi → ISP Tester → Ustawienia → IPTV*:

- **VLAN IPTV** (zalecane) – dla VLAN-u zmostkowanego do dekoderów. Mostek, port w stronę operatora i porty dekoderów są wykrywane automatycznie; bitrate pochodzi z liczników VLAN mostka.
- **Urządzenie IPTV** (opcje zaawansowane) – urządzenie, przez które płynie wyłącznie IPTV: podinterfejs VLAN od operatora (kierunek *przychodzący*) albo port dekodera (kierunek *wychodzący*).

Włącz telewizor i sprawdź, czy przegląd pokazuje kilka Mbit/s, potem ustaw *Próg strumienia* poniżej najniższego normalnego bitrate (domyślnie 500 kbit/s).

### 3. Opcjonalnie

| Ustawienie | Co robi |
|---|---|
| *Jakość obrazu*, *Rozpoznawaj nazwy kanałów* | wymaga `isp-tester-tsmon` |
| *Obserwuj zapytania IGMP operatora* | ostrzega, gdy operator przestaje wysyłać zapytania IGMP oraz gdy na zapytanie nie wraca od dekoderów raport o lecącym kanale (wymaga `tsmon`) |
| *Querier IGMP → Kto pyta* | zapisuje systemowy skrypt hotplug `/etc/hotplug.d/iface/99-iptv-querier` (zostaje po usunięciu pakietu i po sysupgrade). Tryby: *Nie zarządzaj* (domyślnie), *Tylko operator*, *Operator, router jako rezerwa*, *Tylko router* (odrzuca zapytania operatora). Tryby z routerem wymagają `ip-full` i `kmod-nft-bridge` (własne zapytania routera, wysyłane z 0.0.0.0, nie idą do operatora, żeby jego router nie przestał pytać). Na OpenWrt 24.10 iproute2 (6.11) nie podaje, którego queriera wybrał most: kto pyta, jest ustalane z zapytań widzianych przez `isp-tester-tsmon`, a bez niego nie jest pokazywane. |
| *Zawsze podawaj TV na ten port* | dla kilku dekoderów IGMPv2 na jednym kanale, z których jeden się zacina, a drugi gra (uciszają nawzajem swoje raporty, a switch przekazuje te raporty sprzętowo): każdy wybrany port staje się stałym portem routera multicast w VLAN-ie IPTV (`mcast_router 2`, tylko ten VLAN) i dostaje wszystkie kanały oglądane w domu – zwykle kilkadziesiąt Mbit/s. Widoczne tylko przy włączonym IGMP snooping w VLAN-ie IPTV, a działa tylko ze snoopingiem per VLAN (włącza go *Querier IGMP* w trybie zapasowym lub „tylko router”); portu w stronę operatora nie da się wybrać. Nie wybieraj portu, za którym jest switch bez snoopingu z innymi urządzeniami. Zapisywane w `/etc/hotplug.d/iface/98-iptv-tvport` (zostaje po usunięciu pakietu i po sysupgrade), ponawiane po ifup i po podniesieniu linku wybranego portu (`ip-full`); port usunięty z listy dostaje z powrotem `mcast_router 1`. Przegląd sugeruje to, razem z portami, gdy port traci kanał, który ma inny port |
| *Zapisuj dane w* | folder na zamontowanym pendrivie, żeby dane przetrwały restart |
| *Przechowuj pomiary przez* | 6, 12, 24 albo 48 h pomiarów w RAM (lub w folderze na pendrivie), niezależnie od interwału |
| *Wysyłanie danych na inne urządzenie* | cykliczne wysyłanie `.tar.gz` przez SSH (dropbear `dbclient`) – dłuższa historia |
| *Rola routera* | *Główny router* (domyślnie) albo *Access point* – wybierasz ręcznie. Na access poincie Internet (WAN), DNS, zapytania IGMP operatora, querier i *Zawsze podawaj TV na ten port* są szare, bo zajmuje się nimi główny router – każdą z tych części odblokowuje *Włącz mimo to*. Rola niczego sama nie wyłącza: co było włączone, działa dalej |
| *Drugi router* | AP za głównym routerem wysyła swoje zdarzenia przez UDP (port 51477, klucz HMAC) na wspólną oś czasu |
| *Powiadomienia* | ntfy / Telegram / webhook; z `ucode-mod-uclient` sekrety nie trafiają na listę procesów |
| *Dekodery* | nazwy dla adresów MAC dekoderów |

### 4. Opcje tylko w pliku konfiguracyjnym

Dostrajanie heurystyk nie jest na stronie ustawień; wartości domyślne pasują do większości łączy. Nadal działa, gdy ustawisz je przez `uci set isp_tester.<sekcja>.<opcja>=…; uci commit isp_tester; /etc/init.d/isp_tester restart`:

| Sekcja | Opcje |
|---|---|
| `general` | `max_samples` (wiersze, używane gdy nie ma `keep_h`), `max_events`, `history` (punkty wykresu; brak = jedna godzina), `warn_window`, `err_cooldown`, `drop_warn` |
| `wan` | `device`, `jitter_warn`, `ra_after`, `trace_cooldown`, `bloat_ms`, `bloat_load`, `sfp_device`, `sfp_interval`, `sfp_drop_db`, `sfp_rx_min`, `collectd_socket`, `rrd_dir` |
| `iptv` | `sample_interval`, `idle_after`, `off_after`, `dip_pct`, `svc_kbps`, `q_gap`, `dec_silence` |
| `dns` | `min_queries`, `dump` |

Co robi każda z nich, opisują komentarze w `/etc/config/isp_tester`.

Zakładka **VLAN-y od operatora** pokazuje tagi VLAN, które operator faktycznie wysyła na danym porcie (wymaga `tsmon`). Ramki bez tagu służące tylko obsłudze łącza (LLDP, STP, wykrywanie pętli…) są nazwane i wypisane na końcu: to nie VLAN. Przy sprzętowym offloadzie większość ruchu internetowego omija CPU i nie jest liczona.

## Test IPTV

Część **TV** zakładki **Testy** (na routerze głównym) sprawdza, która z możliwych przyczyn zacięć TV zachodzi. Wymaga `isp-tester-tsmon` i ustawionego VLAN-u IPTV; testy aktywne także `kmod-nft-bridge`. Nic nie uruchamia się samo, a zamknięcie strony niczego nie przerywa.

**Sprawdź TV** robi szybkie sprawdzenie i dalej obserwuje przez 24 godziny; nic nie wysyła. Pod przyciskiem jest jedna odpowiedź: kto jest prawdopodobnie winny, najważniejsza liczba i co zrobić. Dopóki wiadomo za mało, widać *Jeszcze nie wiadomo*, nigdy *OK*. Problem, który pokazało tylko szybkie sprawdzenie, też jest nazwany, z dopiskiem, że zacięcia nie muszą być przez niego. Wiersze *Operator*, *Router i kable* i *Dekodery* mówią, ile przyczyn już wykluczono, i rozwijają się w przyczyny i sprawdzenia, z których to wynika. **Jak reaguje operator** uruchamia pełny zestaw testów aktywnych na kanale, który sam proponuje. Pojedyncze testy, tabela obserwacji i porównanie są w części *Zaawansowane*.

| Część | Co robi | Czas |
|---|---|---|
| **Obserwacja** | Nic nie wysyła. Śledzi każde pytanie operatora o konkretny kanał: czy ktoś w domu opuścił go tuż przedtem, czy dekoder odpowiedział na czas i czy kanał mimo to stanął | 1 h / 24 h / do wyłączenia |
| **Szybkie sprawdzenie** | Nic nie wysyła. Querier, odpowiedzi na zapytanie ogólne, droga raportów z portów LAN do operatora, uciszanie się dekoderów, kanał na portach, błędy portów, jakość strumienia, obciążenie | ok. 70 s, najwyżej 150 s |
| **Testy aktywne** (A1–A11) | `isp-tester-igmp` zamawia i opuszcza kanał, którego nikt w domu nie ogląda, i mierzy reakcję operatora: czas startu, limit odpowiedzi, odcięcia mimo odpowiedzi, powrót | pełny zestaw ok. 5 min |

Każdy wynik to *OK*, *problem*, *nieustalone* albo *nie dotyczy*, a przyczyny są *potwierdzone*, *prawdopodobne*, *wykluczone* lub *nieustalone* z liczbami. Jeden przypadek nigdy niczego nie potwierdza.

**Ograniczenia**

- Opuszczenia kanału przez sąsiada nie da się zasymulować z własnego łącza. Testy aktywne pokazują reakcję operatora na Twoje zgłoszenia; przypadek z zewnątrz wyłapuje tylko obserwacja.
- Widać, że odpowiedź wyszła z routera, ale nie, czy dotarła do operatora.
- Testy wysyłają tylko raporty i opuszczenia IGMPv2, nigdy zapytań, z adresem 0.0.0.0 (na życzenie z adresem własnego włączonego dekodera). Limity są w kodzie: co najmniej 2 s między opuszczeniami, najwyżej 80 na uruchomienie, jeden pełny zestaw na 30 min.
- Obaj „widzowie testowi” mają jeden adres. Operator, który liczy widzów po adresie, zatrzyma kanał bez pytania – A3, A6 i A11 są wtedy *nieustalone*.
- W czasie testu łącze przenosi dodatkowo ok. 5–12 Mbit/s. Do domu kanał testowy nie trafia: odrzuca go reguła nft na wejściu mostka, która sama wygasa. Jeśli port do operatora należy do przełącznika w routerze, układ może przekazać go z pominięciem tej reguły – strona prosi wtedy o zgodę.
- Gdy dekoder włączy kanał testowy, test się kończy, a dekoder ogląda dalej.

Ostatnie 5 wyników jest zapisywanych w `/etc/isp-tester/tvtest.json` (zostają po sysupgrade); dwa można porównać obok siebie, np. sprzed i po aktualizacji OpenWrt. Wyniki są też w raporcie, a *Raport dla operatora* to krótka wersja bez adresów, MAC i VLAN.

### Zasymuluj usterkę

Pokazuje, jak dana usterka wygląda na telewizorze i czy tester ją rozpozna. Dotyczy kanału, który ktoś właśnie ogląda, więc **obraz może się naprawdę zaciąć**. Wybierasz, co chcesz sprawdzić (obraz staje, rwie się, dekoder traci sieć, operator odcina kanał), a przed startem strona mówi, czego się spodziewać na telewizorze, jak długo i co z Internetem. Wszystkie usterki, także dwie naraz albo kilka po kolei (następna dopiero, gdy obraz wróci, najwyżej po 5 min), są w części *Zaawansowane*.

| Gdzie | Usterki |
|---|---|
| Od strony operatora (prawdziwe IGMP) | operator sprawdza, czy ktoś ogląda, raz albo wiele razy; wyłącza kanał; spóźniona odpowiedź; dodatkowy kanał na łączu |
| Komunikaty w domu | dekoder nie odpowiada; router nie przekazuje zgłoszeń; pytania operatora nie docierają do dekoderów; router zapomina, kto ogląda; wyłączony IGMP snooping |
| Obraz i sieć | kanał nie dociera na port albo do drugiego routera; gubienie pakietów; krótkie przerwy; nierówne dostarczanie; zła kolejność lub duplikaty; za wolny port |
| Sprzęt | zanik łącza portu albo operatora (także Internetu); port na 100 Mbit/s; przeciążony router |

- Wynik mówi, kiedy kanał stanął i wrócił oraz czy tester to rozpoznał: *rozpoznał*, *pomylił się*, *nie zauważył* albo *widać tylko na TV*. To ostatnie jest częste dla usterek między routerem a telewizorem. Strona pyta też, czy obraz się zaciął.
- Symulacja jest oznaczona na osi czasu i nigdzie się nie liczy: ani w statystykach, ani we wniosku, powiadomieniach i raporcie. Obserwacja ma w tym czasie przerwę. Drugi router zapisuje na własnej osi czasu to, co zobaczył; tam nie jest to oznaczone.
- Najwyżej 60 s na usterkę (do 6 min dla komunikatów), limity opuszczeń jak wyżej. Wszystko wraca do poprzedniego stanu na końcu, po *Stop*, po błędzie i po zatrzymaniu monitora; gdy monitor zostanie zabity, robi to osobny proces. Nic nie zapisuje się w ustawieniach, więc restart też przywraca stan.
- Ruchu, który układ przełącznika przekazuje sam, reguły nie zakłócą. Strona pisze wtedy, że usterki *nie wywołano*.
- Nierówne dostarczanie i zła kolejność wymagają `tc-tiny` i `kmod-netem`, a port na 100 Mbit/s – `ethtool`. Nie instalują się razem z pakietem; bez nich te usterki są wyszarzone.
- Nie da się zasymulować: opuszczenia kanału przez sąsiada, awarii w sieci operatora, prawdziwych błędów CRC na kablu, zawieszenia dekodera.

![Test IPTV](docs/screenshots/iptv-test.png)

## Dlaczego nie ma Internetu

![Przyczyna zaniku](docs/screenshots/outage-cause.png)

Karta jest u góry **Testy → Internet**, a gdy coś nie działa, także pod banerem w Przeglądzie. Sprawdza połączenie warstwa po warstwie: kabel, port, VLAN, brama, adres (DHCP / PPPoE), trasa, sieć operatora, zapora, przekazywanie (offloading), DNS, sieć domowa, urządzenie. Każda *działa*, *nie działa* albo nie ma o niej *danych*; dotknij jej, aby zobaczyć dowód. Tabela reguł (`lib/wancause.uc`) zamienia to na jedną przyczynę:

- **potwierdzone** – dowód bezpośredni albo to samo trzy razy; **prawdopodobne**; **nieustalone** – karta mówi wtedy, czego brakuje i jak to zdobyć. Objawy, które nie pasują do żadnej reguły, są nieznaną kombinacją i nie są dopasowywane na siłę.
- Zanik może mieć **fazy**, każdą z własną przyczyną, np. najpierw milczy cała linia, potem wraca TV i brakuje już tylko sesji Internetu.
- Działające łącze nie mówi nic o operatorze: zawieszony port routera wygląda tak samo. Bez dowodu żadna strona nie jest obwiniana. Pojedyncze ramki, które przychodzą podczas ciszy, pokazują, że port odbierał (potrzebny `isp-tester-tsmon`).
- Po powrocie widać, ile to trwało i co przywróciło Internet. Zapisywane jest 50 ostatnich zaników i 50 zmian na routerze, z wzorcami (ta sama godzina, stały odstęp, po odnowieniu DHCP…) i porównaniem *przed i po* zmianie. To poszlaki, nie dowody.
- **Nie mam Internetu** – router robi zrzut stanu (adresy, MAC-i i VLAN-y zamaskowane) i sprawdza sam siebie, a strona próbuje z Twojego urządzenia dotrzeć do 1.1.1.1, 8.8.8.8 i openwrt.org. Gdy przeglądarce nie wolno, pokazuje dwa polecenia do wpisania.

Jeśli *Naprawiaj samodzielnie* jest wyłączone, router tylko patrzy; gdy coś jest nie tak, wysyła kilka pingów i jeden traceroute. Wyłączysz to w Ustawienia → Internet (WAN) → *Ustalaj przyczynę zaniku*. Na punkcie dostępowym nie działa.

### Widok z zewnątrz

Od środka milcząca linia zawsze wygląda tak samo. Z zewnątrz widać, dokąd droga jeszcze działa:

| Podczas ciszy | Miejsce |
|---|---|
| brama odpowiada, router nie | między bramą operatora a domem |
| brama milczy, wcześniejszy przeskok odpowiada | brama lub jej otoczenie |
| milczy już wejście do sieci operatora | szersza awaria operatora |
| router odpowiada | linia działa, szukaj w domu |

Brama, która nigdy nie odpowiada z zewnątrz, niczego nie dowodzi, a za CGNAT do routera nie da się dotrzeć wcale. Wynik to odcinek, nie rodzaj usterki: brak zasilania od błędnej konfiguracji odróżni tylko dziennik operatora.

- **Sprawdź z telefonu przez LTE** – przycisk podczas zaniku, z adresami do sprawdzenia i polem na wynik. Korzysta z [globalping.io](https://globalping.io); ta usługa pozna adresy, które wpiszesz. Nie ma pomiarów według harmonogramu, więc sama nie może pilnować linii.
- **Świadek z zewnątrz** (domyślnie wyłączony) – Twój skrypt na komputerze w innym miejscu, raz na minutę ([docs/witness](docs/witness/)). **Ten komputer i każdy, kto nim zarządza, pozna Twój publiczny adres.** Wyniki są pobierane po zaniku.

### Testy, które rozstrzygają

**Testy → Internet** pokazuje przy każdym, co przerywa, dlaczego teraz nie można go uruchomić i co wyszło ostatnio. Test z komputerem pojawia się tylko przy zupełnej ciszy.

![Testy, Internet](docs/screenshots/tests-internet.png)

| Test | Co mówi | Co przerywa |
|---|---|---|
| **Zasymuluj zanik** | czy tester zauważy zanik i poda właściwą przyczynę? Albo nic nie jest wpuszczane z Internetu, albo port operatora jest wyłączony | Internet albo Internet **i TV**; kończy się po podaniu przyczyny, najpóźniej po 3 min |
| **Przetestuj port** | router wysyła ramki do siebie przez port operatora: wróciły = port działa, usterka jest za nim | Internet **i TV** na ok. 15 s |
| **Test z komputerem** | kabel operatora w komputerze: tam działa = najpewniej router. Instrukcja krok po kroku; operator może nie wpuścić nieznanego urządzenia | wszystko, dopóki kabel jest wyjęty |
| **Przetestuj offloading** | długie połączenie z drugiego routera z offloadingiem i bez, dwa razy | nic; do 10 min część ruchu może być wolniejsza. Potrzebny [drugi router](#3-opcjonalnie), który się zgłasza |

Symulowany zanik jest oznaczony na osi czasu i nigdzie się nie liczy: ani w statystykach, ani w historii, powiadomieniach i raporcie; nic nie jest też wtedy naprawiane. Cofa się tak samo jak symulowana usterka TV, a reguła zapory dodatkowo sama wygasa. Przy offloadingu sprzętowym już otwarte połączenia mogą działać dalej. Drugi router zapisuje na własnej osi czasu to, co zobaczył.

> **Test portu nie działa na każdym routerze.** Na ASUS TUF-AX6000 ramki nie wracają nawet na sprawnej linii. Test jest w pakiecie `isp-tester-tsmon` i rusza tylko porty z układem MaxLinear GPY21x; każdy inny zostawia w spokoju i zgłasza, że *tego nie potrafi*. Nie każdy port oddaje swoje ramki, dlatego wypróbuj test raz, gdy linia działa: dopiero wtedy późniejsze „nie wróciły” coś znaczy. Jeśli i wtedy nie wrócą, test nie jest już proponowany aż do aktualizacji OpenWrt. Gdy port nie przejdzie w tryb testu, strona o tym mówi i nic nie zostaje przerwane.

### Naprawiaj samodzielnie

Domyślnie wyłączone: Ustawienia → Internet (WAN) → *Naprawiaj samodzielnie*. Po 2 min bez Internetu router próbuje krok po kroku i za każdym razem czeka do minuty, czy pomogło: 1. ponowne pytanie o bramę (ARP), 2. odnowienie adresu, 3. przywrócenie brakującego VLAN-u, trasy lub zapory, 4. restart interfejsu WAN, 5. tylko przy zupełnej ciszy: wyłączenie i włączenie portu operatora (**przerywa TV**, najwyżej 6 razy na dobę). Przy zupełnej ciszy najpierw testuje port, jeśli wiadomo, że ten test tu działa. Jedna runda na 10 min, żadnej podczas prac serwisowych; ustawienia routera się nie zmieniają.

- To, co pomogło, jest na karcie i w historii. Reset portu resetuje też stronę operatora na kablu, więc nie dowodzi, czyja była wina.
- Własny skrypt z `wan-watchdog` w nazwie w `/etc/crontabs/root` też restartuje WAN. Dwa naraz przeszkadzałyby sobie, więc naprawa nic nie robi, dopóki ta linia nie zostanie usunięta; karta o tym mówi.

## Jak ustalana jest prawdopodobna przyczyna

Analiza patrzy na to, co działo się w tym samym czasie (do 30 s). Kilka przykładów:

| Obserwacja | Wskazuje na |
|---|---|
| Straty już do bramy operatora, zerwane sesje | operatora |
| Brak Internetu przy aktywnym linku WAN | stronę jego [przyczyny](#dlaczego-nie-ma-internetu); nikogo, gdy jest nieustalona |
| Spadek mocy optycznej / brak światła | linię operatora (światłowód, złącze) |
| Zgubione pakiety w przychodzącym strumieniu IPTV, zacięcie mimo subskrypcji kanału | multicast operatora |
| Zacięcia IPTV w regularnych odstępach (~125 s / ~260 s) | timeout IGMP – konfigurację routera |
| Zacięcie, gdy operator nie dostał na czas raportu IGMP o kanale | router albo dekoder (odpowiedź nie dotarła do operatora) |
| Zacięcie razem z utratą linku lub błędami portu LAN | kabel / switch w domu |
| Problemy przy przeciążeniu CPU/RAM/conntrack | router |
| Zacięcie podczas restartu lub wyłączenia dekodera | nie liczone przeciw operatorowi |

Powtarzające się ustalenia liczą się maksymalnie 5×. Werdykt to *operator* albo *dom*, gdy jedna strona ma co najmniej dwukrotnie większą wagę, w przeciwnym razie *mieszane*. To wskazówka, nie dowód – dowodem dla operatora jest oś czasu.

## Przechowywanie danych

| Ścieżka | Zawartość |
|---------|-----------|
| `/var/run/isp-tester/state.json` | bieżący stan + ostatnia godzina próbek co 10 s (RAM) |
| `/tmp/isp-tester/history.json` | 24 h agregatów minutowych |
| `/tmp/isp-tester/events.json` | oś czasu (bufor cykliczny, domyślnie 1000 wpisów) |
| `/tmp/isp-tester/samples.csv` | jeden wiersz na interwał (*Przechowuj pomiary przez*, domyślnie 24 h); pełny staje się `samples.prev.csv` i zaczyna się nowy – eksport łączy oba |
| `/tmp/isp-tester/channels.json` | poznane nazwy kanałów |
| `/var/run/isp-tester/snaps/` | 5 ostatnich zrzutów z zaniku, zamaskowanych |
| `/etc/isp-tester/outages.json` | 50 ostatnich zaników i zmian (flash, zostaje po sysupgrade) |

Domyślnie wszystkie pomiary są w RAM – pamięć flash jest zapisywana tylko przy zapisie ustawień, zamknięciu podpowiedzi, po zakończonym teście IPTV i przy włączeniu trybu *Pracuję przy sieci* (żeby przetrwał restart routera) oraz przy zaniku lub zmianie na routerze (najwyżej 20 razy na dobę). Przed restartem pobierz pliki CSV albo ustaw *Zapisuj dane w* na folder na pendrivie.

## Wiersz poleceń

```sh
/etc/init.d/isp_tester restart
logread -e isp-tester
ubus call luci.isp_tester status
ubus call luci.isp_tester events '{"limit":20}'
```

## Rozwój

### Budowanie

W OpenWrt SDK:

```sh
git clone https://github.com/matt400/luci-app-isp-tester package/luci-app-isp-tester
./scripts/feeds update -a && ./scripts/feeds install -a
make package/luci-app-isp-tester/compile V=s
cp -r package/luci-app-isp-tester/tsmon package/isp-tester-tsmon
make package/isp-tester-tsmon/compile V=s
```

Pakiety lądują w `bin/packages/*/base/`. Wydanie powstaje po wypchnięciu taga np. `v0.2.0` – GitHub Actions buduje `.ipk`, `.apk` i `tsmon` dla każdej architektury.

### Szybki test (kopiowanie plików)

```sh
ROUTER=root@192.168.1.1
ssh $ROUTER 'opkg update && opkg install ucode-mod-fs ucode-mod-uloop ucode-mod-uci ucode-mod-ubus ucode-mod-socket ucode-mod-digest ucode-mod-rtnl rpcd-mod-ucode ip-bridge'
scp -O -r root/* $ROUTER:/
scp -O -r htdocs/luci-static/resources/* $ROUTER:/www/luci-static/resources/
ssh $ROUTER 'chmod +x /etc/init.d/isp_tester && sh /etc/uci-defaults/80_luci-isp-tester'
```

To nadpisuje `/etc/config/isp_tester` i nie instaluje tłumaczeń.

### Poza routerem

Kolektor działa na dowolnym Linuksie z ucode na sztucznych danych (`ISP_TESTER_RUNDIR`, `ISP_TESTER_SYSNET`, `ISP_TESTER_CONFIG`, `ISP_TESTER_VARDIR`, `ISP_TESTER_PROC`, …):

```sh
ISP_TESTER_RUNDIR=/tmp/t/run ISP_TESTER_SYSNET=/tmp/t/sys \
ISP_TESTER_CONFIG=/tmp/t/cfg.json ISP_TESTER_VARDIR=/tmp/t/var \
ISP_TESTER_ROUTE=/tmp/t/route ucode root/usr/share/isp-tester/collector.uc
```

`isp-tester-tsmon -r capture.pcap` analizuje nagranie z `tcpdump -w` i wypisuje JSON.

### Lint i testy

CI uruchamia `.github/workflows/test.yml` przy każdym pushu i PR. Lokalnie (wymaga ucode, shellcheck, gcc, python3, node):

```sh
npm install --no-save eslint@9 @eslint/js@9 globals
sh tests/run.sh          # albo: sh tests/run.sh lint | test
```

Błąd znaleziony na routerze najlepiej najpierw dodać jako test (nagranie, linia logu, lista zdarzeń), a dopiero potem naprawić.

## Licencja

Apache-2.0
