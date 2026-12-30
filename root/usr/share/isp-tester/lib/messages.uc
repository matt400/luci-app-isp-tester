'use strict';

/* luci-app-isp-tester: part of the collector (see ../collector.uc) */

function tstamp(t) {
	let lt = localtime(t);
	return sprintf('%04d-%02d-%02d %02d:%02d:%02d', lt.year, lt.mon, lt.mday, lt.hour, lt.min, lt.sec);
}

/* short plain-text messages for syslog and push notifications (the web UI
 * has its own translated texts) */
const MSG = {
	en: {
		link_down: '%s: link DOWN', link_up: '%s: link up again after %s', link_up_first: '%s: link up', link_down_boot: '%s: no link yet (router starting)', link_flap: '%s: link dropped for a moment', link_flap_down: '%s: still no link - it came up only for a moment',
		cable_unsup: 'not supported by this port',
		speed_change: '%s: link speed %s -> %s Mbit/s', errors: '%s: %d port errors (%d CRC)', drops: '%s: %d dropped packets', drops_room: '%s: %d dropped packets (%d for lack of room in the switch)',
		link_standby: '%s: device in standby - the link came up %d times from %s to %s, for at most %s',
		ts_order: '%s: IPTV datagrams in the wrong order %d times, repeated %d times - nothing lost',
		ts_maybe: '%s: possibly %d-%d IPTV packets lost that the counters do not show (%d times)',
		df_rise: '%s: delivery getting less even - %d ms of buffer needed in the last %d min, usually %d ms; no packet lost',
		port_pause: '%s: pause frames %d received, %d sent (flow control: one side cannot keep up)',
		port_full: '%s: link full - %s%% of %s Mbit/s',
		duplex_half: '%s: link in HALF duplex at %s Mbit/s - check the cable and the device settings',
		qdisc_drops: '%s: the router\'s own queue (%s) dropped %d packets',
		cable_test: '%s: cable test - %s',
		stream_jitter: '%s: uneven IPTV delivery - the decoder needed up to %s ms of buffer, none lost (MDI)',
		tr290: '%s: IPTV stream structure error (TR 101 290 priority %s) - PAT missing %dx, PMT missing %dx, PCR gap %dx', tr290_ac: ', PCR inaccurate %dx',
		autoneg_off: '%s: autonegotiation off (%s Mbit/s, %s duplex)',
		speed_low: '%s: link at %s Mbit/s, expected %s Mbit/s - damaged cable pair or a bad plug',
		duplex_mismatch: '%s: %d collisions on a full-duplex link - the other side runs half duplex (duplex mismatch)',
		dev_missing: 'Device %s disappeared', dev_present: 'Device %s is back',
		target_degraded: '%s: degraded (loss %d%%, ping %s ms, jitter %s ms)', target_fail: '%s: not responding (%d%% loss)', target_loss: '%s: heavy packet loss (%d%%)', target_lone: ' - the other targets answer: this host, not the line', target_ok: '%s: OK again after %s', target_ok_next: '%s: OK again at the next reading', target_gone: '%s: not measured any more - how the trouble ended is not known', target_one: '%s: 1 ping lost (collectd sends one ping per reading)',
		wan_down: 'INTERNET DOWN - no target responds', wan_up: 'Internet back after %s',
		wan_if_down: 'WAN interface %s went down', wan_if_up: 'WAN interface %s up again after %s', wan_if_first: 'WAN interface %s is up', wan_reconnect: 'WAN session restarted (was up %s)',
		wan_ip_change: 'WAN address changed %s -> %s',
		log: '%s: %s',
		stream_stall: 'IPTV STREAM STOPPED', stream_stall_zap: 'IPTV: the new channel did not start after a channel change', stream_resume: 'IPTV stream resumed after %s', stream_lost: 'IPTV stream did not come back within %s', stream_lost_zap: 'IPTV: the channel switched to did not start within %s', stream_off: 'IPTV stream ended: decoder switched off (no channel subscribed)', stream_unwatched: 'IPTV stream ended - this router passed it to no device at home (not an outage)', stream_uplink: 'IPTV stream ended - the link towards the ISP went down (%s)', stream_svc: 'Decoders fetched data in standby (guide or update) for %s', stream_svc_start: 'Decoders began fetching data in standby (guide or update)',
		stream_dip: 'IPTV bitrate dropped to %d kbit/s',
		copy_test: 'Measuring before the router: %s',
		out_loss: 'IPTV: packets of %s came in whole and did not go out of %s (%d times) - lost inside the router',
		port_stall: 'IPTV: the router stopped passing %s to %s (the channel still arrives)', port_resume: 'IPTV: %s is passed to %s again after %s',
		ts_gap: '%s: the IPTV stream paused for up to %d ms, no packet lost - possible short freeze',
		ts_gap_ask: '%s: the stream paused for %d ms and went on elsewhere - a channel change or a loss, the main router judges',
		ts_errors: '%s: at least %d IPTV packets lost in %ss (%d gaps) - possible picture glitch',
		ts_rtp: '%s: %d IPTV datagrams lost in %ss, counted by their numbers - possible picture glitch',
		proxy_down: 'Multicast proxy %s is not running', proxy_up: 'Multicast proxy %s running again', proxy_restart: 'Multicast proxy %s restarted',
		cpu_high: 'Router CPU busy: %d%% (softirq %d%%)', mem_low: 'Router RAM low: %d%% free', conntrack_full: 'Connection table %d%% full',
		igmp_noquery: 'No IGMP query from the operator for %s (usually every %s)', igmp_noquery_ok: 'IGMP queries from the operator again after %s',
		igmp_noanswer: 'No answer to the operator\'s IGMP query for %s - no report from here reached the ISP',
		join_slow: 'The ISP started channel %s only %s after it was asked for',
		igmp_foreign: 'IPTV: another decoder reported watching %s (through %s) - a decoder here may skip its own report; no matter if the main router feeds TV to the port towards this router',
		igmp_querier: 'IGMP querier of VLAN %s: %s -> %s', igmp_no_querier: 'NO IGMP querier on VLAN %s - the memberships will expire',
		igmp_no_querier_ok: 'IGMP querier on VLAN %s again after %s: %s', igmp_no_querier_off: 'IGMP snooping switched off on VLAN %s - no querier needed (after %s)',
		sfp_rx_drop: 'Optical signal weak: RX %s dBm (usually %s dBm)', sfp_los: 'NO LIGHT from the line on %s (SFP RX)',
		sfp_alarm: 'SFP module alarm: %s', sfp_gone: 'SFP module on %s does not answer any more',
		sfp_rx_drop_ok: 'Optical signal back to %s dBm after %s', sfp_los_ok: 'Light is back after %s (RX %s dBm)',
		sfp_alarm_ok: 'SFP module alarm over after %s', sfp_gone_ok: 'SFP module on %s answers again after %s',
		cpu_high_ok: 'Router CPU load normal again after %s', mem_low_ok: 'Router RAM OK again after %s',
		conntrack_full_ok: 'Connection table OK again after %s',
		iptv_test: 'IPTV test - %s: %s',
		user_mark: 'Problem reported by user: %s', test: 'Test message - notifications work.',
		peer_lost: 'Router %s does not report any more', peer_back: 'Router %s reports again after %s',
		trace: 'Traceroute to %s: %s',
		decoder_restart: 'Decoder %s restarted (gone %s, %s)', decoder_off: 'Decoder %s switched off or unplugged (%s)',
		decoder_on: 'Decoder %s is back after %s',
		bufferbloat: 'Bufferbloat: ping +%s ms with the link %d%% full (%s)', bufferbloat_ok: 'Bufferbloat over after %s (up to +%s ms)',
		bloat_gone: 'Bufferbloat: not measured any more - how it ended is not known (up to +%s ms)',
		v6_down: 'IPv6 DOWN - no IPv6 target responds (IPv4 works)', v6_up: 'IPv6 back after %s',
		v6_if_down: 'IPv6 interface %s went down', v6_if_up: 'IPv6 interface %s up again after %s', v6_if_first: 'IPv6 interface %s is up',
		v6_pd_lost: 'IPv6 prefix lost (%s)', v6_pd_back: 'IPv6 prefix back after %s: %s', v6_pd_change: 'IPv6 prefix changed %s -> %s',
		v6_gone: 'IPv6: not measured any more - how the outage ended is not known', stream_start: 'IPTV stream is running again',
		still: ' - still down after the router\'s start or the maintenance',
		v6_all_down: 'IPv6: after %s nothing answers at all, IPv4 neither - see the Internet outage', v6_down_goes_on: 'IPv6: the fault (%s) went on as a lost IPv6 session',
		dns_all_down: 'DNS: not judged any more, the whole Internet is down', dns_quiet: 'DNS: no queries for 10 min, the failure is no longer watched', sfp_other: 'SFP module on %s: another module is watched now',
		v6_no_route: 'No IPv6 default route (no router advertisement) on %s', v6_route_back: 'IPv6 default route back after %s',
		dns_fail: 'DNS: %d%% of the queries sent upstream unanswered (%d of %d in %ss)', dns_ok: 'DNS OK again after %s (at worst %d%% unanswered)',
		dns_server_bad: 'DNS server %s: %d of %d queries retried or failed in %s', dns_server_ok: 'DNS server %s OK again',
		router_reboot: 'Router restarted (up since %s)', data_gap: 'No measurements from %s to %s (%s): %s',
		collector_restart: 'Monitor restarted after it %s',
		ntp_sync: 'Clock synchronized (NTP stratum %s)', ntp_unsync: 'Clock NOT synchronized - times in the log may be wrong',
		ntp_off: 'No NTP client running - times in the log may be wrong', clock_step: 'Clock set by %ss',
		maint_start: 'Maintenance until %s: not counted, no notifications (%s)', maint_end: 'Maintenance over after %s',
		uplink_silent: '%s: the link is up, but nothing arrives from the ISP - %s', uplink_silent_ok: '%s: data from the ISP again after %s', uplink_gap: '%s: nothing arrived from the ISP for %s in the middle of steady traffic',
		wan_dhcp: 'Address from the ISP (DHCP): %s', wan_restarted: 'Internet connection restarted - %s',
		outage_cause: 'Internet outage, what the router found: %s',
		lan_noinet: 'The router has Internet, but the devices at home get no answer (%d attempts, %d hosts)', lan_noinet_ok: 'The devices at home have Internet again after %s', lan_noinet_all: 'After %s the router has no Internet either - see the Internet outage',
		isp_changed: 'Something changed on the ISP\'s side: %s', cfg_changed: 'Changed on the router: %s',
		path_mtu: 'Large packets do not get through (the largest that does: %s bytes) - some pages may hang', path_mtu_ok: 'Large packets get through again',
		offload_stall: 'Long connections stop after the router hands them to hardware or fast-path forwarding (%d connections)',
		rogue_dhcp: 'A second device gives out addresses at home (port %s) - devices may lose the Internet', dhcp_pool: 'The router has no free addresses left for the devices at home',
		wan_fix: 'Automatic repair of the Internet connection - %s: %s', loop_test: '%s: line test - %s', offload_test: 'Offloading test: %s', net_sim: 'Simulated Internet outage: %s', change_test: 'Trying a change: %s',
		dhcp_lease: 'Decoder %s: address %s from the operator (lease %s)', dhcp_new: 'Decoder %s took an address anew (switched on or restarted): %s',
		dhcp_ip_change: 'Decoder %s: address CHANGED %s -> %s', dhcp_nak: 'Decoder %s: operator REFUSED the lease (DHCPNAK)',
		dhcp_expired: 'Decoder %s: lease of %s expired without renewal while switched on', dhcp_expired_unk: 'Decoder %s: lease of %s expired - probably switched off', dhcp_late: 'Decoder %s renewed its lease %s too late'
	},
	pl: {
		link_down: '%s: BRAK ŁĄCZA', link_up: '%s: łącze wróciło po %s', link_up_first: '%s: łącze działa', link_down_boot: '%s: łącze jeszcze nie wstało (start routera)', link_flap: '%s: łącze na chwilę zanikło', link_flap_down: '%s: nadal brak łącza - wstało tylko na chwilę',
		cable_unsup: 'ten port go nie obsługuje',
		speed_change: '%s: prędkość łącza %s -> %s Mbit/s', errors: '%s: błędy portu: %d (CRC: %d)', drops: '%s: odrzucone pakiety: %d', drops_room: '%s: odrzucone pakiety: %d (w tym z braku miejsca w przełączniku: %d)',
		link_standby: '%s: urządzenie w czuwaniu - łącze wstawało %d razy od %s do %s, najdłużej na %s',
		ts_order: '%s: datagramy IPTV w złej kolejności %d razy, powtórzone %d razy - nic nie zginęło',
		ts_maybe: '%s: możliwe, że zginęło %d-%d pakietów IPTV, których liczniki nie pokazują (%d razy)',
		df_rise: '%s: dostarczanie coraz mniej równe - potrzeba %d ms bufora (ostatnie %d min), zwykle %d ms; bez strat',
		port_pause: '%s: ramki pause - odebrane: %d, wysłane: %d (sterowanie przepływem: jedna strona nie nadąża)',
		port_full: '%s: łącze pełne - %s%% z %s Mbit/s',
		duplex_half: '%s: łącze w trybie HALF duplex przy %s Mbit/s - sprawdź kabel i ustawienia urządzenia',
		qdisc_drops: '%s: własna kolejka routera (%s) odrzuciła pakiety: %d',
		cable_test: '%s: test kabla - %s',
		stream_jitter: '%s: nierówne dostarczanie IPTV - dekoder potrzebował do %s ms bufora, bez strat (MDI)',
		tr290: '%s: błąd struktury strumienia IPTV (TR 101 290 priorytet %s) - brak PAT %dx, brak PMT %dx, przerwa PCR %dx', tr290_ac: ', niedokładny PCR %dx',
		autoneg_off: '%s: autonegocjacja wyłączona (%s Mbit/s, %s duplex)',
		speed_low: '%s: łącze %s Mbit/s, oczekiwane %s Mbit/s - uszkodzona para w kablu lub wtyk',
		duplex_mismatch: '%s: kolizje na łączu full duplex: %d - druga strona działa w half duplex (niedopasowanie duplexu)',
		dev_missing: 'Urządzenie %s zniknęło', dev_present: 'Urządzenie %s wróciło',
		target_degraded: '%s: problemy (straty %d%%, ping %s ms, jitter %s ms)', target_fail: '%s: nie odpowiada (%d%% strat)', target_loss: '%s: duże straty pakietów (%d%%)', target_lone: ' - pozostałe cele odpowiadają: to ten host, nie łącze', target_ok: '%s: znów OK po %s', target_ok_next: '%s: znów OK przy następnym odczycie', target_gone: '%s: nie jest już mierzony - nie wiadomo, jak problem się skończył', target_one: '%s: zgubiony 1 ping (collectd wysyła 1 ping na odczyt)',
		wan_down: 'BRAK INTERNETU - żaden cel nie odpowiada', wan_up: 'Internet wrócił po %s',
		wan_if_down: 'Interfejs WAN %s rozłączony', wan_if_up: 'Interfejs WAN %s znów działa po %s', wan_if_first: 'Interfejs WAN %s działa', wan_reconnect: 'Sesja WAN zestawiona od nowa (trwała %s)',
		wan_ip_change: 'Zmiana adresu WAN %s -> %s',
		log: '%s: %s',
		stream_stall: 'STRUMIEŃ IPTV ZATRZYMANY', stream_stall_zap: 'IPTV: nowy kanał nie ruszył po zmianie kanału', stream_resume: 'Strumień IPTV wrócił po %s', stream_lost: 'Strumień IPTV nie wrócił w ciągu %s', stream_lost_zap: 'IPTV: kanał po przełączeniu nie ruszył w ciągu %s', stream_off: 'Strumień IPTV zakończony: dekoder wyłączony (brak subskrybowanego kanału)', stream_unwatched: 'Strumień IPTV zakończony - ten router nie przekazywał go do żadnego urządzenia w domu (nie awaria)', stream_uplink: 'Strumień IPTV zakończony - zanikło łącze w stronę operatora (%s)', stream_svc: 'Dekodery pobrały dane w czuwaniu (EPG lub aktualizacja) przez %s', stream_svc_start: 'Dekodery zaczęły pobierać dane w czuwaniu (EPG lub aktualizacja)',
		stream_dip: 'Bitrate IPTV spadł do %d kbit/s',
		copy_test: 'Pomiar przed routerem: %s',
		out_loss: 'IPTV: pakiety %s przyszły w całości, a na port %s nie wyszły (%d razy) - zginęły w routerze',
		port_stall: 'IPTV: router przestał podawać kanał %s na %s (kanał nadal przychodzi)', port_resume: 'IPTV: kanał %s znów jest podawany na %s, po %s',
		ts_gap: '%s: przerwa w strumieniu IPTV do %d ms, bez zgubionych pakietów - możliwe krótkie zacięcie',
		ts_gap_ask: '%s: strumień stanął na %d ms i wrócił w innym miejscu - zmiana kanału albo strata, ocenia router główny',
		ts_errors: '%s: zgubione pakiety IPTV co najmniej %d w %ss (przerw: %d) - możliwe zakłócenie obrazu',
		ts_rtp: '%s: zgubione datagramy IPTV: %d w %ss, policzone po numerach - możliwe zakłócenie obrazu',
		proxy_down: 'Proxy multicast %s nie działa', proxy_up: 'Proxy multicast %s znów działa', proxy_restart: 'Proxy multicast %s zrestartowany',
		cpu_high: 'Router przeciążony: CPU %d%% (softirq %d%%)', mem_low: 'Mało RAM: wolne %d%%', conntrack_full: 'Tablica połączeń zajęta w %d%%',
		igmp_noquery: 'Brak zapytań IGMP od operatora od %s (zwykle co %s)', igmp_noquery_ok: 'Zapytania IGMP od operatora wróciły po %s',
		igmp_noanswer: 'Brak odpowiedzi na zapytanie IGMP operatora o %s - żaden raport stąd nie dotarł do operatora',
		join_slow: 'Operator uruchomił kanał %s dopiero %s po zamówieniu',
		igmp_foreign: 'IPTV: inny dekoder zgłosił oglądanie %s (przez %s) - dekoder za tym routerem może przez to pominąć własne zgłoszenie; bez znaczenia, jeśli router główny podaje TV na stałe na port do tego routera',
		igmp_querier: 'Querier IGMP w VLAN %s: %s -> %s', igmp_no_querier: 'BRAK queriera IGMP w VLAN %s - subskrypcje wygasną',
		igmp_no_querier_ok: 'Querier IGMP w VLAN %s znów jest po %s: %s', igmp_no_querier_off: 'IGMP snooping wyłączony w VLAN %s - querier niepotrzebny (po %s)',
		sfp_rx_drop: 'Słaby sygnał optyczny: RX %s dBm (zwykle %s dBm)', sfp_los: 'BRAK ŚWIATŁA z linii na %s (RX SFP)',
		sfp_alarm: 'Alarm modułu SFP: %s', sfp_gone: 'Moduł SFP na %s przestał odpowiadać',
		sfp_rx_drop_ok: 'Sygnał optyczny wrócił do %s dBm po %s', sfp_los_ok: 'Światło z linii wróciło po %s (RX %s dBm)',
		sfp_alarm_ok: 'Alarm modułu SFP minął po %s', sfp_gone_ok: 'Moduł SFP na %s znów odpowiada po %s',
		cpu_high_ok: 'Obciążenie CPU routera znów w normie po %s', mem_low_ok: 'RAM routera znów w normie po %s',
		conntrack_full_ok: 'Tablica połączeń znów w normie po %s',
		iptv_test: 'Test IPTV - %s: %s',
		user_mark: 'Problem zgłoszony ręcznie: %s', test: 'Wiadomość testowa - powiadomienia działają.',
		peer_lost: 'Router %s przestał się zgłaszać', peer_back: 'Router %s znów się zgłasza po %s',
		trace: 'Traceroute do %s: %s',
		decoder_restart: 'Dekoder %s zrestartował się (nie było go %s, %s)', decoder_off: 'Dekoder %s wyłączony lub odłączony (%s)',
		decoder_on: 'Dekoder %s wrócił po %s',
		bufferbloat: 'Bufferbloat: ping +%s ms przy łączu zajętym w %d%% (%s)', bufferbloat_ok: 'Bufferbloat minął po %s (do +%s ms)',
		bloat_gone: 'Bufferbloat: nie jest już mierzony - nie wiadomo, jak się skończył (do +%s ms)',
		v6_down: 'IPv6 NIE DZIAŁA - żaden cel IPv6 nie odpowiada (IPv4 działa)', v6_up: 'IPv6 wróciło po %s',
		v6_if_down: 'Interfejs IPv6 %s rozłączony', v6_if_up: 'Interfejs IPv6 %s znów działa po %s', v6_if_first: 'Interfejs IPv6 %s działa',
		v6_pd_lost: 'Utrata prefiksu IPv6 (%s)', v6_pd_back: 'Prefiks IPv6 wrócił po %s: %s', v6_pd_change: 'Zmiana prefiksu IPv6 %s -> %s',
		v6_gone: 'IPv6: nie jest już mierzone - nie wiadomo, jak awaria się skończyła', stream_start: 'Strumień IPTV znów działa',
		still: ' - nadal nie działa po starcie routera lub pracach serwisowych',
		v6_all_down: 'IPv6: po %s nie odpowiada już nic, IPv4 też - patrz awaria Internetu', v6_down_goes_on: 'IPv6: usterka (%s) przeszła w rozłączenie sesji IPv6',
		dns_all_down: 'DNS: nie jest już oceniany, nie działa cały Internet', dns_quiet: 'DNS: brak zapytań od 10 min, awaria nie jest już śledzona', sfp_other: 'Moduł SFP na %s: obserwowany jest teraz inny moduł',
		v6_no_route: 'Brak domyślnej trasy IPv6 (brak RA) na %s', v6_route_back: 'Domyślna trasa IPv6 wróciła po %s',
		dns_fail: 'DNS: %d%% zapytań wysłanych dalej bez odpowiedzi (%d z %d w %ss)', dns_ok: 'DNS znów OK po %s (najgorzej %d%% bez odpowiedzi)',
		dns_server_bad: 'Serwer DNS %s: %d z %d zapytań ponowionych lub nieudanych w %s', dns_server_ok: 'Serwer DNS %s znów OK',
		router_reboot: 'Router uruchomiony ponownie (działa od %s)', data_gap: 'Brak pomiarów od %s do %s (%s): %s',
		collector_restart: 'Monitor uruchomiony ponownie, bo %s',
		ntp_sync: 'Zegar zsynchronizowany (NTP stratum %s)', ntp_unsync: 'Zegar NIE jest zsynchronizowany - czasy w logu mogą być błędne',
		ntp_off: 'Brak klienta NTP - czasy w logu mogą być błędne', clock_step: 'Zegar przestawiony o %ss',
		maint_start: 'Prace serwisowe do %s: bez liczenia i powiadomień (%s)', maint_end: 'Prace serwisowe zakończone po %s',
		uplink_silent: '%s: łącze jest, ale od operatora nic nie przychodzi - %s', uplink_silent_ok: '%s: dane od operatora znów przychodzą, po %s', uplink_gap: '%s: przez %s nic nie przyszło od operatora, w środku równego ruchu',
		wan_dhcp: 'Adres od operatora (DHCP): %s', wan_restarted: 'Połączenie z Internetem uruchomione ponownie - %s',
		outage_cause: 'Awaria Internetu, co ustalił router: %s',
		lan_noinet: 'Router ma Internet, ale urządzenia w domu nie dostają odpowiedzi (prób: %d, adresów: %d)', lan_noinet_ok: 'Urządzenia w domu znów mają Internet, po %s', lan_noinet_all: 'Po %s Internetu nie ma już także router - patrz awaria Internetu',
		isp_changed: 'Coś się zmieniło po stronie operatora: %s', cfg_changed: 'Zmiana na routerze: %s',
		path_mtu: 'Duże pakiety nie przechodzą (największy, który przechodzi: %s bajtów) - część stron może się zawieszać', path_mtu_ok: 'Duże pakiety znów przechodzą',
		offload_stall: 'Długie połączenia stają po przejęciu ich przez przyspieszanie ruchu (offloading) w routerze (połączeń: %d)',
		rogue_dhcp: 'Drugie urządzenie w domu rozdaje adresy (port %s) - urządzenia mogą tracić Internet', dhcp_pool: 'Router nie ma już wolnych adresów dla urządzeń w domu',
		wan_fix: 'Automatyczna naprawa połączenia z Internetem - %s: %s', loop_test: '%s: test linii - %s', offload_test: 'Test offloadingu: %s', net_sim: 'Symulacja zaniku Internetu: %s', change_test: 'Próba zmiany: %s',
		dhcp_lease: 'Dekoder %s: adres %s od operatora (dzierżawa %s)', dhcp_new: 'Dekoder %s pobrał adres od nowa (włączenie lub restart): %s',
		dhcp_ip_change: 'Dekoder %s: ZMIANA adresu %s -> %s', dhcp_nak: 'Dekoder %s: operator ODMÓWIŁ dzierżawy (DHCPNAK)',
		dhcp_expired: 'Dekoder %s: dzierżawa %s wygasła bez odnowienia, choć dekoder jest włączony', dhcp_expired_unk: 'Dekoder %s: dzierżawa %s wygasła - pewnie wyłączony', dhcp_late: 'Dekoder %s odnowił dzierżawę %s za późno'
	}
};

const GAP_WHY_EN = { reboot: 'router restarted', stopped: 'monitoring was off', crash: 'the collector stopped unexpectedly',
	hung: 'the collector hung (restarted by the watchdog)', stall: 'the collector was blocked' };

const GAP_WHY_PL = { reboot: 'restart routera', stopped: 'monitorowanie wyłączone', crash: 'kolektor nieoczekiwanie się zatrzymał',
	hung: 'kolektor się zawiesił (zrestartowany przez watchdog)', stall: 'kolektor był zablokowany' };

/* the choices of the "Problem now" button (overview.js MARKS) */
const MARK_EN = { tv_freeze: 'TV froze', tv_pixel: 'TV picture breaks up', net_slow: 'Internet is slow',
	net_down: 'Internet does not work', other: 'something else' };

const MARK_PL = { tv_freeze: 'obraz TV stanął', tv_pixel: 'obraz TV się rozsypuje', net_slow: 'Internet działa wolno',
	net_down: 'Internet nie działa', other: 'coś innego' };

/* what ethtool says of a pair */
const CABLE_PL = { 'Open Circuit': 'przerwa', 'Short within Pair': 'zwarcie w parze', 'Short to another pair': 'zwarcie z inną parą', 'Unknown': 'nie udało się zmierzyć' };

const WHO = {
	left: [ 'a decoder here left the channel - not the ISP', 'dekoder w domu opuścił kanał - nie operator' ],
	q_noans: [ 'the ISP asked about the channel, nothing here answered - home side', 'operator pytał o kanał, nic stąd nie odpowiedziało - strona domowa' ],
	norep: [ 'no report for it reached the ISP - home side', 'żaden raport o nim nie dotarł do operatora - strona domowa' ],
	isp_all: [ 'every channel from the ISP stopped at once - ISP', 'wszystkie kanały od operatora stanęły naraz - operator' ],
	isp: [ 'reports went out, no leave, the ISP stopped the channel - ISP', 'raporty szły, nikt nie opuścił kanału, operator przestał nadawać - operator' ],
	isp_q: [ 'the ISP asked about the channel, the answer left the router in time, it stopped anyway - probably the ISP; whether the answer got there is not known',
		'operator zapytał o kanał, odpowiedź wyszła z routera na czas, a mimo to kanał stanął - prawdopodobnie strona operatora; nie wiadomo, czy odpowiedź do niego dotarła' ],
	zap_q: [ 'the ISP cut the channel after one decoder left it, although another one here answered in time that it still watched - ISP',
		'operator odciął kanał po zmianie kanału w domu, choć inny dekoder odpowiedział na czas, że go ogląda - operator' ],
	q_unsure: [ 'the ISP asked about the channel - undetermined whether it got an answer in time', 'operator pytał o kanał - nieustalone, czy dostał odpowiedź na czas' ],
	link: [ 'errors or a dropped link on the port towards the ISP at that moment - cable or plug', 'błędy lub zanik łącza na porcie do operatora w tej chwili - kabel lub wtyk' ],
	ltest: [ 'a test took the port towards the ISP down at that moment - not a fault', 'test wyłączył w tej chwili port do operatora - nie awaria' ],
	overflow: [ 'the router\'s port towards the ISP could not take the data in - the router, not the ISP', 'port routera do operatora nie przyjął danych - router, nie operator' ],
	pause: [ 'the router asked the ISP\'s device to pause - the router, not the ISP', 'router prosił urządzenie operatora o wstrzymanie - router, nie operator' ],
	blind: [ 'decoder IGMP not visible on the ISP port - undetermined', 'IGMP dekoderów niewidoczne na porcie operatora - nieustalone' ],
};

/* what keeps a freeze undetermined (d.miss, see iptv.uc stall_ev) */
const MISS = {
	edge: [ 'the answer went out at the very end of the time', 'odpowiedź wyszła na granicy limitu czasu' ],
	late: [ 'the answer went out too late', 'odpowiedź wyszła po limicie czasu' ],
	lim: [ 'the time limit of the query is not known', 'limit czasu z pytania nieznany' ],
	gap: [ 'the IGMP journal has a gap then', 'luka w dzienniku IGMP' ],
	dec: [ 'which decoder answered is not known', 'nie wiadomo, który dekoder odpowiedział' ],
	noq: [ 'another decoder reported the channel, no query of the ISP was seen', 'inny dekoder zgłosił kanał, nie widać pytania operatora' ]
};

/* a stop of the second router explained by this one (d.main, see peer.uc) */
const MAIN = {
	off: [ 'the main router saw the decoder switch off - not an outage', 'router główny widział wyłączenie dekodera - nie awaria' ],
	svc: [ 'the decoders were fetching data in standby - not an outage', 'dekodery pobierały wtedy dane w czuwaniu - nie awaria' ],
	zap: [ 'the channel was changed at that moment - not an outage', 'w tej chwili zmieniono kanał - nie awaria' ],
	reboot: [ 'the main router was restarting - not an outage', 'router główny się restartował - nie awaria' ]
};

/* the TV test tab (tvtest.uc): which part, and why one ended early */
const TV_WHAT = { obs: [ 'observation', 'obserwacja' ], quick: [ 'quick check', 'szybkie sprawdzenie' ], active: [ 'active tests', 'testy aktywne' ],
	fault: [ 'simulated fault', 'symulacja usterki' ] };
const TV_WHY = {
	stopped: [ 'stopped by the user', 'zatrzymane ręcznie' ], decoder: [ 'a decoder chose the test channel', 'dekoder włączył kanał testowy' ],
	restart: [ 'the monitor was restarted', 'monitor został zrestartowany' ], no_stream: [ 'the ISP did not send the channel', 'operator nie przysłał kanału' ],
	flowing: [ 'the channel was arriving already', 'kanał już przychodził' ], too_long: [ 'took too long', 'trwały za długo' ]
};

function tv_text(d, lang) {
	let i = (lang == 'pl') ? 1 : 0, w = TV_WHY[d.why]?.[i];
	if (d.op == 'start') return i ? 'start' : 'started';
	if (d.stopped) return TV_WHY.stopped[i];
	if (d.what == 'fault') return w ?? sprintf(i ? 'koniec, rozpoznane poprawnie: %d, błędnie: %d, niezauważone: %d' : 'finished, recognized: %d, wrongly: %d, missed: %d', d.right ?? 0, d.wrong ?? 0, d.missed ?? 0) +
		(d.hidden ? sprintf(i ? ', widoczne tylko na TV: %d' : ', visible only on the TV: %d', d.hidden) : '') + (d.open ? sprintf(i ? ', nie da się ocenić: %d' : ', undetermined: %d', d.open) : '');
	if (d.what == 'obs') return sprintf(i ? 'koniec, pytań operatora: %d, kanał stanął: %d' : 'finished, questions of the ISP: %d, the channel stopped: %d', d.n ?? 0, d.stop ?? 0);
	if (d.ok == null) return w ?? (i ? 'przerwane' : 'broken off');
	return sprintf(i ? 'koniec, OK: %d, problem: %d, nieustalone: %d' : 'finished, OK: %d, problem: %d, undetermined: %d', d.ok, d.problem, d.unknown) + (w ? ` (${w})` : '');
}

function dur_txt(s) {
	s = int(s ?? 0);
	if (s >= 3600) return sprintf('%dh%02dm', s / 3600, (s % 3600) / 60);
	if (s >= 60) return sprintf('%dm%02ds', s / 60, s % 60);
	return sprintf('%ds', s);
}

/* who asks on the IPTV VLAN (querier.uc) */
function querier_name(who, addr, port, lang) {
	let pl = (lang == 'pl');
	switch (who) {
	case 'isp': return (pl ? 'operator' : 'ISP') + (addr ? ` (${addr})` : '');
	case 'other': return (pl ? 'inne urządzenie' : 'another device') + ` (${addr ?? '?'}${port ? ', ' + port : ''})`;
	case 'router': return pl ? 'router' : 'the router';
	case 'wire': return (pl ? 'niewybrany querier' : 'an unelected querier') + ` (${addr ?? '0.0.0.0'})`;
	case 'off': return pl ? 'snooping wyłączony' : 'snooping off';
	default: return pl ? 'brak' : 'none';
	}
}

/* a ping target: "gateway" is the collector's own word, named as in the web UI */
function target_name(e, lang) {
	if (e.src != 'gateway') return e.src;
	return ((lang == 'pl') ? 'Brama operatora' : 'ISP gateway') + (e.d?.host ? ` (${e.d.host})` : '');
}

/* a fault that did not end, but of which nothing more can be known: "back
 * after ..." was sent for it */
function end_note(d, lang) {
	let pl = (lang == 'pl');
	if (d.no_data) return pl ? ' - brak dalszych pomiarów, nie wiadomo, jak się skończyło' : ' - no readings any more, how it ended is not known';
	return '';
}

/* the short codes in the events of an Internet outage: [ en, pl ] */
const WORD = {
	silent: { all: [ 'neither Internet nor TV', 'ani Internet, ani TV' ], wan: [ 'the Internet part (TV does arrive)', 'część internetowa (TV przychodzi)' ],
		tv: [ 'the TV part (the Internet does arrive)', 'część telewizyjna (Internet przychodzi)' ], some: [ 'a part of it', 'jego część' ] },
	dhcp: { noreply: [ 'the router asks to renew it, the ISP does not answer', 'router prosi o odnowienie, operator nie odpowiada' ],
		notry: [ 'the time to renew it passed, the router did not ask', 'minął czas odnowienia, a router nie poprosił' ],
		lost: [ 'lost - its time ran out', 'utracony - skończył się jego czas' ], ip: [ 'a different one than before', 'inny niż poprzednio' ],
		nak: [ 'the ISP refused to renew it', 'operator odmówił odnowienia' ] },
	who: { user: [ 'by hand', 'ręcznie' ], cron: [ 'by a scheduled task (cron)', 'przez zadanie z harmonogramu (cron)' ], script: [ 'by a script', 'przez skrypt' ],
		tester: [ 'by this monitor', 'przez ten monitor' ], netifd: [ 'by the router itself', 'przez sam router' ] },
	isp: { gw_mac: [ 'the device that answers as the gateway', 'urządzenie, które odpowiada jako brama' ], dhcp: [ 'the DHCP server', 'serwer DHCP' ],
		igmp: [ 'the device that asks about TV channels', 'urządzenie, które pyta o kanały TV' ], lldp: [ 'the name the device gives', 'nazwa podawana przez urządzenie' ],
		lp: [ 'the abilities of the port on the other side', 'możliwości portu po drugiej stronie' ], ttl: [ 'the distance to the TV source', 'odległość do źródła TV' ],
		hops: [ 'the route into the Internet', 'trasa do Internetu' ], ip: [ 'the kind of address', 'rodzaj adresu' ] },
	cfg: { openwrt: [ 'OpenWrt', 'OpenWrt' ], kernel: [ 'the kernel', 'jądro systemu' ], tester: [ 'ISP Tester', 'ISP Tester' ],
		pkgs: [ 'packages', 'pakiety' ], offload: [ 'offloading', 'offloading' ], file: [ 'settings', 'ustawienia' ] },
	fixed: { wan_restart: [ 'a restart of the WAN interface', 'restart interfejsu WAN' ], renew: [ 'a renewed address', 'odnowienie adresu' ],
		arp: [ 'asking for the gateway again', 'ponowne pytanie o bramę' ], vlan: [ 'putting the settings back', 'przywrócenie ustawień' ],
		state: [ 'putting the settings back', 'przywrócenie ustawień' ], port: [ 'switching the port off and on', 'wyłączenie i włączenie portu' ],
		self: [ 'itself', 'samo z siebie' ] },
	step: { arp: [ 'asked for the gateway again', 'ponowne pytanie o bramę' ], renew: [ 'asked for the address again', 'ponowna prośba o adres' ],
		state: [ 'put the port back as set', 'przywrócenie ustawień portu' ], restart: [ 'restarted the connection', 'ponowne uruchomienie połączenia' ],
		port: [ 'switched the port off and on', 'wyłączenie i włączenie portu' ] },
	loop: { back: [ 'the test frame came back', 'ramka testowa wróciła' ], lost: [ 'the test frame did not come back', 'ramka testowa nie wróciła' ],
		unsup: [ 'this port cannot do it', 'ten port tego nie potrafi' ], failed: [ 'could not be done', 'nie udało się wykonać' ] },
	offl: { offload: [ 'works without it, not with it', 'bez niego działa, z nim nie' ], same: [ 'no difference', 'bez różnicy' ],
		failed: [ 'could not be done', 'nie udało się wykonać' ] }
};

/* the causes of an outage (wancause.uc), short; the panel says what to do */
const GRADE = { P: [ 'confirmed', 'potwierdzone' ], PR: [ 'probable', 'prawdopodobne' ], N: [ 'undetermined', 'nieustalone' ] };
const CAUSE = {
	'': [ 'the signs fit no known cause', 'objawy nie pasują do żadnej znanej przyczyny' ],
	K1: [ 'no link to the ISP\'s device - cable or its power', 'brak łącza z urządzeniem operatora - kabel lub jego zasilanie' ],
	K2: [ 'the link to the ISP\'s device keeps dropping - cable, plug or power supply', 'łącze z urządzeniem operatora ciągle zanika - kabel, wtyk lub zasilacz' ],
	K3: [ 'damaged data on the cable to the ISP\'s device', 'uszkodzone dane na kablu do urządzenia operatora' ],
	K4: [ 'a broken pair in the cable to the ISP\'s device', 'niesprawna para w kablu do urządzenia operatora' ],
	K5: [ 'the port settings of the router and the ISP\'s device do not match', 'niezgodne ustawienia portu routera i urządzenia operatora' ],
	K6: [ 'several ports of the router lost their link at once - the router', 'kilka portów routera straciło łącze naraz - router' ],
	M1: [ 'nothing but single frames arrives - beyond the router\'s port', 'przychodzą tylko pojedyncze ramki - za portem routera' ],
	M2: [ 'nothing arrives - the ISP or the router\'s port', 'nic nie przychodzi - operator albo port routera' ],
	M3: [ 'nothing arrives, the router\'s port passed its test - beyond it', 'nic nie przychodzi, port routera przeszedł test - za portem routera' ],
	M4: [ 'the router\'s port failed its test', 'port routera nie przeszedł testu' ],
	M5: [ 'a computer on the ISP\'s cable got no connection either - the ISP', 'komputer na kablu operatora też nie ma łączności - operator' ],
	M6: [ 'a computer on the ISP\'s cable works - the router', 'komputer na kablu operatora działa - router' ],
	M7: [ 'the router stopped receiving on all ports', 'router przestał odbierać na wszystkich portach' ],
	M8: [ 'the router\'s network chip stopped sending', 'układ sieciowy routera przestał nadawać' ],
	M9: [ 'between the ISP\'s gateway and your home', 'między bramą operatora a domem' ],
	M10: [ 'the ISP\'s gateway or close to it', 'brama operatora lub jej otoczenie' ],
	M11: [ 'something was replaced or switched over at the ISP', 'u operatora coś wymieniono lub przełączono' ],
	T1: [ 'TV works, the ISP has lost the Internet session', 'TV działa, operator stracił sesję Internetu' ],
	T2: [ 'the ISP did not recognise the old session', 'operator nie rozpoznał starej sesji' ],
	T3: [ 'the ISP lost the Internet session after a fault of the whole line', 'operator stracił sesję Internetu po awarii całej linii' ],
	T4: [ 'the ISP\'s TV service', 'telewizja u operatora' ],
	T5: [ 'the router does not pass the TV channel on', 'router nie przekazuje kanału TV' ],
	T6: [ 'the line or a port is full during downloads', 'łącze lub port jest pełny podczas pobierania' ],
	T7: [ 'TV and Internet pause together - the line or the port towards the ISP', 'TV i Internet stają razem - linia lub port do operatora' ],
	T8: [ 'a VLAN is missing on the port towards the ISP - the router', 'na porcie operatora brakuje VLAN-u - router' ],
	L1: [ 'the ISP ignores renewals of the address', 'operator ignoruje odnowienia adresu' ],
	L2: [ 'the router did not renew its address in time', 'router nie odnowił adresu na czas' ],
	L3: [ 'the ISP gives no address', 'operator nie daje adresu' ],
	L4: [ 'the ISP keeps changing the address', 'operator ciągle zmienia adres' ],
	L5: [ 'a route of the old address stayed - the router', 'została trasa starego adresu - router' ],
	L6: [ 'the ISP\'s login page or a substitute network', 'strona logowania lub sieć zastępcza operatora' ],
	L7: [ 'the PPPoE login was refused', 'logowanie PPPoE odrzucone' ],
	L8: [ 'the ISP\'s PPPoE server does not answer', 'serwer PPPoE operatora nie odpowiada' ],
	L9: [ 'the ISP\'s gateway is on a home port - a loop or a wrong cable', 'brama operatora na porcie domowym - pętla lub zły kabel' ],
	L10: [ 'two devices with the MAC of the WAN port', 'dwa urządzenia z MAC-iem portu WAN' ],
	S1: [ 'the path ends inside the ISP\'s network', 'trasa urywa się w sieci operatora' ],
	S2: [ 'one test server only', 'tylko jeden serwer testowy' ],
	S3: [ 'the path ends beyond the ISP\'s network', 'trasa urywa się poza siecią operatora' ],
	S4: [ 'the ISP\'s network is overloaded at certain hours', 'sieć operatora przeciążona o stałych godzinach' ],
	S5: [ 'the own traffic fills the line', 'własny ruch zapełnia łącze' ],
	S6: [ 'large packets do not get through (MTU)', 'duże pakiety nie przechodzą (MTU)' ],
	S7: [ 'IPv6 does not work, IPv4 does', 'IPv6 nie działa, IPv4 działa' ],
	R1: [ 'the router\'s firewall rule for the home network is missing', 'brak reguły zapory routera dla sieci domowej' ],
	R2: [ 'long connections stop - probably offloading', 'długie połączenia stają - pewnie offloading' ],
	R3: [ 'offloading on this router', 'offloading na tym routerze' ],
	R4: [ 'the table of connections is full', 'tablica połączeń jest pełna' ],
	R5: [ 'the router\'s DNS service does not run', 'usługa DNS routera nie działa' ],
	R6: [ 'the DNS servers do not answer', 'serwery DNS nie odpowiadają' ],
	R7: [ 'the router\'s clock is wrong', 'zegar routera jest zły' ],
	R8: [ 'one device only', 'tylko jedno urządzenie' ],
	R9: [ 'the Wi-Fi', 'Wi-Fi' ],
	R10: [ 'the connection to the second router', 'połączenie z drugim routerem' ],
	R11: [ 'another device gives out addresses at home', 'inne urządzenie rozdaje adresy w domu' ],
	R12: [ 'no free addresses left for the devices', 'brak wolnych adresów dla urządzeń' ],
	R13: [ 'the router does not pass the devices\' traffic on, why is not known', 'router nie przekazuje ruchu urządzeń, nie wiadomo dlaczego' ]
};

function word(kind, code, lang) {
	return WORD[kind][code]?.[(lang == 'pl') ? 1 : 0] ?? ((lang == 'pl') ? 'nie wiadomo' : 'not known');
}

function event_text(e, lang) {
	let m = MSG[lang] ?? MSG.en, d = e.d ?? {}, f = m[e.type];
	if (e.type == 'stream_off' && d.unwatched) f = m.stream_unwatched;
	if (e.type == 'stream_off' && d.uplink) f = m.stream_uplink;
	if (e.type == 'stream_off' && d.svc) f = m.stream_svc;
	if (e.type == 'stream_start' && d.svc) f = m.stream_svc_start;
	if (e.type == 'link_up' && d.first) f = m.link_up_first;
	if (e.type == 'link_down' && d.boot) f = m.link_down_boot;
	if (e.type == 'wan_if_up' && d.first) f = m.wan_if_first;
	if (e.type == 'stream_stall' && d.zap) f = m.stream_stall_zap;
	if (e.type == 'stream_lost' && d.zap) f = m.stream_lost_zap;
	if (e.type == 'v6_if_up' && d.first) f = m.v6_if_first;
	/* "not responding" only when nothing came back: 1 of 2 pings lost was that too */
	if (e.type == 'target_fail' && d.loss != null && d.loss < 100) f = m.target_loss;
	if (e.type == 'dhcp_expired' && d.unk) f = m.dhcp_expired_unk;
	if (e.type == 'target_degraded' && d.one) f = m.target_one;
	/* (the outage of IPv6 alone became the whole Internet's: it is not back) */
	if (e.type == 'v6_up' && d.all_down) f = m.v6_all_down;
	if (e.type == 'v6_up' && d.no_data) return m.v6_gone;
	if ((e.type == 'v6_pd_back' || e.type == 'v6_route_back') && d.down) return sprintf(m.v6_down_goes_on, dur_txt(d.dur));
	/* (it ended because nothing answers at all any more) */
	if ((e.type == 'dns_ok' || e.type == 'dns_server_ok') && d.no_data && d.all_down) return m.dns_all_down;
	if (e.type == 'dns_ok' && d.no_data) return m.dns_quiet;
	if (match(e.type, /^sfp_.*_ok$/) && d.no_data) return sprintf(m.sfp_other, d.dev);
	if (!f) return e.type;
	switch (e.type) {
	case 'link_flap': return sprintf(d.down ? m.link_flap_down : f, d.dev);
	case 'link_down': return sprintf(f, d.dev);
	case 'link_up': return sprintf(f, d.dev, dur_txt(d.dur));
	case 'speed_change': return sprintf(f, d.dev, d.from, d.to);
	/* a chip without a CRC counter: nothing said about CRC (it read "CRC: 0") */
	case 'errors': return (d.crc == null) ? replace(sprintf(f, d.dev, d.err ?? 0, 0), / \((CRC: 0|0 CRC)\)/, '') : sprintf(f, d.dev, d.err ?? d.crc, d.crc);
	case 'drops': return d.room ? sprintf(m.drops_room, d.dev, d.n, d.room) : sprintf(f, d.dev, d.n);
	case 'ts_order': return sprintf(f, d.ch ?? d.grp ?? '?', d.n, d.dup ?? 0);
	case 'ts_maybe': return sprintf(f, d.ch ?? d.grp ?? '?', d.lo, d.hi, d.n);
	case 'df_rise': return sprintf(f, d.ch ?? d.grp ?? '?', d.df, d.min, d.usual);
	case 'link_standby': return sprintf(f, d.dev, d.n, tstamp(d.from), tstamp(d.to), d.max != null ? dur_txt(d.max) : '?');
	case 'port_pause': return sprintf(f, d.dev, d.rx ?? 0, d.tx ?? 0);
	case 'port_full': return sprintf(f, d.dev, d.pct ?? '?', d.speed ?? '?');
	case 'duplex_half': return sprintf(f, d.dev, d.speed ?? '?');
	case 'stream_jitter': return sprintf(f, d.ch ?? d.grp ?? '?', d.df ?? '?');
	case 'tr290': return sprintf(f, d.ch ?? d.grp ?? '?', d.prio ?? '?', d.pat ?? 0, d.pmt ?? 0, d.pcr_gap ?? 0) + (d.pcr_ac ? sprintf(m.tr290_ac, d.pcr_ac) : '');
	case 'cable_test': return sprintf(f, d.dev, d.unsup ? m.cable_unsup : join(', ', map(d.pairs ?? [], (x) => `${x.pair}: ${((lang == 'pl') ? CABLE_PL[x.code] : null) ?? x.code}${x.len != null ? ` (${x.len} m)` : ''}`)) || d.err || '?');
	case 'qdisc_drops': return sprintf(f, d.dev ?? e.src, d.kind ?? '?', d.n ?? 0);
	case 'autoneg_off': return sprintf(f, d.dev, d.speed ?? '?', d.duplex ?? '?');
	case 'speed_low': return sprintf(f, d.dev, d.speed ?? '?', d.expect ?? '?');
	case 'duplex_mismatch': return sprintf(f, d.dev, d.n ?? 0);
	case 'dev_missing': case 'dev_present': return sprintf(f, d.dev);
	case 'target_degraded': return (d.one ? sprintf(f, target_name(e, lang)) : sprintf(f, target_name(e, lang), d.loss, d.rtt ?? '-', d.jitter ?? '-')) + (d.others_ok ? m.target_lone : '');
	case 'target_fail': case 'target_loss': return sprintf(f, target_name(e, lang), d.loss ?? 100) + (d.others_ok ? m.target_lone : '');
	/* (read_s: the trouble was inside one reading, how long it lasted is not known) */
	case 'target_ok': return d.no_data ? sprintf(m.target_gone, target_name(e, lang))
		: d.read_s ? sprintf(m.target_ok_next, target_name(e, lang)) : sprintf(f, target_name(e, lang), dur_txt(d.dur));
	case 'wan_up': case 'stream_resume': case 'stream_lost': return sprintf(f, dur_txt(d.dur)) + end_note(d, lang);
	case 'stream_off': case 'stream_svc': return d.svc || e.type == 'stream_svc' ? sprintf(f, dur_txt(d.dur)) : d.uplink ? sprintf(f, d.uplink) : f;
	case 'wan_if_down': return sprintf(f, d.iface);
	case 'wan_if_up': return sprintf(f, d.iface, dur_txt(d.dur));
	case 'wan_reconnect': return sprintf(f, dur_txt(d.prev));
	case 'wan_ip_change': return sprintf(f, d.from, d.to);
	case 'log': return sprintf(f, d.prog, d.msg) + ((d.n > 1) ? ` (${d.n}x)` : '');
	case 'stream_dip': return sprintf(f, d.kbps);
	case 'copy_test': return sprintf(f, d.op == 'start' ? ((lang == 'pl') ? 'start' : 'started') : ((lang == 'pl') ? 'koniec' : 'over'));
	case 'out_loss': return sprintf(f, d.ch ?? d.grp ?? '?', d.port ?? '?', d.times ?? 1);
	case 'port_stall': return sprintf(f, d.ch ?? d.grp ?? '?', d.port ?? '?') + (d.expired
		? ((lang == 'pl') ? ' - z tego portu nie przyszedł raport IGMP, członkostwo wygasło' : ' - no IGMP report came from that port, its membership ran out') : '');
	case 'port_resume': return sprintf(f, d.ch ?? d.grp ?? '?', d.port ?? '?', dur_txt(d.dur));
	case 'ts_errors': {
		if (d.ask) return sprintf(m.ts_gap_ask, d.ch ? `${d.ch} (${d.grp})` : (d.grp ?? '?'), d.gap);
		let both = d.both ? ((lang == 'pl') ? ' - widziały oba routery: strata przed routerem głównym lub na jego wejściu' : ' - both routers saw it: lost before the main router or at its input') : '';
		/* only a pause (q_gap), nothing lost: it read "~0 packets lost (0 gaps)" */
		if (!(d.cc > 0) && !(d.tei > 0) && d.gap > 0) return sprintf(m.ts_gap, d.ch ? `${d.ch} (${d.grp})` : (d.grp ?? '?'), d.gap) + both;
		if (d.rtp > 0) return sprintf(m.ts_rtp, d.ch ? `${d.ch} (${d.grp})` : (d.grp ?? '?'), d.rtp, d.win) + both;
		return sprintf(f, d.ch ? `${d.ch} (${d.grp})` : (d.grp ?? '?'), max(d.lost, d.lo ?? 0), d.win, d.cc + (d.tei ?? 0)) + both;
	}
	case 'proxy_down': case 'proxy_up': case 'proxy_restart': return sprintf(f, d.name);
	case 'cpu_high': return sprintf(f, d.cpu, d.sirq);
	case 'mem_low': return sprintf(f, d.pct);
	case 'sfp_rx_drop': return sprintf(f, d.rx, d.base ?? '?');
	case 'sfp_los': case 'sfp_gone': return sprintf(f, d.dev);
	case 'sfp_alarm': return sprintf(f, join(', ', d.flags ?? []));
	case 'sfp_rx_drop_ok': return sprintf(f, d.rx ?? '?', dur_txt(d.dur));
	case 'sfp_los_ok': return sprintf(f, dur_txt(d.dur), d.rx ?? '?');
	case 'sfp_gone_ok': return sprintf(f, d.dev, dur_txt(d.dur));
	case 'sfp_alarm_ok': case 'cpu_high_ok': case 'mem_low_ok': case 'conntrack_full_ok':
		return sprintf(f, dur_txt(d.dur)) + end_note(d, lang);
	case 'igmp_noquery': return sprintf(f, dur_txt(d.silent), dur_txt(d.expected));
	case 'igmp_noanswer': return sprintf(f, d.ch ?? d.grp ?? '?');
	case 'join_slow': return sprintf(f, d.ch ?? d.grp ?? '?', sprintf('%.1f s', (d.ms ?? 0) / 1000.0));
	case 'igmp_foreign': return sprintf(f, d.ch ?? d.grp ?? '?', d.port ?? '?');
	case 'igmp_noquery_ok': return sprintf(f, dur_txt(d.dur));
	case 'igmp_querier': return sprintf(f, d.vlan ?? '?', querier_name(d.from, d.prev_addr, d.prev_port, lang), querier_name(d.to, d.addr, d.port, lang));
	case 'igmp_no_querier': return sprintf(f, d.vlan ?? '?');
	/* ("querier again after ...: snooping off" said the opposite) */
	case 'igmp_no_querier_ok': return (d.to == 'off') ? sprintf(m.igmp_no_querier_off, d.vlan ?? '?', dur_txt(d.dur)) : sprintf(f, d.vlan ?? '?', dur_txt(d.dur), querier_name(d.to, d.addr, d.port, lang));
	case 'conntrack_full': return sprintf(f, d.pct);
	/* what was picked ("TV froze"), and the note when there is one: without
	 * a note the message said only "Problem reported by user: -" */
	case 'user_mark': {
		let w = ((lang == 'pl') ? MARK_PL : MARK_EN)[d.what] ?? ((lang == 'pl') ? MARK_PL : MARK_EN).other;
		return sprintf(f, d.note ? `${w} - ${d.note}` : w);
	}
	case 'iptv_test': return sprintf(f, TV_WHAT[d.what]?.[(lang == 'pl') ? 1 : 0] ?? '?', tv_text(d, lang));
	case 'uplink_silent': return sprintf(f, d.dev ?? e.src, word('silent', (d.all || length(d.vl ?? []) > 1) ? 'all' : (d.vl?.[0] ?? 'some'), lang));
	/* (still: one part is back, the other is not) */
	case 'uplink_silent_ok': return sprintf(f, d.dev ?? e.src, dur_txt(d.dur)) + (length(d.still ?? [])
		? ((lang == 'pl') ? ' - nadal brakuje: ' : ' - still missing: ') + word('silent', length(d.still) > 1 ? 'all' : d.still[0], lang) : '');
	case 'wan_dhcp': return sprintf(f, word('dhcp', d.why, lang));
	case 'wan_restarted': return d.who ? sprintf(f, word('who', d.who, lang)) : replace(f, / - %s$/, '');
	case 'uplink_gap': return sprintf(f, d.dev ?? e.src, dur_txt(d.secs));
	case 'lan_noinet': return sprintf(f, d.tries ?? 0, d.hosts ?? 0) + ((d.who == 'wifi') ? ((lang == 'pl') ? ' - tylko przez Wi-Fi' : ' - on Wi-Fi only')
		: (d.who == 'behind') ? ((lang == 'pl') ? ' - tylko za drugim routerem' : ' - behind the second router only') : '');
	case 'lan_noinet_ok': return sprintf(d.all_down ? m.lan_noinet_all : f, dur_txt(d.dur));
	case 'outage_cause': {
		let i = (lang == 'pl') ? 1 : 0;
		return sprintf(f, (CAUSE[d.unknown ? '' : d.id] ?? CAUSE[''])[i]) + (GRADE[d.unknown ? '' : d.g] ? ` (${GRADE[d.g][i]})` : '') +
			((d.end && d.fixed_by) ? (i ? '; przywróciło: ' : '; brought back by: ') + word('fixed', d.fixed_by, lang) + (d.maybe ? (i ? ' (możliwe)' : ' (possibly)') : '') : '');
	}
	case 'isp_changed': return sprintf(f, join(', ', map(d.what ?? [], (x) => word('isp', x, lang))) || '?');
	case 'cfg_changed': return sprintf(f, join(', ', map(d.list ?? [], (x) => word('cfg', x.k, lang) + (x.n ? ` ${x.n}` : '') + (x.own ? ((lang == 'pl') ? ' (zmiana z testera)' : ' (by the tester)') : '') + ((x.from != null && x.to != null) ? ` ${x.from} -> ${x.to}` : ''))) || '?');
	case 'path_mtu': return sprintf(f, d.mtu ?? '?');
	case 'offload_stall': return sprintf(f, d.n ?? 0);
	case 'rogue_dhcp': return sprintf(f, d.port ?? '?');
	case 'wan_fix': return sprintf(f, word('step', d.step, lang), (d.ok == null) ? word('step', null, lang) : (d.ok && d.maybe)
		? ((lang == 'pl') ? 'Internet wrócił, ale może nie dzięki temu' : 'the Internet came back, perhaps not because of it') : d.ok
		? ((lang == 'pl') ? 'pomogło' : 'it helped') : ((lang == 'pl') ? 'nie pomogło' : 'it did not help'));
	case 'loop_test': return sprintf(f, d.dev ?? e.src, word('loop', d.res, lang)) + (d.healthy ? ((lang == 'pl') ? ' (na sprawnej linii, do porównania)' : ' (on a line that works, for comparison)') : '');
	case 'offload_test': return sprintf(f, word('offl', d.res, lang));
	case 'change_test': return sprintf(f, (d.op == 'end') ? ((lang == 'pl') ? 'koniec, wynik ' : 'over, result ') + (d.v ?? '?') : join(', ', map(d.list ?? [], (c) => `${c.id}${c.port ? ` ${c.port}` : ''} = ${c.value}`)));
	case 'net_sim': return sprintf(f, (d.op == 'end') ? ((lang == 'pl') ? 'koniec' : 'over') : (d.kind == 'port') ? ((lang == 'pl') ? 'port operatora wyłączony' : 'the port towards the ISP is off')
		: ((lang == 'pl') ? 'nic nie wchodzi z Internetu' : 'nothing gets in from the Internet'));
	case 'peer_lost': return sprintf(f, e.src);
	case 'peer_back': return sprintf(f, e.src, dur_txt(d.dur));
	case 'trace': return sprintf(f, d.host, d.first_bad
		? sprintf(lang == 'pl' ? 'straty od hopa %d (%s)' : 'loss starts at hop %d (%s)', d.first_bad, d.bad_ip ?? '?')
		: (lang == 'pl' ? 'bez strat do celu' : 'no loss to the destination'));
	case 'decoder_restart': return sprintf(f, e.src, dur_txt(d.dur), d.port ?? '?');
	case 'decoder_off': return sprintf(f, e.src, d.port ?? '?');
	case 'decoder_on': return sprintf(f, e.src, dur_txt(d.dur));
	case 'bufferbloat': return sprintf(f, d.add, d.load, d.dir == 'up' ? (lang == 'pl' ? 'wysyłanie' : 'upload') : (lang == 'pl' ? 'pobieranie' : 'download'));
	case 'bufferbloat_ok': return d.no_data ? sprintf(m.bloat_gone, d.max_add) : sprintf(f, dur_txt(d.dur), d.max_add);
	case 'v6_up': case 'v6_route_back': return sprintf(f, dur_txt(d.dur));
	case 'v6_if_down': case 'v6_no_route': return sprintf(f, d.iface);
	case 'v6_if_up': return sprintf(f, d.iface, dur_txt(d.dur));
	case 'v6_pd_lost': return sprintf(f, join(' ', d.prev ?? []) || '-');
	case 'v6_pd_back': return sprintf(f, dur_txt(d.dur), join(' ', d.prefix ?? []));
	case 'v6_pd_change': return sprintf(f, join(' ', d.from ?? []), join(' ', d.to ?? []));
	case 'dns_fail': return sprintf(f, d.pct, d.unans, d.fwd, d.win);
	case 'dns_ok': return sprintf(f, dur_txt(d.dur), d.max_pct);
	case 'dns_server_bad': return sprintf(f, e.src, d.bad, d.sent, dur_txt(d.win));
	case 'dns_server_ok': return d.no_data
		? sprintf((lang == 'pl') ? 'Serwer DNS %s: brak statystyk (usunięty z ustawień DNS lub statystyki wyłączone)'
			: 'DNS server %s: no statistics any more (removed from the DNS settings, or statistics off)', e.src)
		: sprintf(f, e.src);
	/* no boot time when /proc/uptime could not be read: localtime(null) is "now" */
	case 'router_reboot': return sprintf(f, (type(d.boot) == 'int') ? tstamp(d.boot) : '?');
	case 'collector_restart': return sprintf(f, d.why == 'hung'
		? (lang == 'pl' ? 'się zawiesił (watchdog)' : 'hung (watchdog)')
		: (lang == 'pl' ? 'nieoczekiwanie się zatrzymał' : 'stopped unexpectedly'));
	case 'ntp_sync': return sprintf(f, d.stratum ?? '?');
	case 'clock_step': return sprintf(f, (d.by > 0 ? '+' : '') + d.by);
	case 'maint_start': return sprintf(f, substr(tstamp(d.until), 11, 5), d.note || '-');
	case 'maint_end': return sprintf(f, dur_txt(d.dur));
	case 'dhcp_lease': return sprintf(f, e.src, d.ip, d.lease ? dur_txt(d.lease) : '?');
	case 'dhcp_new': return sprintf(f, e.src, d.ip);
	case 'dhcp_ip_change': return sprintf(f, e.src, d.from, d.to);
	case 'dhcp_nak': return sprintf(f, e.src);
	case 'dhcp_expired': case 'dhcp_expired_unk': return sprintf(f, e.src, d.ip);
	case 'dhcp_late': return sprintf(f, e.src, dur_txt(d.late));
	case 'data_gap': return sprintf(f, d.from ? tstamp(d.from) : '?', tstamp(d.to), dur_txt(d.len),
		(lang == 'pl' ? GAP_WHY_PL : GAP_WHY_EN)[d.why] ?? d.why);
	default: return f;
	}
}

/* the texts that name the channel themselves: it stood there twice */
const NAMES_CH = { ts_errors: 1, out_loss: 1, ts_order: 1, ts_maybe: 1, df_rise: 1, stream_jitter: 1, tr290: 1, port_stall: 1, port_resume: 1, igmp_noanswer: 1, join_slow: 1, igmp_foreign: 1 };

function event_msg(e, lang) {
	let s = event_text(e, lang), d = e.d ?? {};
	/* the channel(s) being watched, when known */
	/* (a change of channel that did not start: the new one, not the one left) */
	let ch = d.zap ? (d.to_ch ?? d.ch) : d.ch;
	if (e.area == 'iptv' && ch && !NAMES_CH[e.type]) s += ` [${ch}]`;
	if (d.still) s += (MSG[lang] ?? MSG.en).still;
	/* logged while the router was starting, or explained by a restart */
	if (d.boot === 1 && e.type != 'router_reboot' && e.type != 'link_down')
		s += (lang == 'pl') ? ' (start routera)' : ' (router start)';
	if (MAIN[d.main]) s += ` (${MAIN[d.main][(lang == 'pl') ? 1 : 0]})`;
	if (d.peer)
		s += (lang == 'pl') ? ` (router ${d.peer} się restartował - nie awaria)` : ` (router ${d.peer} was restarting - not a fault)`;
	/* whose freeze it was, by the IGMP messages on the ISP's port (iptv.uc stall_ev) */
	let who = (e.type == 'stream_stall') ? (d.who ?? d.mw) : null;
	/* (link: the router's port full or pausing is no cable - as the web UI says) */
	let why = (who == 'link') ? (d.who == 'link' ? d.link_why : d.mlink_why) : null;
	if (why == 'overflow' || why == 'pause') who = why;
	else if (why == 'test') who = 'ltest';
	let miss = (who == 'q_unsure') ? MISS[d.who ? d.miss : d.mmiss] : null;
	if (who && WHO[who]) s += ` (${WHO[who][(lang == 'pl') ? 1 : 0]}${miss ? ': ' + miss[(lang == 'pl') ? 1 : 0] : ''})`;
	/* received from the second router */
	if (e.host) s = `[${e.host}] ${s}`;
	return s;
}

/* the time of a samples.csv row: with its UTC offset. The collector's time
 * zone is not always the browser's (musl reads /etc/TZ once, a router may
 * have none set), and the export converts it to the browser's, as the
 * timeline export is */
function tstamp_off(t) {
	let lt = localtime(t);
	let off = int((timegm(lt) - t) / 60), a = (off < 0) ? -off : off;
	return tstamp(t) + sprintf('%s%02d:%02d', (off < 0) ? '-' : '+', int(a / 60), a % 60);
}

export { tstamp_off, tstamp, MSG, GAP_WHY_EN, GAP_WHY_PL, MARK_EN, MARK_PL, dur_txt, event_text, event_msg };
