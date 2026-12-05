// Bateria trackera w sesji (0.27.4): wygładzenie odczytu i pomiar spadku.
//
// Procent liczy tracker (Meshtastic, krzywa napięcia T1000-E: 4190 mV = 100 %,
// 3100 mV = 0 %). To napięcie pod obciążeniem (GNSS 1 Hz + Bluetooth), więc
// odczyt skacze o kilka procent przy zmianie obciążenia i temperatury.
// Aplikacja pokazuje medianę z ostatnich 60 s – bez zmiany samej krzywej.
// Czas pracy NIE jest prognozowany w interfejsie: do tego potrzebny jest
// pełny cykl rozładowania. Spadek na godzinę to tylko pomiar z tej sesji.
//
// 0.27.6: spadek liczony regresją liniową z median minutowych (do 0.27.5:
// pierwszy pojedynczy odczyt kontra mediana – jeden chwilowy odczyt na starcie
// zmieniał wynik). Surowe odczyty zostają (CSV: start, min/max mV). Orientacyjny
// czas pracy tylko w CSV i tylko po ≥ 3 h i spadku ≥ 5 p.p., z dopiskiem, że
// to ekstrapolacja (krzywa napięcia Li-ion nie jest liniowa).

class BatterySample {
  final DateTime at;
  final int? pct, mv;
  const BatterySample(this.at, this.pct, this.mv);
}

class BatteryTrack {
  static const window = Duration(seconds: 60);

  /// Najkrótsza sesja, z której podajemy spadek na godzinę.
  static const minTrendDuration = Duration(minutes: 30);

  /// Najkrótsza sesja i najmniejszy spadek dla orientacyjnej ekstrapolacji (tylko CSV).
  static const minEstimateDuration = Duration(hours: 3);
  static const minEstimateDropPct = 5;

  final List<BatterySample> _recent = [];

  /// Mediany minutowe (minuta od [first], procent, mV) – do regresji.
  final List<(double, int?, int?)> _minutes = [];
  int _minute = -1;
  final List<BatterySample> _minuteBuf = [];
  BatterySample? first, last;
  int? minMv, maxMv;
  int samples = 0;

  void add(DateTime t, int? pct, int? mv) {
    if (pct == null && mv == null) return;
    // > 100 % (Meshtastic: 101 = zasilanie z USB) nie jest poziomem baterii.
    final p = pct != null && pct >= 0 && pct <= 100 ? pct : null;
    final s = BatterySample(t, p, mv);
    samples++;
    first ??= s;
    last = s;
    if (mv != null) {
      minMv = minMv == null || mv < minMv! ? mv : minMv;
      maxMv = maxMv == null || mv > maxMv! ? mv : maxMv;
    }
    _recent.add(s);
    _recent.removeWhere((e) => t.difference(e.at) > window);
    final m = t.difference(first!.at).inSeconds ~/ 60;
    if (m != _minute) {
      _flushMinute();
      _minute = m;
    }
    _minuteBuf.add(s);
  }

  void _flushMinute() {
    if (_minuteBuf.isEmpty) return;
    final x = _minuteBuf.first.at.difference(first!.at).inSeconds / 3600;
    _minutes.add((
      x,
      _median(_minuteBuf.map((e) => e.pct).whereType<int>()),
      _median(_minuteBuf.map((e) => e.mv).whereType<int>()),
    ));
    if (_minutes.length > 2880) _minutes.removeAt(0); // 48 h
    _minuteBuf.clear();
  }

  /// Nachylenie (jednostki na godzinę, dodatnie = spadek) regresją liniową.
  double? _slope(int? Function((double, int?, int?)) y) {
    final pts = [
      for (final m in [
        ..._minutes,
        if (_minuteBuf.isNotEmpty)
          (
            _minuteBuf.first.at.difference(first!.at).inSeconds / 3600,
            _median(_minuteBuf.map((e) => e.pct).whereType<int>()),
            _median(_minuteBuf.map((e) => e.mv).whereType<int>()),
          ),
      ])
        if (y(m) != null) (m.$1, y(m)!.toDouble()),
    ];
    if (pts.length < 3) return null;
    final n = pts.length;
    final mx = pts.fold<double>(0, (a, p) => a + p.$1) / n, my = pts.fold<double>(0, (a, p) => a + p.$2) / n;
    var sxy = 0.0, sxx = 0.0;
    for (final p in pts) {
      sxy += (p.$1 - mx) * (p.$2 - my);
      sxx += (p.$1 - mx) * (p.$1 - mx);
    }
    return sxx <= 0 ? null : -sxy / sxx;
  }

  /// Zasilanie z USB (tracker zgłasza 101 %).
  bool charging(int? rawPct) => rawPct != null && rawPct > 100;

  static int? _median(Iterable<int> v) {
    final l = v.toList()..sort();
    return l.isEmpty ? null : l[l.length ~/ 2];
  }

  /// Wygładzony procent (mediana z ostatnich 60 s).
  int? get pct => _median(_recent.map((e) => e.pct).whereType<int>());
  int? get mv => _median(_recent.map((e) => e.mv).whereType<int>());

  /// Spadek w punktach procentowych na godzinę w tej sesji (null = za krótko).
  double? get dropPctPerHour {
    final a = first, b = last;
    if (a == null || b == null || pct == null) return null;
    if (b.at.difference(a.at) < minTrendDuration) return null;
    return _slope((m) => m.$2);
  }

  /// Spadek napięcia (mV/h) w tej sesji (null = za krótko).
  double? get dropMvPerHour {
    final a = first, b = last;
    if (a == null || b == null || b.at.difference(a.at) < minTrendDuration) return null;
    return _slope((m) => m.$3);
  }

  /// Orientacyjna ekstrapolacja czasu do 0 % (h) – tylko do CSV, tylko po
  /// długiej sesji z wyraźnym spadkiem; null w pozostałych przypadkach.
  double? get extrapolatedHoursLeft {
    final a = first, b = last, d = dropPctPerHour, p = pct;
    if (a == null || b == null || d == null || p == null || d <= 0) return null;
    if (b.at.difference(a.at) < minEstimateDuration || d * b.at.difference(a.at).inSeconds / 3600 < minEstimateDropPct) {
      return null;
    }
    return p / d;
  }

  List<String> csvLines() {
    String n(num? v) => v == null ? '' : '$v';
    final d = dropPctPerHour;
    return [
      'bateria;proc_start;${n(first?.pct)}',
      'bateria;proc_teraz_mediana_60s;${n(pct)}',
      'bateria;mv_start;${n(first?.mv)}',
      'bateria;mv_teraz_mediana_60s;${n(mv)}',
      'bateria;mv_min;${n(minMv)}',
      'bateria;mv_max;${n(maxMv)}',
      'bateria;pomiary;$samples',
      'bateria;spadek_proc_na_h_ta_sesja;${d == null ? 'za_krotko' : d.toStringAsFixed(1)}',
      'bateria;spadek_proc_na_h_metoda;regresja_median_minutowych',
      'bateria;spadek_mv_na_h_ta_sesja;${dropMvPerHour == null ? 'za_krotko' : dropMvPerHour!.toStringAsFixed(0)}',
      'bateria;ekstrapolacja_do_0_proc_h;${extrapolatedHoursLeft == null ? 'brak (sesja < 3 h albo spadek < 5 p.p.)' : '${extrapolatedHoursLeft!.toStringAsFixed(0)} (orientacyjnie, liniowo – nie pomiar)'}',
      'bateria;prognoza_czasu_pracy;brak (wymaga pelnego cyklu rozladowania)',
    ];
  }

  void clear() {
    _recent.clear();
    _minutes.clear();
    _minuteBuf.clear();
    _minute = -1;
    first = last = null;
    minMv = maxMv = null;
    samples = 0;
  }
}
