import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/collar/dog_distance.dart';
import 'package:k9_coach/collar/fix_filter.dart';

/// 0.27.6 (sekcja 9, test G3): odległość pies–telefon 0,3 / 1 / 2 / 5 / 10 m,
/// niepewność i histereza „Pies w pobliżu”. Symulacja: niezależny, skorelowany
/// w czasie szum GNSS trackera i telefonu (σ na oś 2,5 m i 3 m, czas korelacji
/// ~20 s), zgodny z deklarowaną dokładnością (tracker ±4 m, telefon ±4,5 m). Nie zastępuje G3 w terenie.

final t0 = DateTime.utc(2026, 12, 4, 12);
DateTime at(num s) => t0.add(Duration(milliseconds: (s * 1000).round()));
const lat0 = 50.0, lng0 = 20.0;
double dLat(double m) => m / 111195.0;
double dLng(double m) => m / (111195.0 * math.cos(lat0 * math.pi / 180));

class Ar {
  final math.Random r;
  final double sigma, keep;
  double x = 0, y = 0;
  Ar(int seed, this.sigma, {this.keep = 0.95}) : r = math.Random(seed) {
    // start w stanie ustalonym
    x = _g() * sigma;
    y = _g() * sigma;
  }
  double _g() => math.sqrt(-2 * math.log(1 - r.nextDouble())) * math.cos(2 * math.pi * r.nextDouble());
  void step() {
    final k = math.sqrt(1 - keep * keep);
    x = x * keep + _g() * sigma * k;
    y = y * keep + _g() * sigma * k;
  }
}

class G3Result {
  int nearby = 0, total = 0, flips = 0;
  final List<double> shown = [], unc = [];
  double get nearbyShare => nearby / total;
}

G3Result simulate(double trueM, {int seconds = 300, int seed = 1}) {
  final dogN = Ar(seed, 2.5), phoneN = Ar(seed + 100, 3.0);
  final track = HandlerTrack.instance..clear();
  final latch = NearbyLatch();
  final res = G3Result();
  bool? prev;
  for (var s = 0; s < seconds; s++) {
    dogN.step();
    phoneN.step();
    track.add(HandlerFix(at(s), lat0 + dLat(phoneN.y), lng0 + dLng(phoneN.x), accuracyM: 4.5, speedMs: 0));
    final dog = CollarFix(
      1,
      lat0 + dLat(trueM + dogN.y),
      lng0 + dLng(dogN.x),
      at(s),
      receivedAt: at(s + 0.1),
      accuracyM: 2.9,
      sigmaM: 4.0,
      speedMs: 0.05,
      source: FixSource.valkor,
    );
    final dd = DogDistance.of(dog, track, now: at(s + 0.2))!;
    final m = dd.bestM!, u = dd.bestUncertaintyM!;
    final near = latch.update(enter: dd.withinError, m: m, radiusM: dd.nearbyRadiusM!, uncertaintyM: u, now: at(s + 0.2));
    res.total++;
    if (near) res.nearby++;
    if (prev != null && prev != near) res.flips++;
    prev = near;
    res.shown.add(m);
    res.unc.add(u);
  }
  return res;
}

void main() {
  for (final d in [0.3, 1.0, 2.0, 5.0]) {
    test('G3: $d m – „Pies w pobliżu” stabilnie', () {
      final r = simulate(d, seed: (d * 10).round());
      expect(
        r.nearbyShare,
        greaterThanOrEqualTo(d <= 2 ? 0.95 : 0.75),
      ); // 5 m to granica błędu obu GPS – czasem liczba z ±, to prawidłowe
      expect(r.flips, lessThanOrEqualTo(d <= 2 ? 4 : 10));
      // Niepewność odległości = złożenie obu urządzeń (bez sztucznego pomniejszania ani dodatków).
      expect(r.unc.reduce(math.max), lessThan(8));
    });
  }

  test('G3: 10 m – nie ukrywamy odległości; tekst bez fałszywej precyzji', () {
    final r = simulate(10, seed: 7);
    final mean = r.shown.reduce((a, b) => a + b) / r.shown.length;
    expect(mean, closeTo(10, 4));
    expect(fmtDistance(3.2, 5.0), '< 5 m');
    expect(fmtDistance(12.4, 5.1), '12 m ± 5 m');
  });

  test('histereza: krótkie wyjście poza promień nie zmienia komunikatu, wyraźne oddalenie – od razu', () {
    final l = NearbyLatch();
    expect(l.update(enter: true, m: 4, radiusM: 10, uncertaintyM: 5, now: at(0)), isTrue);
    expect(l.update(enter: false, m: 11, radiusM: 10, uncertaintyM: 5, now: at(1)), isTrue);
    expect(l.update(enter: false, m: 11, radiusM: 10, uncertaintyM: 5, now: at(2)), isTrue);
    expect(l.update(enter: false, m: 11, radiusM: 10, uncertaintyM: 5, now: at(4.1)), isFalse, reason: 'po 3 s poza promieniem');
    expect(l.update(enter: true, m: 4, radiusM: 10, uncertaintyM: 5, now: at(5)), isTrue);
    expect(
      l.update(enter: false, m: 14, radiusM: 10, uncertaintyM: 5, now: at(6)),
      isFalse,
      reason: 'wyraźne oddalenie bez zwłoki',
    );
  });

  test('bez histerezy (0.27.5) stan migał – dowód, że test wychwytuje problem', () {
    final dogN = Ar(3, 2.5), phoneN = Ar(103, 3.0);
    final track = HandlerTrack.instance..clear();
    var flips = 0;
    bool? prev;
    for (var s = 0; s < 300; s++) {
      dogN.step();
      phoneN.step();
      track.add(HandlerFix(at(s), lat0 + dLat(phoneN.y), lng0 + dLng(phoneN.x), accuracyM: 3.5, speedMs: 0));
      final dog = CollarFix(
        1,
        lat0 + dLat(5 + dogN.y),
        lng0 + dLng(dogN.x),
        at(s),
        receivedAt: at(s + 0.1),
        accuracyM: 2.9,
        sigmaM: 4.0,
        speedMs: 0.05,
        source: FixSource.valkor,
      );
      final w = DogDistance.of(dog, track, now: at(s + 0.2))!.withinError;
      if (prev != null && prev != w) flips++;
      prev = w;
    }
    // Informacyjnie: liczba zmian bez histerezy jest wyraźnie większa.
    expect(flips, greaterThan(simulate(5, seed: 50).flips));
  });
}
