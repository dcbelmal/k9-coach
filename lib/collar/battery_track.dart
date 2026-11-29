// Bateria trackera w sesji (0.27.4): wygładzenie odczytu i pomiar spadku.
//
// Procent liczy tracker (Meshtastic, krzywa napięcia T1000-E: 4190 mV = 100 %,
// 3100 mV = 0 %). To napięcie pod obciążeniem (GNSS 1 Hz + Bluetooth), więc
// odczyt skacze o kilka procent przy zmianie obciążenia i temperatury.
// Aplikacja pokazuje medianę z ostatnich 60 s – bez zmiany samej krzywej.
// Czas pracy NIE jest prognozowany: do tego potrzebny jest pełny cykl
// rozładowania. Spadek na godzinę to tylko pomiar z tej sesji.

class BatterySample {
  final DateTime at;
  final int? pct, mv;
  const BatterySample(this.at, this.pct, this.mv);
}

class BatteryTrack {
  static const window = Duration(seconds: 60);

  /// Najkrótsza sesja, z której podajemy spadek na godzinę.
  static const minTrendDuration = Duration(minutes: 30);

  final List<BatterySample> _recent = [];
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
    if (a == null || b == null || a.pct == null || pct == null) return null;
    final dt = b.at.difference(a.at);
    if (dt < minTrendDuration) return null;
    return (a.pct! - pct!) / (dt.inSeconds / 3600);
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
      'bateria;prognoza_czasu_pracy;brak (wymaga pelnego cyklu rozladowania)',
    ];
  }

  void clear() {
    _recent.clear();
    first = last = null;
    minMv = maxMv = null;
    samples = 0;
  }
}
