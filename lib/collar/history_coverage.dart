// Kompletność historii pozycji po przerwie w łączności (Valkor Coach 0.27.6).
//
// Przerwa = od ostatniego pomiaru na żywo przed utratą łączności do pierwszego
// pomiaru na żywo po jej odzyskaniu (czas pomiarów GNSS). W tym czasie tracker
// zapisuje pozycje w pamięci (SPORT: co 2 s, do 1800 wpisów). Pierścień pełny
// = najstarsze wpisy są nadpisywane (H7: przerwa ~115 min, w pamięci ostatnie
// ~60 min). Raport mówi, jaka część przerwy jest rzeczywiście pokryta
// odebranymi wpisami – nie uznaje całej przerwy za odzyskaną.
//
// Pokrycie liczymy z czasów odebranych wpisów: odcinek między dwoma kolejnymi
// wpisami (albo wpisem i brzegiem przerwy) jest pokryty, gdy nie jest dłuższy
// niż [coverStepSec] (1,6 × okres zapisu, co najmniej 3 s). Dłuższe luki to:
//  * na początku przerwy – utracone przez nadpisanie (gdy tracker zgłosił
//    nadpisane wpisy) albo brak zapisu,
//  * w środku – brak fixu w trackerze albo wpisy jeszcze nieodebrane.
// Mapa nie łączy luk linią (trasa dzieli się na odcinki – DogTrackBuilder).

class HistoryGap {
  /// Ostatni pomiar na żywo przed utratą łączności (czas GNSS w zegarze telefonu).
  final DateTime start;

  /// Pierwszy pomiar na żywo po odzyskaniu łączności (null = przerwa trwa).
  DateTime? end;

  /// Czasy odebranych wpisów historii w tej przerwie (ms, bez powtórzeń).
  final Set<int> _times = {};

  /// Wpisy odebrane więcej niż raz (ponowne wysłanie niepotwierdzonych).
  int repeats = 0;

  /// Najstarsze wpisy nadpisane w trackerze w czasie tej przerwy (z HistorySync).
  int overwritten = 0;

  HistoryGap(this.start);

  int get received => _times.length;

  bool contains(DateTime t) {
    final e = end;
    return !t.isBefore(start) && (e == null || !t.isAfter(e));
  }

  void add(DateTime t) {
    if (!_times.add(t.millisecondsSinceEpoch)) repeats++;
  }

  List<int> get _sorted => _times.toList()..sort();

  /// Okres zapisu historii oszacowany z odebranych wpisów (mediana odstępów).
  double? get periodSec {
    final s = _sorted;
    if (s.length < 3) return null;
    final d = [for (var i = 1; i < s.length; i++) (s[i] - s[i - 1]) / 1000]..sort();
    return d[d.length ~/ 2];
  }

  double get coverStepSec => [(periodSec ?? 2) * 1.6, 3.0].reduce((a, b) => a > b ? a : b);

  double? get gapSec => end == null ? null : end!.difference(start).inMilliseconds / 1000;

  HistoryGapReport report() {
    final e = end;
    final s = _sorted;
    final step = coverStepSec;
    final g = gapSec;
    if (e == null || g == null || g <= 0) {
      return HistoryGapReport(this, gapSec: g, coveredSec: 0, lostAtStartSec: 0, holesSec: 0, holes: 0, lostAtEndSec: 0);
    }
    final pts = [start.millisecondsSinceEpoch, ...s, e.millisecondsSinceEpoch];
    var covered = 0.0, holes = 0.0, nHoles = 0;
    var lostStart = 0.0, lostEnd = 0.0;
    for (var i = 1; i < pts.length; i++) {
      final d = (pts[i] - pts[i - 1]) / 1000;
      if (d <= step) {
        covered += d;
      } else if (i == 1) {
        lostStart = d; // od początku przerwy do najstarszego odebranego wpisu
      } else if (i == pts.length - 1) {
        lostEnd = d; // od najnowszego wpisu do końca przerwy
      } else {
        holes += d;
        nHoles++;
      }
    }
    return HistoryGapReport(this,
        gapSec: g, coveredSec: covered, lostAtStartSec: lostStart, holesSec: holes, holes: nHoles, lostAtEndSec: lostEnd);
  }
}

class HistoryGapReport {
  final HistoryGap gap;
  final double? gapSec;

  /// Czas przerwy pokryty odebranymi wpisami.
  final double coveredSec;

  /// Początek przerwy bez wpisów (przy nadpisaniu – utracony bezpowrotnie).
  final double lostAtStartSec;

  /// Luki w środku (brak fixu, wpisy nieodebrane) i na końcu przerwy.
  final double holesSec, lostAtEndSec;
  final int holes;

  const HistoryGapReport(this.gap,
      {required this.gapSec,
      required this.coveredSec,
      required this.lostAtStartSec,
      required this.holesSec,
      required this.holes,
      required this.lostAtEndSec});

  double get unrecoveredSec => lostAtStartSec + holesSec + lostAtEndSec;

  /// Procent przerwy rzeczywiście odzyskany (null = przerwa trwa).
  double? get percent {
    final g = gapSec;
    return g == null || g <= 0 ? null : (coveredSec / g * 100).clamp(0, 100).toDouble();
  }

  /// Zakres odzyskany (najstarszy – najnowszy wpis), null = brak wpisów.
  (DateTime, DateTime)? get recoveredRange {
    final s = gap._sorted;
    if (s.isEmpty) return null;
    return (DateTime.fromMillisecondsSinceEpoch(s.first), DateTime.fromMillisecondsSinceEpoch(s.last));
  }

  /// Dlaczego brakuje początku przerwy.
  String get lostAtStartCause => lostAtStartSec <= 0 ? '' : (gap.overwritten > 0 ? 'nadpisanie' : 'brak_wpisow');
}

/// Przerwy w łączności w tej sesji i ich pokrycie historią.
class HistoryCoverage {
  final List<HistoryGap> gaps = [];
  static const maxGaps = 50;

  /// Ostatni pomiar na żywo (czas GNSS w zegarze telefonu).
  DateTime? lastLive;

  HistoryGap? get open => gaps.isNotEmpty && gaps.last.end == null ? gaps.last : null;

  void onLive(DateTime fixAt) {
    final o = open;
    if (o != null && fixAt.isAfter(o.start)) o.end = fixAt;
    if (lastLive == null || fixAt.isAfter(lastLive!)) lastLive = fixAt;
  }

  /// Utrata łączności (Bluetooth / kanał Valkor). Bez pomiaru na żywo przed nią – nic.
  void onLinkLost() {
    final l = lastLive;
    if (l == null || open != null) return;
    if (gaps.isNotEmpty && !l.isAfter(gaps.last.start)) return; // od poprzedniej przerwy nie było pozycji na żywo
    gaps.add(HistoryGap(l));
    if (gaps.length > maxGaps) gaps.removeAt(0);
  }

  /// Wpis historii (każdy odebrany, także duplikat i odrzucony za jakość –
  /// tracker go zapisał, więc okres jest pokryty danymi).
  void onHistorical(DateTime fixAt) {
    for (final g in gaps.reversed) {
      if (g.contains(fixAt)) {
        g.add(fixAt);
        return;
      }
    }
  }

  /// Nadpisane wpisy zgłoszone przez tracker (HistorySync.overwrittenSinceSync)
  /// – przypisane do najnowszej przerwy (nadpisanie dzieje się bez łączności).
  void onOverwritten(int n) {
    if (gaps.isEmpty || n <= 0) return;
    final g = open ?? gaps.last;
    if (n > g.overwritten) g.overwritten = n;
  }

  void clear() {
    gaps.clear();
    lastLive = null;
  }

  /// Ostatnia zamknięta przerwa.
  HistoryGap? get lastClosed {
    for (final g in gaps.reversed) {
      if (g.end != null) return g;
    }
    return null;
  }
}
