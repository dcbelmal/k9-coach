import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/gps/dog_track_builder.dart';

/// 0.27.6: fałszywy dystans na postoju (H9 ~70 m, H13 ~20 m, H4 ~38 m po
/// restarcie GNSS), powolny ruch po postoju, przesunięcia po przerwie (P11),
/// naprzemienny postój i ruch (G6).
///
/// Symulacje na danych syntetycznych (szum GNSS skorelowany w czasie, jak
/// w odbiorniku z filtrem nawigacyjnym). Nie zastępują testów z trackerem.

final t0 = DateTime.utc(2026, 12, 4, 10);
DateTime at(num s) => t0.add(Duration(milliseconds: (s * 1000).round()));
const lat0 = 50.0, lng0 = 20.0;
double dLat(double m) => m / 111195.0;
double dLng(double m) => m / (111195.0 * math.cos(lat0 * math.pi / 180));

/// Szum pozycji odbiornika: proces AR(1) (wolna wędrówka), w metrach.
class Wander {
  final math.Random r;
  final double sigma, keep;
  double x = 0, y = 0;
  Wander(int seed, {this.sigma = 0.35, this.keep = 0.995}) : r = math.Random(seed);
  double _g() => math.sqrt(-2 * math.log(1 - r.nextDouble())) * math.cos(2 * math.pi * r.nextDouble());
  void step() {
    x = x * keep + _g() * sigma;
    y = y * keep + _g() * sigma;
  }
}

DogSample smp(num s, double north, double east,
        {double? v, double acc = 4, bool weak = false, bool? still, int span = 0}) =>
    DogSample(at(s), s.toDouble(), span, lat0 + dLat(north), lng0 + dLng(east),
        speedMs: v, accuracyM: acc, weak: weak, trackerStill: still);

void main() {
  test('H9: 6 h postoju, dobra jakość, wędrówka pozycji i odbicia – dystans ≤ 5 m', () {
    final b = DogTrackBuilder(gapSec: 5);
    final w = Wander(9);
    final r = math.Random(19);
    for (var s = 0; s < 6 * 3600; s++) {
      w.step();
      // Co ~20 min odbicie sygnału: 6 s przesunięcia o 15 m.
      final burst = (s % 1200) >= 600 && (s % 1200) < 606 ? 15.0 : 0.0;
      b.add(smp(s, w.y + burst, w.x, v: r.nextDouble() * 0.15, acc: 3 + r.nextDouble() * 2, still: burst == 0));
    }
    expect(b.meters, lessThanOrEqualTo(5));
    expect(b.still, isTrue);
  });

  test('H9 przy słabej jakości (prędkość odbiornika pomijana) – dystans ≤ 10 m', () {
    final b = DogTrackBuilder(gapSec: 5);
    final w = Wander(10, sigma: 0.6, keep: 0.99);
    for (var s = 0; s < 3 * 3600; s++) {
      w.step();
      b.add(smp(s, w.y, w.x, v: 0.8, acc: 8, weak: true, still: s % 7 != 0));
    }
    expect(b.meters, lessThanOrEqualTo(10));
  });

  test('H13: tracker nieruchomy, trwałe przesunięcie pozycji o 20 m (odbicie) – bez dystansu', () {
    final b = DogTrackBuilder(gapSec: 5);
    for (var s = 0; s < 1800; s++) {
      final shift = s >= 900 && s < 1020 ? 20.0 : 0.0;
      b.add(smp(s, shift + 0.3 * math.sin(s / 7), 0.2 * math.cos(s / 5), v: 0.05, acc: 4, still: true));
    }
    expect(b.meters, lessThanOrEqualTo(2));
  });

  test('H4: restart GNSS na postoju, pozycja dochodzi z 38 m do miejsca postoju – bez dystansu', () {
    final b = DogTrackBuilder(gapSec: 5);
    for (var s = 0; s < 600; s++) {
      b.add(smp(s, 0.2 * math.sin(s / 9), 0, v: 0.05, acc: 4, still: true));
    }
    expect(b.still, isTrue);
    // 40 s bez pozycji (restart odbiornika), potem dochodzenie 38 m → 0 m w 3 min.
    for (var s = 640; s < 820; s++) {
      final off = 38.0 * (1 - (s - 640) / 180);
      b.add(smp(s, off, 0, v: 0.05, acc: 6, still: false));
    }
    for (var s = 820; s < 1200; s++) {
      b.add(smp(s, 0.2 * math.sin(s / 9), 0, v: 0.05, acc: 4, still: true));
    }
    expect(b.meters, lessThanOrEqualTo(3));
    expect(b.gapShifts, 1);
  });

  test('powolny ruch 0,4 m/s po postoju jest liczony (w 0.27.5 – zablokowany)', () {
    final b = DogTrackBuilder(gapSec: 5);
    for (var s = 0; s < 60; s++) {
      b.add(smp(s, 0, 0, v: 0.05, acc: 4, still: true));
    }
    final r = math.Random(4);
    for (var s = 60; s < 360; s++) {
      final m = (s - 60) * 0.4;
      b.add(smp(s, m + 0.3 * math.sin(s / 11), 0, v: 0.4 + (r.nextDouble() - 0.5) * 0.15, acc: 4, still: false));
    }
    expect(b.meters, closeTo(120, 18));
  });

  test('wolne tropienie 0,25 m/s po postoju (flaga postoju trackera miga) – liczone', () {
    final b = DogTrackBuilder(gapSec: 5);
    for (var s = 0; s < 60; s++) {
      b.add(smp(s, 0, 0, v: 0.05, acc: 4, still: true));
    }
    for (var s = 60; s < 660; s++) {
      final m = (s - 60) * 0.25;
      // Firmware: < 0,3 m/s i w promieniu 8 m od swojej kotwicy = postój; kotwica co 8 m od nowa.
      final fwStill = (m % 8.0) > 0.75;
      b.add(smp(s, m, 0, v: 0.25, acc: 4, still: fwStill));
    }
    expect(b.meters, closeTo(150, 30));
  });

  test('G6: naprzemiennie 60 s postoju i 60 s biegu 3 m/s – dystans i brak zamrożenia pozycji', () {
    final b = DogTrackBuilder(gapSec: 5);
    var pos = 0.0, s = 0;
    for (var k = 0; k < 5; k++) {
      for (var i = 0; i < 60; i++, s++) {
        b.add(smp(s, pos + 0.3 * math.sin(s / 5), 0, v: 0.05, acc: 4, still: i >= 3));
      }
      for (var i = 0; i < 60; i++, s++) {
        pos += 3;
        b.add(smp(s, pos, 0, v: 3, acc: 4, still: false));
      }
    }
    expect(b.meters, closeTo(900, 30));
    final lastPt = b.segments.last.last;
    expect((lastPt.lat - (lat0 + dLat(pos))).abs() * 111195, lessThan(4), reason: 'ostatni punkt trasy przy psie');
  });

  test('G6 wolno: naprzemiennie postój i marsz 1,2 m/s – strata dystansu ≤ 10%', () {
    final b = DogTrackBuilder(gapSec: 5);
    var pos = 0.0, s = 0;
    for (var k = 0; k < 5; k++) {
      for (var i = 0; i < 60; i++, s++) {
        b.add(smp(s, pos, 0, v: 0.05, acc: 4, still: i >= 3));
      }
      for (var i = 0; i < 90; i++, s++) {
        pos += 1.2;
        b.add(smp(s, pos, 0, v: 1.2, acc: 4, still: false));
      }
    }
    expect(b.meters, greaterThan(540 * 0.9));
    expect(b.meters, lessThanOrEqualTo(545));
  });

  test('P11: przerwa 38 s i przesunięcie 11,7 m bez ruchu po obu stronach – oznaczone jako podejrzane, bez dystansu', () {
    final b = DogTrackBuilder(gapSec: 5);
    for (var s = 0; s < 120; s++) {
      b.add(smp(s, 0, 0, v: 0.05, acc: 3, still: true));
    }
    for (var s = 158; s < 240; s++) {
      b.add(smp(s, 11.68, 0, v: 0.05, acc: 3, still: s > 160));
    }
    expect(b.gapShifts, 1);
    expect(b.gapShiftsSuspicious, 1);
    expect(b.gapShiftMaxM, closeTo(11.68, 0.1));
    expect(b.meters, lessThanOrEqualTo(1));
    expect(b.segments.where((x) => x.isNotEmpty), hasLength(2), reason: 'bez linii przez przerwę');
  });

  test('przerwa po biegu (pies się ruszał) – przesunięcie nie jest podejrzane', () {
    final b = DogTrackBuilder(gapSec: 5);
    for (var s = 0; s < 60; s++) {
      b.add(smp(s, s * 3.0, 0, v: 3, acc: 4));
    }
    for (var s = 80; s < 140; s++) {
      b.add(smp(s, s * 3.0, 0, v: 3, acc: 4));
    }
    expect(b.gapShifts, 1);
    expect(b.gapShiftsSuspicious, 0);
    expect(b.meters, closeTo(59 * 3 + 59 * 3, 2), reason: 'dystans przez przerwę nie jest liczony');
  });
}
