// Rytm transmisji pozycji psa zależny od źródła danych (0.29.0).
//
// Do 0.28.x część liczników zakładała jedną pozycję na sekundę (Valkor przez
// Bluetooth, tryb SPORT). Przez LoRa (Meshtastic, drugi tracker przy
// telefonie) pozycja przychodzi co ~5 s, więc każdy prawidłowy odstęp
// wyglądał jak 4 „brakujące pozycje” i przerwa w transmisji.
//
// Tu jest jedna definicja: oczekiwany odstęp dla źródła i klasyfikacja
// każdego odstępu odbioru:
//  * zgodny z rytmem – do [Cadence.onTimeMaxSec],
//  * opóźnienie – do [Cadence.gapMinSec] (np. kolizja w eterze, retransmisja),
//  * rzeczywista przerwa – dłużej,
//  * nie do oceny – gdy oczekiwanego odstępu nie znamy.
//
// Utratę pakietów da się policzyć tylko z numeracji pakietów (protokół Valkor
// przez Bluetooth). Meshtastic przez LoRa nie numeruje kolejnych pozycji, więc
// odsetek utraconych pakietów jest wtedy „niedostępny”, a nie 0%.
import 'dart:math' as math;

import '../l10n/l10n.dart';

/// Skąd pochodzą pozycje psa.
enum PositionPath {
  /// Firmware Valkor, kanał Valkor przez Bluetooth (tracker na psie połączony z telefonem).
  valkorBluetooth('valkor_bluetooth', 'Valkor przez Bluetooth'),

  /// Meshtastic przez Bluetooth (tracker na psie połączony z telefonem).
  meshBluetooth('meshtastic_bluetooth', 'Meshtastic przez Bluetooth'),

  /// Meshtastic radiem LoRa przez tracker przy telefonie.
  lora('lora', 'LoRa przez tracker przy telefonie'),

  /// Brak pozycji – nie wiadomo.
  unknown('nieznane', 'nieznane');

  const PositionPath(this.csv, this._label);
  final String csv;
  final String _label;
  String get label => tr(_label);

  /// Czy pakiety są numerowane (da się policzyć utracone).
  bool get numbered => this == valkorBluetooth;
}

/// Na czym opiera się oczekiwany odstęp.
enum CadenceBasis {
  /// Tryb pracy trackera (Valkor: SPORT 1 s, WALK 5 s, ECO 30 s).
  trackerMode('tryb_trackera'),

  /// Zmierzony rytm (mediana odstępów odbioru) – LoRa: interwał nadawania
  /// trackera na psie nie jest znany telefonowi.
  measured('zmierzony'),

  /// Za mało danych.
  unknown('nieznany');

  const CadenceBasis(this.csv);
  final String csv;
}

/// Klasa jednego odstępu odbioru.
enum IntervalClass {
  onTime('zgodny_z_rytmem'),
  delayed('opoznienie'),
  gap('przerwa'),
  unassessed('nie_do_oceny');

  const IntervalClass(this.csv);
  final String csv;
}

class Cadence {
  /// Oczekiwany odstęp między pozycjami (s); null = nieznany.
  final double? expectedSec;
  final CadenceBasis basis;
  final PositionPath path;
  const Cadence(this.expectedSec, this.basis, this.path);

  static const unknown = Cadence(null, CadenceBasis.unknown, PositionPath.unknown);

  bool get known => expectedSec != null && expectedSec! > 0;

  /// Najdłuższy odstęp jeszcze zgodny z rytmem: oczekiwany + 50% (co najmniej
  /// +1 s). 1 Hz → 2 s (jak do 0.28.x), LoRa 5 s → 7,5 s.
  double get onTimeMaxSec {
    final e = expectedSec;
    if (e == null) return 2;
    return e + math.max(1.0, 0.5 * e);
  }

  /// Od tego odstępu – rzeczywista przerwa (3 × oczekiwany, co najmniej
  /// oczekiwany + 2 s). 1 Hz → 3 s, LoRa 5 s → 15 s. Wcześniej opóźnienie.
  double get gapMinSec {
    final e = expectedSec;
    if (e == null) return 10;
    return math.max(3 * e, e + 2);
  }

  IntervalClass classify(double dtSec) {
    if (!known) return IntervalClass.unassessed;
    if (dtSec <= onTimeMaxSec) return IntervalClass.onTime;
    if (dtSec <= gapMinSec) return IntervalClass.delayed;
    return IntervalClass.gap;
  }

  /// Szacowana liczba pozycji, które powinny przyjść w odstępie [dtSec]
  /// (0 dla odstępu zgodnego z rytmem; null = rytm nieznany).
  int? missedIn(double dtSec) {
    final e = expectedSec;
    if (e == null || e <= 0) return null;
    if (dtSec <= onTimeMaxSec) return 0;
    return math.max(0, (dtSec / e).round() - 1);
  }

  /// Opis do ekranu: „co ~5 s (zmierzony, LoRa)”.
  String get label {
    final e = expectedSec;
    if (e == null) return tr('nieznany – za mało pozycji');
    final v = e < 2 ? e.toStringAsFixed(1).replaceAll('.', ',') : e.round().toString();
    final b = switch (basis) {
      CadenceBasis.trackerMode => tr('wg trybu trackera'),
      CadenceBasis.measured => tr('zmierzony'),
      CadenceBasis.unknown => '',
    };
    return tr('co ~{0} s ({1})', [v, [b, path.label].where((s) => s.isNotEmpty).join(', ')]);
  }

  /// Rytm z odstępów odbioru: mediana, gdy jest co najmniej [minSamples]
  /// odstępów; odstępy zgodne z mediany ×3 odrzucamy jako przerwy przed
  /// ponownym wyliczeniem (odporność na długie dziury).
  static double? measuredSec(List<double> intervals, {int minSamples = 4}) {
    final v = [for (final x in intervals) if (x > 0.2 && x < 600) x]..sort();
    if (v.length < minSamples) return null;
    final m = v[v.length ~/ 2];
    final core = [for (final x in v) if (x <= 3 * m) x];
    if (core.length < minSamples) return m;
    return core[core.length ~/ 2];
  }
}

/// Podsumowanie odstępów odbioru wg rytmu.
class CadenceReport {
  final Cadence cadence;
  final int onTime, delayed, gaps, unassessed;

  /// Suma nadwyżek ponad oczekiwany odstęp: w opóźnieniach i w przerwach (s).
  final double delaySec, noPositionSec;

  /// Szacowane brakujące pozycje (null = rytm nieznany).
  final int? missedEstimate;

  /// Przerwy (s) dłuższe niż [Cadence.gapMinSec].
  final List<double> gapList;
  const CadenceReport(this.cadence,
      {this.onTime = 0,
      this.delayed = 0,
      this.gaps = 0,
      this.unassessed = 0,
      this.delaySec = 0,
      this.noPositionSec = 0,
      this.missedEstimate,
      this.gapList = const []});

  static CadenceReport of(Cadence c, Iterable<double> intervals) {
    var on = 0, del = 0, gap = 0, un = 0;
    var delaySec = 0.0, noPos = 0.0;
    int? missed = c.known ? 0 : null;
    final gaps = <double>[];
    final e = c.expectedSec ?? 0;
    for (final dt in intervals) {
      switch (c.classify(dt)) {
        case IntervalClass.onTime:
          on++;
        case IntervalClass.delayed:
          del++;
          delaySec += dt - e;
          missed = missed! + c.missedIn(dt)!;
        case IntervalClass.gap:
          gap++;
          noPos += dt - e;
          gaps.add(dt);
          missed = missed! + c.missedIn(dt)!;
        case IntervalClass.unassessed:
          un++;
      }
    }
    return CadenceReport(c,
        onTime: on,
        delayed: del,
        gaps: gap,
        unassessed: un,
        delaySec: delaySec,
        noPositionSec: noPos,
        missedEstimate: missed,
        gapList: gaps);
  }
}
