// Tryb trackera (0.29.0): 1 tracker przez Bluetooth albo 2 trackery przez LoRa,
// i rozdzielone statusy łączności do kart na ekranie „Obroża GPS”, ekranie
// blokady i w diagnostyce.
//
// Zasada: aktywne połączenie Bluetooth z trackerem przy telefonie NIE oznacza
// komunikacji z obrożą psa. W trybie LoRa stan obroży wynika wyłącznie
// z pakietów radiowych od niej (wiek ostatniego pakietu, RSSI/SNR LoRa).
import '../l10n/l10n.dart';
import 'collar_link.dart';

/// Konfiguracja trackerów wybrana przez użytkownika.
enum TrackerSetup {
  /// Jeden tracker na psie połączony z telefonem przez Bluetooth.
  bluetooth('1 tracker · Bluetooth'),

  /// Tracker przy telefonie (Bluetooth) + tracker na psie (radio LoRa).
  lora('2 trackery · LoRa');

  const TrackerSetup(this._label);
  final String _label;
  String get label => tr(_label);
}

/// Jakość sygnału LoRa z RSSI i SNR ostatniego pakietu radiowego.
///
/// Progi dla presetu LongFast (SF11, 250 kHz): demodulacja do ok. −17,5 dB SNR.
/// SNR ≥ 0 dB – duży zapas; −10…0 dB – średni; poniżej −10 dB albo RSSI
/// poniżej −120 dBm – blisko granicy zasięgu.
enum LoraSignal {
  good('dobry'),
  fair('średni'),
  weak('słaby');

  const LoraSignal(this._label);
  final String _label;
  String get label => tr('sygnał {0}', [tr(_label)]);

  static LoraSignal? of(int? rssi, double? snr) {
    if (rssi == null && snr == null) return null;
    if ((snr != null && snr < -10) || (rssi != null && rssi < -120)) return weak;
    if ((snr != null && snr < 0) || (rssi != null && rssi < -105)) return fair;
    return good;
  }
}

/// Jedna linia statusu na karcie: tekst + poziom (kolor kropki).
class StatusLine {
  final String text;
  final IndicatorLevel level;

  /// Kod do CSV / testów (np. „bluetooth_utracony”, „lora_odzyskiwanie”).
  final String code;
  const StatusLine(this.text, this.level, this.code);
}

/// Statusy kart trackerów. Funkcje czyste względem [CollarLink] – do testów.
class TrackerStatus {
  /// Po tylu sekundach od ponownego połączenia / odezwania się LoRa nadal
  /// pokazujemy „odzyskiwanie”, dopóki nie przyjdzie świeża pozycja.
  static const recoveringSec = 30;

  /// Bluetooth z urządzeniem połączonym z telefonem (w trybie LoRa – tracker
  /// przy telefonie, w trybie Bluetooth – tracker psa).
  static StatusLine bluetooth(CollarLink c, {DateTime? now}) {
    final t = now ?? DateTime.now();
    switch (c.state) {
      case CollarState.off:
        return c.paired
            ? StatusLine(tr('Bluetooth · rozłączony'), IndicatorLevel.bad, 'bluetooth_rozlaczony')
            : StatusLine(tr('Bluetooth · brak trackera'), IndicatorLevel.na, 'bluetooth_brak');
      case CollarState.connecting:
        return StatusLine(tr('Bluetooth · łączenie…'), IndicatorLevel.warn, 'bluetooth_laczenie');
      case CollarState.lost:
        if (c.recovery.adapterOff) {
          return StatusLine(tr('Bluetooth wyłączony w telefonie'), IndicatorLevel.bad, 'bluetooth_wylaczony');
        }
        final lost = c.recovery.current?.lostAt;
        return StatusLine(
            lost == null
                ? tr('Utracono Bluetooth · odzyskiwanie…')
                : tr('Utracono Bluetooth {0} s temu · odzyskiwanie…', [t.difference(lost).inSeconds]),
            IndicatorLevel.bad,
            'bluetooth_utracony');
      case CollarState.connected:
        break;
    }
    final v = c.valkor;
    if (v != null && c.direct && !c.valkorDelivering(t)) {
      return StatusLine(tr('Bluetooth · połączony bez transmisji'), IndicatorLevel.warn, 'bluetooth_bez_transmisji');
    }
    final back = c.diag.lastReconnect, loss = c.diag.lastLoss;
    if (back != null && loss != null && back.at.isAfter(loss.at) && t.difference(back.at).inSeconds <= recoveringSec) {
      final f = c.dog?.fix;
      final freshSince = f != null && !f.historical && f.receivedAt.isAfter(back.at);
      if (c.direct && !freshSince) {
        return StatusLine(tr('Bluetooth · odzyskano, czekam na pozycję'), IndicatorLevel.warn, 'bluetooth_odzyskiwanie');
      }
    }
    return StatusLine(tr('Bluetooth · połączony'), IndicatorLevel.ok, 'bluetooth_polaczony');
  }

  /// Komunikacja LoRa z trackerem psa (tylko tryb dwóch trackerów).
  static StatusLine lora(CollarLink c, {DateTime? now}) {
    final t = now ?? DateTime.now();
    final dn = c.dogNode;
    if (dn == null || dn == c.myNode) {
      return StatusLine(tr('LoRa · wybierz tracker psa'), IndicatorLevel.na, 'lora_brak_trackera');
    }
    if (!c.connected) {
      // Bez Bluetooth z trackerem przy telefonie nic nie wiemy o radiu.
      return StatusLine(tr('LoRa · stan nieznany (brak Bluetooth z trackerem przy telefonie)'), IndicatorLevel.na, 'lora_nieznany');
    }
    final n = c.nodes[dn];
    final heard = n?.lastHeard;
    if (heard == null) return StatusLine(tr('LoRa · brak sygnału od psa'), IndicatorLevel.bad, 'lora_brak');
    final age = t.difference(heard).inMilliseconds / 1000;
    if (age > c.loraSilentLimitSec) {
      return StatusLine(tr('Utracono LoRa · cisza {0} s', [age.round()]), IndicatorLevel.bad, 'lora_utracona');
    }
    final rec = n!.loraRecoveredAt;
    final f = n.fix;
    if (rec != null && t.difference(rec).inSeconds <= recoveringSec && (f == null || f.historical || !f.receivedAt.isAfter(rec))) {
      return StatusLine(tr('LoRa · odzyskiwanie komunikacji'), IndicatorLevel.warn, 'lora_odzyskiwanie');
    }
    final cad = c.cadenceFor(source: FixSource.meshtastic);
    if (cad.known && age > cad.gapMinSec) {
      return StatusLine(tr('LoRa · opóźnienie {0} s', [age.round()]), IndicatorLevel.warn, 'lora_opoznienie');
    }
    return StatusLine(tr('LoRa · połączony'), IndicatorLevel.ok, 'lora_polaczony');
  }

  /// GPS trackera psa i aktualność pozycji.
  static StatusLine gps(CollarLink c, {DateTime? now}) {
    final t = now ?? DateTime.now();
    final link = c.status(now: t);
    final f = c.dog?.fix;
    String age(CollarFix x) => x.ageSec(t).round().toString();
    switch (link) {
      case DogLink.none:
        return StatusLine(tr('GPS · brak trackera'), IndicatorLevel.na, 'gps_brak_trackera');
      case DogLink.bluetoothOff:
      case DogLink.connecting:
      case DogLink.loraSilent:
      case DogLink.valkorSilent:
        return StatusLine(
            f == null ? tr('GPS · stan nieznany (brak łączności)') : tr('GPS · stan nieznany · ostatnia pozycja {0} s temu', [age(f)]),
            IndicatorLevel.na,
            'gps_nieznany');
      case DogLink.gnssLost:
        return StatusLine(tr('Brak GPS · tracker szuka satelitów'), IndicatorLevel.bad, 'gps_brak');
      case DogLink.waitingGps:
        return StatusLine(tr('Brak GPS · czekam na pierwszą pozycję'), IndicatorLevel.warn, 'gps_czekam');
      case DogLink.live:
        final acc = f?.accuracyM;
        return StatusLine(acc == null ? tr('GPS · pozycja na żywo') : tr('GPS · pozycja na żywo · ±{0} m', [acc.round()]),
            IndicatorLevel.ok, 'gps_na_zywo');
      case DogLink.delayed:
        return StatusLine(tr('GPS · pozycja opóźniona ({0} s)', [f == null ? '–' : age(f)]), IndicatorLevel.warn, 'gps_opozniona');
      case DogLink.stale:
      case DogLink.noData:
        // LoRa słychać, a pozycji brak – najczęściej tracker stracił fix
        // (Meshtastic nie wysyła pozycji bez fixu).
        final heardRecently = !c.direct && c.dog?.lastHeard != null && f != null && c.dog!.lastHeard!.isAfter(f.receivedAt);
        return StatusLine(
            f == null
                ? tr('Nieaktualna pozycja')
                : (heardRecently
                    ? tr('Nieaktualna pozycja ({0} s) · LoRa działa, możliwy brak GPS', [age(f)])
                    : tr('Nieaktualna pozycja ({0} s)', [age(f)])),
            IndicatorLevel.bad,
            'gps_nieaktualna');
    }
  }

  /// Wiek ostatniej pozycji psa (null = brak).
  static double? lastPositionAgeSec(CollarLink c, {DateTime? now}) {
    final f = c.dog?.fix;
    if (f == null) return null;
    return f.ageSec(now ?? DateTime.now());
  }

  /// Bateria trackera przy telefonie (tylko tryb LoRa; null = brak danych).
  static int? receiverBattery(CollarLink c) {
    final me = c.myNode;
    if (me == null) return null;
    return c.nodes[me]?.battery;
  }

  /// Bateria trackera psa (null = brak danych).
  static int? dogBattery(CollarLink c) => c.dog?.battery;

  /// Krótki status łącza do powiadomienia: „LoRa ●” / „Bluetooth ●”.
  static StatusLine link(CollarLink c, {DateTime? now}) =>
      c.setup == TrackerSetup.lora && !c.direct ? lora(c, now: now) : bluetooth(c, now: now);
}
