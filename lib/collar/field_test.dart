// Sesje testów terenowych (panel deweloperski): osobne okno czasu, liczniki
// od zera, podsumowanie i eksport CSV dla każdego testu.
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';

import '../app_version.dart';
import '../l10n/l10n.dart';
import 'collar_link.dart';
import 'distance_view.dart';
import '../gps/dog_stats.dart' show maxSegmentSpeedMs;
import '../gps/dog_track_builder.dart';
import '../gps/recorder.dart';
import 'fix_filter.dart' show FixFilter;

enum FieldTestKind {
  standstill('postoj', 'Test postoju'),
  distance('dokladnosc_odleglosci', 'Test dokładności odległości'),
  walk('spacer', 'Test spaceru'),
  dynamic('dynamiczny', 'Test dynamiczny'),
  bleRange('zasieg_bluetooth', 'Test zasięgu Bluetooth'),
  reconnect('utrata_i_odzyskanie', 'Test utraty i odzyskania połączenia'),
  background('praca_w_tle', 'Test pracy w tle'),
  battery('bateria', 'Test baterii');

  const FieldTestKind(this.code, this._label);
  final String code;
  final String _label;
  String get label => tr(_label);
}

/// Stan w chwili rozpoczęcia albo zakończenia testu.
class FieldTestSnapshot {
  final DateTime at;
  final int? batteryPct, batteryMv;

  /// 0.29.0: bateria trackera przy telefonie (tryb LoRa; null = tryb Bluetooth / brak danych).
  final int? receiverBatteryPct;
  final int reconnects, toBackground;
  const FieldTestSnapshot(this.at,
      {this.batteryPct, this.batteryMv, this.receiverBatteryPct, this.reconnects = 0, this.toBackground = 0});

  /// Napięcie z kanału Valkor należy do trackera połączonego przez Bluetooth –
  /// w trybie LoRa to tracker przy telefonie, nie obroża psa (do 0.28.x mylone).
  static FieldTestSnapshot of(CollarLink c, DateTime t) => FieldTestSnapshot(t,
      batteryPct: c.dog?.battery,
      batteryMv: c.direct ? (c.valkor?.batteryMv ?? c.valkor?.status?.batteryMv) : null,
      receiverBatteryPct: c.direct ? null : TrackerStatus.receiverBattery(c),
      reconnects: c.diag.reconnects,
      toBackground: AppState.instance.toBackground);
}

/// Podsumowanie testu.
class FieldTestSummary {
  final int freshPositions, rejected, historical;
  final double? meanRxSec, medianRxSec, maxGapSec, lossPct, meanAccuracyM, meanPhoneRssi, meanTrackerRssi;
  final int? batteryStartPct, batteryEndPct, batteryStartMv, batteryEndMv;
  final int reconnects, toBackground;

  /// 0.27.6: oczekiwanie od startu testu na pierwszą pozycję na żywo (s) –
  /// osobno, nie wlicza się do [maxGapSec].
  final double? initialWaitSec;

  /// Wpisy historii pominięte jako duplikaty (w oknie testu).
  final int historyDuplicates;

  /// Od utraty łączności (zdarzenie Bluetooth „utrata”) do pierwszej aktualnej pozycji (s).
  final List<double> lossToPositionSec;

  /// Czas od ponownego połączenia Bluetooth do pierwszej aktualnej pozycji (s).
  final List<double> recoverySec;
  final int valkorPackets, valkorLost;

  /// 0.29.0: rytm źródła i klasyfikacja odstępów odbioru w oknie testu.
  final Cadence cadence;
  final CadenceReport? cadenceReport;

  /// Dlaczego odsetka utraconych pakietów nie podajemy (null = podany).
  final String? lossNote;

  /// Telemetria radiowa: RSSI / SNR LoRa (tylko pakiety, które przeszły przez radio).
  final double? meanLoraRssi, minLoraRssi, meanSnr, minSnr;
  final int? receiverBatteryStartPct, receiverBatteryEndPct;

  /// Odrzucone pomiary wg powodu (kod → liczba).
  final Map<String, int> rejectedBy;
  const FieldTestSummary({
    this.cadence = Cadence.unknown,
    this.cadenceReport,
    this.lossNote,
    this.meanLoraRssi,
    this.minLoraRssi,
    this.meanSnr,
    this.minSnr,
    this.receiverBatteryStartPct,
    this.receiverBatteryEndPct,
    this.rejectedBy = const {},
    required this.freshPositions,
    required this.rejected,
    required this.historical,
    this.meanRxSec,
    this.medianRxSec,
    this.maxGapSec,
    this.lossPct,
    this.meanAccuracyM,
    this.meanPhoneRssi,
    this.meanTrackerRssi,
    this.batteryStartPct,
    this.batteryEndPct,
    this.batteryStartMv,
    this.batteryEndMv,
    required this.reconnects,
    required this.toBackground,
    this.initialWaitSec,
    this.historyDuplicates = 0,
    this.lossToPositionSec = const [],
    required this.recoverySec,
    required this.valkorPackets,
    required this.valkorLost,
  });

  List<(String, String)> rows() {
    String n(double? v, [int d = 2]) => v == null ? '–' : v.toStringAsFixed(d).replaceAll('.', ',');
    final cr = cadenceReport;
    final na = tr('niedostępne');
    return [
      (tr('Źródło pozycji'), cadence.path.label),
      (tr('Oczekiwany odstęp'), cadence.label),
      (tr('Świeże pozycje'), '$freshPositions'),
      (tr('Odstęp odbioru: średnia / mediana'), '${n(meanRxSec)} / ${n(medianRxSec)} s'),
      if (cr != null)
        (tr('Odstępy: zgodne z rytmem / opóźnione / przerwy'),
            cadence.known ? '${cr.onTime} / ${cr.delayed} / ${cr.gaps}' : tr('nie do oceny ({0})', [cr.unassessed])),
      (tr('Oczekiwanie na pierwszą pozycję'), initialWaitSec == null ? '–' : '${n(initialWaitSec, 1)} s'),
      (tr('Najdłuższa przerwa transmisji'), '${n(maxGapSec, 1)} s'),
      (tr('Utracone pakiety'), lossPct == null ? '$na${lossNote == null ? '' : ' – $lossNote'}' : '${n(lossPct)} % ($valkorLost / ${valkorPackets + valkorLost})'),
      (tr('Średnia dokładność GNSS'), meanAccuracyM == null ? '–' : '${n(meanAccuracyM)} m'),
      (tr('RSSI LoRa: śr. / min'), meanLoraRssi == null ? na : '${n(meanLoraRssi, 0)} / ${n(minLoraRssi, 0)} dBm'),
      (tr('SNR LoRa: śr. / min'), meanSnr == null ? na : '${n(meanSnr, 1)} / ${n(minSnr, 1)} dB'),
      (tr('RSSI Bluetooth: telefon / tracker'),
          '${meanPhoneRssi == null ? na : '${n(meanPhoneRssi, 0)} dBm'} / ${meanTrackerRssi == null ? na : '${n(meanTrackerRssi, 0)} dBm'}'),
      (tr('Bateria: początek → koniec'),
          '${batteryStartPct ?? '–'}% (${batteryStartMv ?? '–'} mV) → ${batteryEndPct ?? '–'}% (${batteryEndMv ?? '–'} mV)'),
      if (receiverBatteryStartPct != null || receiverBatteryEndPct != null)
        (tr('Bateria trackera przy telefonie'), '${receiverBatteryStartPct ?? '–'}% → ${receiverBatteryEndPct ?? '–'}%'),
      (tr('Ponowne połączenia'), '$reconnects'),
      (tr('Odzyskanie aktualnej pozycji po połączeniu'),
          recoverySec.isEmpty ? '–' : recoverySec.map((s) => '${n(s, 1)} s').join(', ')),
      (tr('Przejścia aplikacji do tła'), '$toBackground'),
      (tr('Odrzucone pomiary / historyczne'), '$rejected / $historical'),
      if (rejectedBy.isNotEmpty) (tr('Odrzucone wg powodu'), rejectedBy.entries.map((e) => '${e.key} ${e.value}').join(', ')),
      (tr('Duplikaty historii'), '$historyDuplicates'),
    ];
  }

  List<String> csvLines() {
    String n(num? v, [int d = 3]) => v == null ? '' : (v is int ? '$v' : v.toStringAsFixed(d));
    return [
      'podsumowanie_testu;swieze_pozycje;$freshPositions',
      'podsumowanie_testu;odstep_odbioru_sredni_s;${n(meanRxSec)}',
      'podsumowanie_testu;odstep_odbioru_mediana_s;${n(medianRxSec)}',
      // 0.27.6: bez początkowego oczekiwania na pozycję (osobny wiersz).
      'podsumowanie_testu;najdluzsza_przerwa_s;${n(maxGapSec)}',
      'podsumowanie_testu;oczekiwanie_na_pierwsza_pozycje_s;${n(initialWaitSec)}',
      'podsumowanie_testu;zrodlo_pozycji;${cadence.path.csv}',
      'podsumowanie_testu;oczekiwany_odstep_s;${n(cadence.expectedSec)}',
      'podsumowanie_testu;oczekiwany_odstep_podstawa;${cadence.basis.csv}',
      'podsumowanie_testu;prog_zgodny_z_rytmem_s;${cadence.known ? n(cadence.onTimeMaxSec) : ''}',
      'podsumowanie_testu;prog_przerwy_s;${cadence.known ? n(cadence.gapMinSec) : ''}',
      'podsumowanie_testu;odstepy_zgodne_z_rytmem;${cadenceReport?.onTime ?? ''}',
      'podsumowanie_testu;odstepy_opoznione;${cadenceReport?.delayed ?? ''}',
      'podsumowanie_testu;odstepy_przerwy;${cadenceReport?.gaps ?? ''}',
      'podsumowanie_testu;odstepy_nie_do_oceny;${cadenceReport?.unassessed ?? ''}',
      // 0.29.0: puste = nie da się wiarygodnie policzyć (LoRa/Meshtastic nie numeruje pakietów).
      'podsumowanie_testu;utracone_pakiety_proc;${lossPct == null ? 'niedostepne' : n(lossPct)}',
      if (lossNote != null) 'podsumowanie_testu;utracone_pakiety_uwaga;$lossNote',
      'podsumowanie_testu;lora_rssi_sredni_dbm;${n(meanLoraRssi, 1)}',
      'podsumowanie_testu;lora_rssi_min_dbm;${n(minLoraRssi, 0)}',
      'podsumowanie_testu;lora_snr_sredni_db;${n(meanSnr, 2)}',
      'podsumowanie_testu;lora_snr_min_db;${n(minSnr, 2)}',
      'podsumowanie_testu;bateria_odbiornika_start_proc;${n(receiverBatteryStartPct)}',
      'podsumowanie_testu;bateria_odbiornika_koniec_proc;${n(receiverBatteryEndPct)}',
      'podsumowanie_testu;odrzucone_wg_powodu;${rejectedBy.entries.map((e) => '${e.key}=${e.value}').join(',')}',
      'podsumowanie_testu;pakiety_valkor;$valkorPackets',
      'podsumowanie_testu;pakiety_valkor_utracone;$valkorLost',
      'podsumowanie_testu;dokladnosc_gnss_srednia_m;${n(meanAccuracyM)}',
      'podsumowanie_testu;rssi_telefon_sredni_dbm;${n(meanPhoneRssi, 1)}',
      'podsumowanie_testu;rssi_tracker_sredni_dbm;${n(meanTrackerRssi, 1)}',
      'podsumowanie_testu;bateria_start_proc;${n(batteryStartPct)}',
      'podsumowanie_testu;bateria_koniec_proc;${n(batteryEndPct)}',
      'podsumowanie_testu;bateria_start_mv;${n(batteryStartMv)}',
      'podsumowanie_testu;bateria_koniec_mv;${n(batteryEndMv)}',
      'podsumowanie_testu;ponowne_polaczenia;$reconnects',
      'podsumowanie_testu;czas_odzyskania_pozycji_s;${recoverySec.map((s) => s.toStringAsFixed(1)).join(',')}',
      'podsumowanie_testu;czas_odzyskania_pozycji_liczony_od;polaczenie_bluetooth',
      'podsumowanie_testu;od_utraty_do_pozycji_s;${lossToPositionSec.map((s) => s.toStringAsFixed(1)).join(',')}',
      'podsumowanie_testu;przejscia_do_tla;$toBackground',
      'podsumowanie_testu;pomiary_odrzucone;$rejected',
      'podsumowanie_testu;pomiary_historyczne;$historical',
      'podsumowanie_testu;historia_duplikaty;$historyDuplicates',
    ];
  }
}


/// Znacznik odległości referencyjnej (test dokładności): w chwili naciśnięcia
/// przycisku zapisujemy, co pokazywała aplikacja, i medianę odległości
/// z ostatnich [windowSec] s. Wartość referencyjna to pomiar użytkownika
/// (taśma, dalmierz, kroki) – aplikacja niczego nie przelicza.
class ReferenceMark {
  static const windowSec = 10;
  static const presets = [0, 5, 10, 20, 30, 50, 100];

  final DateTime at;
  final double refM;
  final String method;
  final String shownState, shownText;
  final double? shownM, uncertaintyM, medianRawM, medianFilteredM;
  final int samples;
  const ReferenceMark(this.at, this.refM,
      {this.method = '',
      required this.shownState,
      required this.shownText,
      this.shownM,
      this.uncertaintyM,
      this.medianRawM,
      this.medianFilteredM,
      this.samples = 0});

  static const csvHeader =
      'znacznik;czas_utc;odleglosc_referencyjna_m;metoda;wyswietlony_stan;wyswietlono;odleglosc_pokazana_m;niepewnosc_m;'
      'mediana_surowa_10s_m;mediana_filtr_10s_m;pomiary_10s;roznica_filtr_minus_referencja_m';

  String toCsv() {
    String n(double? v) => v == null ? '' : v.toStringAsFixed(2);
    final diff = medianFilteredM == null ? null : medianFilteredM! - refM;
    return 'znacznik;${at.toUtc().toIso8601String()};${n(refM)};${method.replaceAll(';', ',')};$shownState;'
        '${shownText.replaceAll(';', ',')};${n(shownM)};${n(uncertaintyM)};${n(medianRawM)};${n(medianFilteredM)};$samples;${n(diff)}';
  }
}

/// Jedna przerwa w pozycjach na żywo (test zasięgu / utraty połączenia).
class GapInfo {
  final DateTime from, to;

  /// Odległość pies–telefon: ostatnia przed przerwą i pierwsza po niej (m).
  final double? beforeM, afterM;
  const GapInfo(this.from, this.to, this.beforeM, this.afterM);
  double get sec => to.difference(from).inMilliseconds / 1000;
}

double? _median(Iterable<double> xs) {
  final v = xs.toList()..sort();
  return v.isEmpty ? null : v[v.length ~/ 2];
}

double? _maxOf(Iterable<double> xs) => xs.isEmpty ? null : xs.reduce(math.max);
double? _minOf(Iterable<double> xs) => xs.isEmpty ? null : xs.reduce(math.min);
double? _meanOf(Iterable<double> xs) => xs.isEmpty ? null : xs.reduce((a, b) => a + b) / xs.length;

/// Droga bez dryfu: odcinek liczy się dopiero, gdy punkt odsunie się od
/// ostatniego zaliczonego o więcej niż jego niepewność (co najmniej 3 m).
double _pathM(Iterable<(LatLng, double?)> pts) {
  const dist = Distance(roundResult: false);
  LatLng? anchor;
  var sum = 0.0;
  for (final (ll, acc) in pts) {
    if (anchor == null) {
      anchor = ll;
      continue;
    }
    final d = dist(anchor, ll);
    if (d > math.max(3.0, acc ?? 5)) {
      sum += d;
      anchor = ll;
    }
  }
  return sum;
}

/// Zasięg Bluetooth, przerwy i odzyskiwanie (test zasięgu, utraty połączenia).
class RangeStats {
  final double? currentM, maxWithTransmissionM;
  final double? lastBeforeLossM, firstRecoveredM, atReconnectM;
  final double? phoneRssiNow, phoneRssiMean, phoneRssiMin;
  final double? trackerRssiMean, trackerRssiMin;
  final List<GapInfo> gaps;

  /// Czas bez pozycji na żywo i szacowane brakujące pozycje (0.29.0: wg rytmu
  /// źródła – nadwyżka ponad oczekiwany odstęp w opóźnieniach i przerwach;
  /// do 0.28.x zakładano 1 Hz). [missingKnown] false = rytm nieznany.
  final double noPositionSec;
  final int missingLiveSeconds;
  final bool missingKnown;
  final double delaySec;
  final String historyState;
  const RangeStats({
    this.currentM,
    this.maxWithTransmissionM,
    this.lastBeforeLossM,
    this.firstRecoveredM,
    this.atReconnectM,
    this.phoneRssiNow,
    this.phoneRssiMean,
    this.phoneRssiMin,
    this.trackerRssiMean,
    this.trackerRssiMin,
    required this.gaps,
    required this.noPositionSec,
    required this.missingLiveSeconds,
    this.missingKnown = true,
    this.delaySec = 0,
    required this.historyState,
  });
}

/// Podsumowanie testu dynamicznego (bieg psa).
class DynamicStats {
  /// [dogPathM] – droga diagnostyczna (suma przesunięć większych niż
  /// niepewność, bez filtra postoju); [trainingPathM] – ten sam algorytm co
  /// dystans treningu, liczony tylko z pozycji tego testu.
  final double dogPathM, phonePathM;
  final double trainingPathM;
  final double? maxSpeedMs, meanMovingSpeedMs, maxFromPhoneM;

  /// 0.29.0: prędkość maks. z odcinków ≥ 3 s (jak w treningu) i czas bez
  /// danych (przerwy dłuższe niż próg rytmu – nie wiadomo, co pies robił).
  final double? maxSegmentSpeedMs;
  final double movingSec, stillSec, unknownSec;
  final int stillRejected;
  const DynamicStats(
      {required this.dogPathM,
      required this.phonePathM,
      this.trainingPathM = 0,
      this.maxSpeedMs,
      this.meanMovingSpeedMs,
      this.maxFromPhoneM,
      this.maxSegmentSpeedMs,
      required this.movingSec,
      required this.stillSec,
      this.unknownSec = 0,
      this.stillRejected = 0});
}

class FieldTest {
  final FieldTestKind kind;
  String name;
  String notes;
  DateTime startedAt;
  DateTime? endedAt;
  FieldTestSnapshot start;
  FieldTestSnapshot? end;

  /// Liczniki Valkor (telefon) na początku – utracone pakiety liczymy w oknie testu.
  int _packets0, _lost0;
  int? _packets1, _lost1;

  FieldTest(this.kind, this.start, {required this.name, this.notes = '', int packets0 = 0, int lost0 = 0})
      : startedAt = start.at,
        _packets0 = packets0,
        _lost0 = lost0;

  bool get running => endedAt == null;

  /// Znaczniki odległości referencyjnej (test dokładności).
  final List<ReferenceMark> marks = [];

  /// Liczniki firmware na początku testu (pozycje niewysłane na żywo, epoki
  /// GNSS bez fixa) – w teście liczymy przyrost.
  int? _fwSkipped0, _fwNoFix0, _fwOverwritten0, _fwLostInflight0;

  /// 0.27.6: liczniki firmware zamrożone w chwili zakończenia testu (spójny
  /// stan końcowy – eksport po zakończeniu nie dolicza późniejszych zdarzeń).
  int? _fwSkipped1, _fwNoFix1, _fwOverwritten1, _fwLostInflight1;
  int? _fwEnd(int? frozen, int? now) => running ? now : frozen;

  /// Pozycje i zdarzenia z okna testu.
  List<FixLogEntry> entries(CollarDiagnostics d, DateTime now) {
    final to = endedAt ?? now;
    return [for (final e in d.log) if (!e.receivedAt.isBefore(startedAt) && !e.receivedAt.isAfter(to)) e];
  }

  List<BleEvent> events(CollarDiagnostics d, DateTime now) {
    final to = endedAt ?? now;
    return [for (final e in d.bleEvents) if (!e.at.isBefore(startedAt) && !e.at.isAfter(to)) e];
  }

  static bool _fresh(FixLogEntry e) => (e.verdict == 'ok' || e.verdict == 'postoj') && !e.historical;

  /// Odstępy odbioru (s) między kolejnymi świeżymi pozycjami z tego samego źródła.
  static List<double> _rxIntervals(List<FixLogEntry> fresh) => [
        for (var i = 1; i < fresh.length; i++)
          if (fresh[i].source == fresh[i - 1].source) fresh[i].receivedAt.difference(fresh[i - 1].receivedAt).inMilliseconds / 1000
      ];

  /// Rytm transmisji w oknie testu (0.29.0). Valkor przez Bluetooth – wg trybu
  /// trackera; LoRa / Meshtastic – mediana odstępów w tym teście (a przy
  /// zbyt małej liczbie pozycji – rytm zmierzony w całej sesji).
  Cadence cadence(CollarLink c, {DateTime? now}) {
    final t = now ?? DateTime.now();
    final fresh = [for (final e in entries(c.diag, t)) if (_fresh(e)) e];
    final paths = <String, int>{};
    for (final e in fresh) {
      final p = e.positionPath;
      if (p != null) paths[p] = (paths[p] ?? 0) + 1;
    }
    PositionPath? path;
    if (paths.isNotEmpty) {
      final top = (paths.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).first.key;
      path = PositionPath.values.firstWhere((p) => p.csv == top, orElse: () => PositionPath.unknown);
    } else if (fresh.isNotEmpty) {
      // Wpisy sprzed 0.29.0: wg źródła pomiaru.
      path = fresh.last.source == 'meshtastic' ? (c.direct ? PositionPath.meshBluetooth : PositionPath.lora) : PositionPath.valkorBluetooth;
    }
    if (path == PositionPath.valkorBluetooth) {
      final cv = c.cadenceFor(source: FixSource.valkor);
      if (cv.known) return cv;
      return const Cadence(1, CadenceBasis.trackerMode, PositionPath.valkorBluetooth);
    }
    final m = Cadence.measuredSec(_rxIntervals(fresh));
    if (path != null && m != null) return Cadence(m, CadenceBasis.measured, path);
    final cs = c.cadenceFor(source: FixSource.meshtastic);
    return path == null ? cs : Cadence(cs.expectedSec, cs.basis, path);
  }

  FieldTestSummary summary(CollarLink c, {DateTime? now}) {
    final t = now ?? DateTime.now();
    final es = entries(c.diag, t);
    final fresh = [for (final e in es) if (_fresh(e)) e];
    final cad = cadence(c, now: t);
    // Odstępy odbioru między świeżymi pozycjami z tego samego źródła.
    final rx = _rxIntervals(fresh);
    final to = endedAt ?? t;
    var maxGap = rx.isEmpty ? null : rx.reduce(math.max);
    // Przerwa od ostatniej pozycji do końca testu też się liczy. Oczekiwanie od
    // startu na pierwszą pozycję – osobno (0.27.6; do 0.27.5 wliczane do
    // najdłuższej przerwy, a do „czasu bez pozycji” nie).
    double? head;
    if (fresh.isNotEmpty) {
      head = fresh.first.receivedAt.difference(startedAt).inMilliseconds / 1000;
      final tail = to.difference(fresh.last.receivedAt).inMilliseconds / 1000;
      maxGap = [maxGap ?? 0, tail].reduce(math.max);
    }
    double? mean(Iterable<num> v) => v.isEmpty ? null : v.fold<double>(0, (a, b) => a + b) / v.length;
    double? median(List<double> v) {
      if (v.isEmpty) return null;
      final s = [...v]..sort();
      return s[s.length ~/ 2];
    }

    final v = c.valkor;
    final packets = (_packets1 ?? v?.stats.packets ?? 0) - _packets0;
    final lost = (_lost1 ?? v?.stats.lost ?? 0) - _lost0;
    final recovery = <double>[], lossTo = <double>[];
    for (final ev in events(c.diag, t)) {
      if (ev.kind != BleEvent.connected && ev.kind != BleEvent.lost) continue;
      final first = fresh.where((e) => !e.receivedAt.isBefore(ev.at));
      if (first.isEmpty) continue;
      final sec = first.first.receivedAt.difference(ev.at).inMilliseconds / 1000;
      (ev.kind == BleEvent.connected ? recovery : lossTo).add(sec);
    }
    final endSnap = end ?? FieldTestSnapshot.of(c, t);
    // 0.29.0: utracone pakiety tylko z numeracji pakietów Valkor przez
    // Bluetooth. LoRa (Meshtastic) nie numeruje pozycji – „niedostępne”, nie 0%.
    final numbered = cad.path.numbered && v != null && packets + lost > 0;
    final lora = [for (final e in fresh) if (e.loraRssi != null) e];
    final rejectedBy = <String, int>{};
    for (final e in es) {
      if (e.verdict == 'ok' || e.verdict == 'postoj') continue;
      rejectedBy[e.verdict] = (rejectedBy[e.verdict] ?? 0) + 1;
    }
    return FieldTestSummary(
      cadence: cad,
      cadenceReport: CadenceReport.of(cad, rx),
      lossNote: numbered
          ? null
          : (cad.path == PositionPath.lora || cad.path == PositionPath.meshBluetooth
              ? tr('Meshtastic/LoRa nie numeruje pakietów z pozycją')
              : tr('brak numerowanych pakietów w oknie testu')),
      meanLoraRssi: mean([for (final e in lora) e.loraRssi!]),
      minLoraRssi: _minOf([for (final e in lora) e.loraRssi!.toDouble()]),
      meanSnr: mean([for (final e in lora) if (e.snr != null) e.snr!]),
      minSnr: _minOf([for (final e in lora) if (e.snr != null) e.snr!]),
      receiverBatteryStartPct: start.receiverBatteryPct,
      receiverBatteryEndPct: endSnap.receiverBatteryPct,
      rejectedBy: rejectedBy,
      freshPositions: fresh.length,
      rejected: es.where((e) => e.verdict != 'ok' && e.verdict != 'postoj').length,
      historical: es.where((e) => e.historical).length,
      meanRxSec: mean(rx),
      medianRxSec: median(rx),
      maxGapSec: maxGap,
      lossPct: numbered ? lost * 100 / (packets + lost) : null,
      meanAccuracyM: mean([for (final e in fresh) if (e.accuracyM != null) e.accuracyM!]),
      meanPhoneRssi: mean([for (final e in fresh) if (e.bleRssi != null) e.bleRssi!]),
      // RSSI Bluetooth zmierzone przez tracker – tylko pozycje przez Bluetooth (nie LoRa).
      meanTrackerRssi: mean([for (final e in fresh) if (e.trackerRssi != null && e.positionPath != PositionPath.lora.csv) e.trackerRssi!]),
      batteryStartPct: start.batteryPct,
      batteryEndPct: endSnap.batteryPct,
      batteryStartMv: start.batteryMv,
      batteryEndMv: endSnap.batteryMv,
      reconnects: endSnap.reconnects - start.reconnects,
      toBackground: endSnap.toBackground - start.toBackground,
      initialWaitSec: head,
      historyDuplicates: es.where((e) => e.historical && e.verdict == FixReject.duplicate.name).length,
      lossToPositionSec: lossTo,
      recoverySec: recovery,
      valkorPackets: packets < 0 ? 0 : packets,
      valkorLost: lost < 0 ? 0 : lost,
    );
  }

  /// Przerwy w pozycjach na żywo dłuższe niż [minSec] (z odległością przed i po).
  List<GapInfo> gaps(CollarDiagnostics d, DateTime now, {double minSec = 2}) {
    // Uwaga: [minSec] domyślnie 2 s (1 Hz); [range] podaje próg wg rytmu źródła.
    final fresh = [for (final e in entries(d, now)) if (_fresh(e)) e];
    double? m(FixLogEntry e) => e.filteredDistanceM ?? e.distanceM;
    final out = <GapInfo>[];
    for (var i = 1; i < fresh.length; i++) {
      final a = fresh[i - 1], b = fresh[i];
      if (b.receivedAt.difference(a.receivedAt).inMilliseconds / 1000 > minSec) {
        out.add(GapInfo(a.receivedAt, b.receivedAt, m(a), m(b)));
      }
    }
    final to = endedAt ?? now;
    if (fresh.isNotEmpty && to.difference(fresh.last.receivedAt).inMilliseconds / 1000 > minSec) {
      out.add(GapInfo(fresh.last.receivedAt, to, m(fresh.last), null));
    }
    return out;
  }

  RangeStats range(CollarLink c, {DateTime? now}) {
    final t = now ?? DateTime.now();
    final es = entries(c.diag, t);
    final fresh = [for (final e in es) if (_fresh(e)) e];
    double? m(FixLogEntry e) => e.filteredDistanceM ?? e.distanceM;
    // 0.29.0: przerwa = odstęp dłuższy niż zgodny z rytmem źródła (1 Hz: 2 s,
    // LoRa 5 s: 7,5 s); utrata = co najmniej 5 s i ponad próg przerwy rytmu.
    final cad = cadence(c, now: t);
    final gs = gaps(c.diag, t, minSec: cad.onTimeMaxSec);
    final rep = CadenceReport.of(cad, [for (final g in gs) g.sec]);
    // Utrata = przerwa ≥ próg; potwierdzone ponowne połączenie = zdarzenie Bluetooth „połączono”.
    final losses = gs.where((g) => g.sec > math.max(5.0, cad.gapMinSec)).toList();
    double? atReconnect;
    for (final ev in events(c.diag, t).reversed) {
      if (ev.kind != BleEvent.connected) continue;
      final first = fresh.where((e) => !e.receivedAt.isBefore(ev.at));
      if (first.isNotEmpty) atReconnect = m(first.first);
      break;
    }
    final phone = [for (final e in fresh) if (e.bleRssi != null) e.bleRssi!.toDouble()];
    final tracker = [for (final e in fresh) if (e.trackerRssi != null) e.trackerRssi!.toDouble()];
    final v = c.valkor;
    final hs = v == null
        ? 'brak_kanalu_valkor'
        : '${v.historySync.name}${v.historyExpectedLabel == null ? '' : ' ${v.historyReceivedThisSync}/${v.historyExpectedLabel}'}'
            '${v.historyComplete == null ? '' : (v.historyComplete! ? ' kompletna' : ' niekompletna')}';
    return RangeStats(
      currentM: fresh.isEmpty ? null : m(fresh.last),
      maxWithTransmissionM: _maxOf([for (final e in fresh) if (m(e) != null) m(e)!]),
      lastBeforeLossM: losses.isEmpty ? null : losses.last.beforeM,
      firstRecoveredM: losses.isEmpty ? null : losses.last.afterM,
      atReconnectM: atReconnect,
      phoneRssiNow: c.diag.bleRssi?.toDouble(),
      phoneRssiMean: _meanOf(phone),
      phoneRssiMin: _minOf(phone),
      trackerRssiMean: _meanOf(tracker),
      trackerRssiMin: _minOf(tracker),
      gaps: gs,
      noPositionSec: cad.known ? rep.noPositionSec + rep.delaySec : gs.fold(0.0, (a, g) => a + g.sec),
      missingLiveSeconds: rep.missedEstimate ?? 0,
      missingKnown: cad.known,
      delaySec: rep.delaySec,
      historyState: hs,
    );
  }

  DynamicStats dynamicStats(CollarLink c, {DateTime? now}) {
    final t = now ?? DateTime.now();
    final fresh = [for (final e in entries(c.diag, t)) if (_fresh(e)) e];
    final to = endedAt ?? t;
    final dog = _pathM([
      for (final e in fresh) (LatLng(e.filteredLat ?? e.lat, e.filteredLng ?? e.lng), e.dogSigmaM ?? e.accuracyM)
    ]);
    final ph = _pathM([
      for (final f in HandlerTrack.instance.fixes)
        if (f.gapSec == 0 && !f.at.isBefore(startedAt) && !f.at.isAfter(to)) (LatLng(f.lat, f.lng), f.accuracyM)
    ]);
    final speeds = [for (final e in fresh) if (e.speedMs != null) e.speedMs!];
    // 0.29.0: próg przerwy wg rytmu źródła. Do 0.28.x stałe 5 s – przy LoRa
    // co 5,01 s każdy odstęp był „przerwą” i czas ruchu/postoju wynosił 0.
    final cad = cadence(c, now: t);
    final gapLimit = math.max(5.0, cad.gapMinSec);
    const dist = Distance(roundResult: false);
    var moving = 0.0, still = 0.0, unknown = 0.0;
    double? maxSeg;
    for (var i = 1; i < fresh.length; i++) {
      final a = fresh[i - 1], b = fresh[i];
      final dt = b.receivedAt.difference(a.receivedAt).inMilliseconds / 1000;
      if (dt > gapLimit) {
        unknown += dt; // przerwa – nie wiadomo, co pies robił
        continue;
      }
      // Prędkość z odbiornika, a gdy jej brak (Meshtastic bez pola prędkości) –
      // z przesunięcia, tylko gdy większe niż niepewność (inaczej to dryf).
      final ft = (b.fixAt ?? b.receivedAt).difference(a.fixAt ?? a.receivedAt).inMilliseconds / 1000;
      final d = dist(LatLng(a.lat, a.lng), LatLng(b.lat, b.lng));
      // Różnica dwóch pomiarów z niepewnością σ ma rozrzut ~1,4 σ – próg 1,5 × dokładność.
      final r = math.max(FixFilter.minMoveM, 1.5 * math.max(a.accuracyM ?? 8, b.accuracyM ?? 8));
      final derived = ft > 0 && d > r ? d / ft : 0.0;
      if (ft >= 3 && d > r) maxSeg = math.max(maxSeg ?? 0, d / ft);
      if ((b.speedMs ?? derived) >= 0.5) {
        moving += dt;
      } else {
        still += dt;
      }
    }
    // Dystans treningowy tylko z pozycji tego testu (ten sam algorytm co trening).
    final b = DogTrackBuilder(gapSec: math.max(gapLimit, c.valkorLimits.trackGapSec))..nominalIntervalSec = cad.expectedSec ?? 1;
    final t0 = fresh.isEmpty ? null : fresh.first.fixAt ?? fresh.first.receivedAt;
    for (final e in fresh) {
      final at = e.fixAt ?? e.receivedAt;
      b.add(DogSample(at, at.difference(t0!).inMilliseconds / 1000, 0, e.lat, e.lng,
          speedMs: e.speedMs,
          accuracyM: e.dogSigmaM ?? e.accuracyM,
          source: e.source == 'meshtastic' ? FixSource.meshtastic : FixSource.valkor,
          trusted: e.trusted ?? true,
          weak: e.gnssState == 'slaba_jakosc',
          correction: e.correction ?? false,
          trackerStill: e.stationaryFlag));
    }
    return DynamicStats(
      dogPathM: dog,
      phonePathM: ph,
      trainingPathM: b.meters,
      maxSegmentSpeedMs: maxSeg,
      unknownSec: unknown,
      stillRejected: b.stillRejected,
      maxSpeedMs: _maxOf(speeds),
      meanMovingSpeedMs: _meanOf(speeds.where((v) => v >= 0.5)),
      maxFromPhoneM: _maxOf([for (final e in fresh) if ((e.filteredDistanceM ?? e.distanceM) != null) e.filteredDistanceM ?? e.distanceM!]),
      movingSec: moving,
      stillSec: still,
    );
  }

  /// 0.27.6: ostatnia przerwa w łączności i jej pokrycie historią.
  static List<(String, String)> historyGapRows(CollarLink c) {
    final g = c.valkor?.historyCoverage.lastClosed;
    if (g == null) return const [];
    final r = g.report();
    String mmss(double s) => '${s ~/ 60} min ${(s % 60).round()} s';
    String hm(DateTime d) {
      final l = d.toLocal();
      return '${l.hour}:${l.minute.toString().padLeft(2, '0')}:${l.second.toString().padLeft(2, '0')}';
    }
    final rr = r.recoveredRange;
    return [
      (tr('Ostatnia przerwa w łączności'), r.gapSec == null ? '–' : mmss(r.gapSec!)),
      (tr('Odzyskany zakres'), rr == null ? tr('brak wpisów') : '${hm(rr.$1)}–${hm(rr.$2)} (${mmss(r.coveredSec)})'),
      (tr('Nieodzyskane'), r.unrecoveredSec <= 0 ? '0 s' : '${mmss(r.unrecoveredSec)}${r.lostAtStartCause == 'nadpisanie' ? tr(' (początek nadpisany)') : ''}'),
      (tr('Nadpisane wpisy'), '${g.overwritten}'),
      (tr('Odzyskano z przerwy'), r.percent == null ? '–' : '${r.percent!.toStringAsFixed(0)}%'),
    ];
  }

  /// Wiersze panelu zależne od rodzaju testu (etykieta, wartość).
  List<(String, String)> extraRows(CollarLink c, {DateTime? now}) {
    final t = now ?? DateTime.now();
    String n(double? v, [int d = 1]) => v == null ? '–' : v.toStringAsFixed(d).replaceAll('.', ',');
    String m(double? v) => v == null ? '–' : '${n(v, 0)} m';
    final r = range(c, now: t);
    final cad = cadence(c, now: t);
    final rows = <(String, String)>[
      (tr('Czas bez pozycji na żywo (ponad rytm)'), '${n(r.noPositionSec)} s'),
      (tr('Szacowane brakujące pozycje'), r.missingKnown ? tr('{0} (rytm {1})', [r.missingLiveSeconds, cad.label]) : tr('nie do oceny – rytm nieznany')),
    ];
    switch (kind) {
      case FieldTestKind.bleRange:
      case FieldTestKind.reconnect:
        rows.addAll([
          (tr('Odległość teraz'), m(r.currentM)),
          (tr('Największa odległość z transmisją'), m(r.maxWithTransmissionM)),
          (tr('Ostatnia odległość przed utratą'), m(r.lastBeforeLossM)),
          (tr('Pierwsza pozycja po utracie'), m(r.firstRecoveredM)),
          (tr('Przy potwierdzonym połączeniu'), m(r.atReconnectM)),
          (tr('RSSI telefon: teraz / śr. / min'),
              '${n(r.phoneRssiNow, 0)} / ${n(r.phoneRssiMean, 0)} / ${n(r.phoneRssiMin, 0)} dBm'),
          (tr('RSSI tracker: śr. / min'),
              r.trackerRssiMean == null ? tr('niedostępne') : '${n(r.trackerRssiMean, 0)} / ${n(r.trackerRssiMin, 0)} dBm'),
          (tr('Przerwy'), r.gaps.isEmpty ? '–' : r.gaps.map((g) => '${n(g.sec)} s').join(', ')),
          (tr('Historia'), r.historyState),
          ...historyGapRows(c),
        ]);
      case FieldTestKind.dynamic:
        final d = dynamicStats(c, now: t);
        rows.addAll([
          (tr('Droga psa / telefonu'), '${m(d.dogPathM)} / ${m(d.phonePathM)}'),
          (tr('Dystans treningowy tego testu'), m(d.trainingPathM)),
          (tr('Prędkość maks. / średnia w ruchu'), '${n(d.maxSpeedMs)} / ${n(d.meanMovingSpeedMs)} m/s'),
          (tr('Prędkość maks. z odcinków ≥ 3 s'), '${n(d.maxSegmentSpeedMs)} m/s'),
          (tr('Największa odległość od telefonu'), m(d.maxFromPhoneM)),
          (tr('Czas ruchu / postoju / bez danych'), '${n(d.movingSec, 0)} / ${n(d.stillSec, 0)} / ${n(d.unknownSec, 0)} s'),
        ]);
      case FieldTestKind.standstill:
      case FieldTestKind.walk:
      case FieldTestKind.background:
        final d = dynamicStats(c, now: t);
        rows.addAll([
          (tr('Droga diagnostyczna (bez filtra postoju)'), m(d.dogPathM)),
          (tr('Dystans treningowy tego testu'), m(d.trainingPathM)),
          (tr('Czas ruchu / postoju / bez danych'), '${n(d.movingSec, 0)} / ${n(d.stillSec, 0)} / ${n(d.unknownSec, 0)} s'),
        ]);
      case FieldTestKind.distance:
        for (final k in marks.reversed.take(8)) {
          rows.add((
            tr('Ref. {0} m ({1})', [n(k.refM, k.refM % 1 == 0 ? 0 : 1), '${k.at.hour}:${k.at.minute.toString().padLeft(2, '0')}:${k.at.second.toString().padLeft(2, '0')}']),
            '${k.shownText} · ${tr('mediana {0}', [m(k.medianFilteredM)])}'
          ));
        }
      default:
        break;
    }
    return rows;
  }

  /// Zapisuje znacznik odległości referencyjnej [refM] (m) z tym, co aplikacja pokazuje teraz.
  ReferenceMark mark(CollarLink c, double refM, {String method = '', DateTime? now}) {
    final t = now ?? DateTime.now();
    final v = DistanceView.of(c, CollarLink.activeDog(), now: t);
    final from = t.subtract(const Duration(seconds: ReferenceMark.windowSec));
    final recent = [
      for (final e in entries(c.diag, t))
        if (_fresh(e) && !e.receivedAt.isBefore(from)) e
    ];
    final r = ReferenceMark(t, refM,
        method: method,
        shownState: v.csv,
        shownText: v.text,
        shownM: v.m,
        uncertaintyM: v.uncertaintyM,
        medianRawM: _median([for (final e in recent) if (e.distanceM != null) e.distanceM!]),
        medianFilteredM: _median([for (final e in recent) if (e.filteredDistanceM != null) e.filteredDistanceM!]),
        samples: recent.length);
    marks.add(r);
    return r;
  }

  /// Przyrost licznika firmware w oknie testu (null = firmware go nie podaje).
  int? _fwDelta(int? start, int? now) => start == null || now == null ? null : math.max(0, now - start);

  /// Wersja układu CSV (0.27.6: 2 – czasy w UTC, osobne oczekiwanie na
  /// pierwszą pozycję; 0.29.0: 3 – rytm wg źródła zamiast 1 Hz, telemetria LoRa,
  /// dystans treningowy testu osobno od całej sesji).
  static const csvSchema = 3;

  /// CSV tego testu: opis, podsumowanie, pozycje z okna testu, zdarzenia Bluetooth i liczniki Valkor.
  String csv(CollarLink c, {DateTime? now}) {
    final t = now ?? DateTime.now();
    String clean(String s) => s.replaceAll(';', ',').replaceAll('\n', ' ');
    final v = c.valkor;
    final off = t.timeZoneOffset;
    final tz = '${off.isNegative ? '-' : '+'}${off.inHours.abs().toString().padLeft(2, '0')}:${(off.inMinutes.abs() % 60).toString().padLeft(2, '0')}';
    return [
      // 0.27.6: wersja schematu, strefa czasowa i zakresy liczników.
      'csv;schemat;$csvSchema',
      'csv;czas;wszystkie znaczniki czasu w UTC (ISO 8601 z Z); strefa telefonu $tz',
      'csv;zakresy;podsumowanie_testu i liczniki_testu = okno testu (start-koniec); valkor_sesja = od połączenia z trackerem w tej sesji aplikacji; fw_* bez liczniki_testu = od uruchomienia trackera; trening = cala sesja treningowa (nie tylko ten test)',
      'test;tryb_trackera;${c.setup.name}',
      'test;nazwa;${clean(name)}',
      'test;rodzaj;${kind.code}',
      'test;start_utc;${startedAt.toUtc().toIso8601String()}',
      'test;koniec_utc;${(endedAt ?? t).toUtc().toIso8601String()}',
      'test;trwa;${running ? 1 : 0}',
      'test;warunki;${clean(notes)}',
      'aplikacja;wersja;$appVersion',
      'aplikacja;kompilacja;$appBuildId',
      'valkor;firmware;${v?.firmware ?? ''}',
      'valkor;protokol;${v?.protocol ?? ''}',
      'valkor;tryb;${v?.deviceMode?.name ?? ''}',
      'bluetooth;mtu;${c.diag.mtu ?? ''}',
      ...summary(c, now: t).csvLines(),
      ..._extraCsv(c, t),
      '',
      FixLogEntry.csvHeader,
      for (final e in entries(c.diag, t)) e.toCsv(),
      '',
      'zdarzenie_bluetooth;czas;szczegoly',
      for (final e in events(c.diag, t)) '${e.kind};${e.at.toUtc().toIso8601String()};${clean(e.detail ?? '')}',
      ...?v?.csvLines(),
      ...c.recovery.csvLines(),
    ].join('\n');
  }

  List<String> _extraCsv(CollarLink c, DateTime t) {
    String n(num? v, [int d = 1]) => v == null ? '' : (v is int ? '$v' : v.toStringAsFixed(d));
    final r = range(c, now: t);
    final dy = dynamicStats(c, now: t);
    final v = c.valkor;
    final hist = [for (final e in entries(c.diag, t)) if (e.historical) e];
    return [
      // Osobno: utracone pakiety protokołu (luki w numeracji) i brak pozycji
      // (tracker nic nie wysłał, np. brak fixa albo brak zasięgu Bluetooth).
      'liczniki_testu;utracone_pakiety_protokolu;${summary(c, now: t).valkorLost}',
      'liczniki_testu;czas_bez_pozycji_na_zywo_s;${n(r.noPositionSec)}',
      // 0.29.0: wg rytmu źródła (do schematu 2: „brakujace_pozycje_na_zywo_1hz” i „przerwy_ponad_2s”).
      'liczniki_testu;brakujace_pozycje_szacowane;${r.missingKnown ? r.missingLiveSeconds : 'niedostepne'}',
      'liczniki_testu;czas_opoznien_ponad_rytm_s;${n(r.delaySec)}',
      'liczniki_testu;przerwy_ponad_rytm;${r.gaps.length}',
      'liczniki_testu;fw_pomiary_niewyslane_na_zywo;${_fwDelta(_fwSkipped0, _fwEnd(_fwSkipped1, v?.perf?.fixesSkipped)) ?? 'niedostepne'}',
      'liczniki_testu;fw_epoki_gnss_bez_fixa;${_fwDelta(_fwNoFix0, _fwEnd(_fwNoFix1, v?.gnssStats?.epochsNoFix)) ?? 'niedostepne'}',
      ..._fixIdCheck(c, t),
      'liczniki_testu;historia_odebrana;${hist.length}',
      'liczniki_testu;historia_przyjeta;${hist.where((e) => e.verdict == 'ok' || e.verdict == 'postoj').length}',
      'liczniki_testu;historia_odrzucona;${hist.where((e) => e.verdict != 'ok' && e.verdict != 'postoj').length}',
      'liczniki_testu;historia_duplikaty;${hist.where((e) => e.verdict == 'duplicate').length}',
      // Nieodzyskana historia: wpisy nadpisane w pełnym buforze trackera (firmware 0.1.2+).
      'liczniki_testu;fw_historia_nadpisana;${_fwDelta(_fwOverwritten0, _fwEnd(_fwOverwritten1, v?.gnssStats?.historyOverwritten)) ?? 'niedostepne'}',
      'liczniki_testu;fw_historia_w_drodze_nadpisana;${_fwDelta(_fwLostInflight0, _fwEnd(_fwLostInflight1, v?.trackerLink?.historyLostInflight)) ?? 'niedostepne'}',
      'zasieg;odleglosc_teraz_m;${n(r.currentM)}',
      'zasieg;max_odleglosc_z_transmisja_m;${n(r.maxWithTransmissionM)}',
      'zasieg;ostatnia_odleglosc_przed_utrata_m;${n(r.lastBeforeLossM)}',
      'zasieg;odleglosc_pierwszej_pozycji_po_utracie_m;${n(r.firstRecoveredM)}',
      'zasieg;odleglosc_przy_potwierdzonym_polaczeniu_m;${n(r.atReconnectM)}',
      'zasieg;rssi_telefon_teraz_dbm;${n(r.phoneRssiNow, 0)}',
      'zasieg;rssi_telefon_sr_dbm;${n(r.phoneRssiMean)}',
      'zasieg;rssi_telefon_min_dbm;${n(r.phoneRssiMin, 0)}',
      'zasieg;rssi_tracker_sr_dbm;${r.trackerRssiMean == null ? 'niedostepne' : n(r.trackerRssiMean)}',
      'zasieg;rssi_tracker_min_dbm;${r.trackerRssiMin == null ? 'niedostepne' : n(r.trackerRssiMin, 0)}',
      'zasieg;przerwy_s;${r.gaps.map((g) => g.sec.toStringAsFixed(1)).join(',')}',
      'zasieg;historia;${r.historyState}',
      'dynamiczny;droga_psa_m;${n(dy.dogPathM)}',
      'dynamiczny;droga_telefonu_m;${n(dy.phonePathM)}',
      'dynamiczny;max_predkosc_m_s;${n(dy.maxSpeedMs, 2)}',
      // 0.27.4: te same liczby co podsumowanie treningu (jedna definicja). Wiersze wyżej
      // „droga_psa_m” i „max_predkosc_m_s” to surowe wartości testu: suma wszystkich świeżych
      // pozycji i chwilowa prędkość GNSS – zostają dla porównania ze starszymi CSV.
      'dynamiczny;max_predkosc_gnss_chwilowa_m_s;${n(dy.maxSpeedMs, 2)}',
      'trening;dystans_psa_m;${n(TrackRecorder.instance.dogMeters)}',
      'trening;max_predkosc_odcinek_3s_m_s;${n(maxSegmentSpeedMs(TrackRecorder.instance.dogSegments), 2)}',
      'trening;postoj_odrzucone_przesuniecia;${TrackRecorder.instance.dogTrack.stillRejected}',
      'trening;niemozliwe_skoki;${TrackRecorder.instance.dogTrack.jumps}',
      'trening;postoj_odrzucone_doppler;${TrackRecorder.instance.dogTrack.stillDopplerRejected}',
      'trening;przesuniecia_po_przerwie;${TrackRecorder.instance.dogTrack.gapShifts}',
      'trening;przesuniecia_po_przerwie_podejrzane;${TrackRecorder.instance.dogTrack.gapShiftsSuspicious}',
      'trening;przesuniecie_po_przerwie_max_m;${TrackRecorder.instance.dogTrack.gapShiftMaxM.toStringAsFixed(1)}',
      'trening;przebudowy_po_historii;${TrackRecorder.instance.dogTrack.rebuilds}',
      'test;dystans_treningowy_tego_testu_m;${n(dy.trainingPathM)}',
      'test;droga_diagnostyczna_bez_filtra_postoju_m;${n(dy.dogPathM)}',
      'test;postoj_odrzucone_przesuniecia;${dy.stillRejected}',
      'test;max_predkosc_odcinek_3s_m_s;${n(dy.maxSegmentSpeedMs, 2)}',
      'test;czas_bez_danych_s;${n(dy.unknownSec)}',
      'dynamiczny;srednia_predkosc_w_ruchu_m_s;${n(dy.meanMovingSpeedMs, 2)}',
      'dynamiczny;max_odleglosc_od_telefonu_m;${n(dy.maxFromPhoneM)}',
      'dynamiczny;czas_ruchu_s;${n(dy.movingSec)}',
      'dynamiczny;czas_postoju_s;${n(dy.stillSec)}',
      if (marks.isNotEmpty) ...['', ReferenceMark.csvHeader, for (final m in marks) m.toCsv()],
    ];
  }

  /// Zgodność numeru pomiaru (fix_id) z epokami GNSS: przyrost numeru między
  /// pierwszą a ostatnią pozycją na żywo w teście a czas pomiarów (1 Hz).
  List<String> _fixIdCheck(CollarLink c, DateTime t) {
    final live = [
      for (final e in entries(c.diag, t))
        if (_fresh(e) && e.fixId != null && e.fixId! > 0 && e.fixAt != null) e
    ];
    if (live.length < 2) return const ['liczniki_testu;fix_id_przyrost;', 'liczniki_testu;fix_id_epoki_oczekiwane_1hz;'];
    var delta = live.last.fixId! - live.first.fixId!;
    if (delta < 0) delta += 0xFFFF;
    final sec = live.last.fixAt!.difference(live.first.fixAt!).inMilliseconds / 1000;
    return ['liczniki_testu;fix_id_przyrost;$delta', 'liczniki_testu;fix_id_epoki_oczekiwane_1hz;${sec.round()}'];
  }

  void _freeze(CollarLink c, DateTime t) {
    endedAt = t;
    _fwSkipped1 = c.valkor?.perf?.fixesSkipped;
    _fwNoFix1 = c.valkor?.gnssStats?.epochsNoFix;
    _fwOverwritten1 = c.valkor?.gnssStats?.historyOverwritten;
    _fwLostInflight1 = c.valkor?.trackerLink?.historyLostInflight;
    end = FieldTestSnapshot.of(c, t);
    _packets1 = c.valkor?.stats.packets;
    _lost1 = c.valkor?.stats.lost;
  }

  void _fwBaseline(CollarLink c) {
    _fwSkipped0 = c.valkor?.perf?.fixesSkipped;
    _fwNoFix0 = c.valkor?.gnssStats?.epochsNoFix;
    _fwOverwritten0 = c.valkor?.gnssStats?.historyOverwritten;
    _fwLostInflight0 = c.valkor?.trackerLink?.historyLostInflight;
  }

  void _restart(CollarLink c, DateTime t) {
    _fwBaseline(c);
    marks.clear();
    startedAt = t;
    start = FieldTestSnapshot.of(c, t);
    _packets0 = c.valkor?.stats.packets ?? 0;
    _lost0 = c.valkor?.stats.lost ?? 0;
  }
}

/// Testy terenowe tej sesji aplikacji (panel deweloperski).
class FieldTests extends ChangeNotifier {
  FieldTests._();
  static final FieldTests instance = FieldTests._();

  FieldTest? active;
  final List<FieldTest> done = [];

  /// Rozpoczyna test. [resetCounters] zeruje liczniki sesji (telefon) i ustawia
  /// podstawę liczników firmware – liczniki od startu trackera zostają w CSV osobno.
  FieldTest start(FieldTestKind kind, {String notes = '', bool resetCounters = true, DateTime? now, CollarLink? link}) {
    final c = link ?? CollarLink.instance;
    final t = now ?? DateTime.now();
    final a = active;
    if (a != null) stop(now: t, link: c);
    if (resetCounters) c.valkor?.resetSession();
    final test = FieldTest(kind, FieldTestSnapshot.of(c, t),
        name: '${kind.label} ${done.length + 1}',
        notes: notes,
        packets0: c.valkor?.stats.packets ?? 0,
        lost0: c.valkor?.stats.lost ?? 0);
    test._fwBaseline(c);
    active = test;
    notifyListeners();
    return test;
  }

  /// Zeruje liczniki trwającego testu (nowe okno od teraz).
  void resetCounters({DateTime? now, CollarLink? link}) {
    final a = active;
    if (a == null) return;
    final c = link ?? CollarLink.instance;
    c.valkor?.resetSession();
    a._restart(c, now ?? DateTime.now());
    notifyListeners();
  }

  /// Znacznik odległości referencyjnej w trwającym teście (null = brak testu).
  ReferenceMark? mark(double refM, {String method = '', DateTime? now, CollarLink? link}) {
    final a = active;
    if (a == null) return null;
    final r = a.mark(link ?? CollarLink.instance, refM, method: method, now: now);
    notifyListeners();
    return r;
  }

  FieldTest? stop({DateTime? now, CollarLink? link}) {
    final a = active;
    if (a == null) return null;
    a._freeze(link ?? CollarLink.instance, now ?? DateTime.now());
    done.insert(0, a);
    active = null;
    notifyListeners();
    return a;
  }

  @visibleForTesting
  void resetForTest() {
    active = null;
    done.clear();
  }
}
