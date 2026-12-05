import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/gps/dog_stats.dart';
import 'package:k9_coach/gps/dog_track_builder.dart';
import 'package:k9_coach/gps/track.dart';

/// 0.27.4: postój bez fałszywego dystansu, jedna definicja prędkości maks.
/// Symulacje na danych syntetycznych – wynik na prawdziwym trackerze
/// potwierdzają testy H9 / H10 (instrukcja testów terenowych).

final t0 = DateTime.utc(2026, 11, 29, 10);
DateTime at(num s) => t0.add(Duration(milliseconds: (s * 1000).round()));
const lat0 = 50.0, lng0 = 20.0;
double dLat(double m) => m / 111195.0;
double dLng(double m) => m / (111195.0 * math.cos(lat0 * math.pi / 180));

void main() {
  group('Postój (test w samochodzie: 90 m w 2 h w 0.27.3)', () {
    test('2 h w miejscu przy wędrującej pozycji GNSS: dystans ≤ 10 m', () {
      final r = math.Random(7);
      final b = DogTrackBuilder(gapSec: 5);
      var x = 0.0, y = 0.0;
      for (var s = 0; s < 7200; s++) {
        // Wędrówka pozycji (odbicia sygnału w aucie), czasem wyraźny wyskok na kilka sekund.
        x = (x + (r.nextDouble() - 0.5) * 1.6).clamp(-12.0, 12.0);
        y = (y + (r.nextDouble() - 0.5) * 1.6).clamp(-12.0, 12.0);
        final burst = (s % 600) >= 300 && (s % 600) < 303 ? 18.0 : 0.0;
        final weak = (s ~/ 900).isOdd;
        b.add(DogSample(at(s), s.toDouble(), 0, lat0 + dLat(y + burst), lng0 + dLng(x),
            speedMs: r.nextDouble() * 0.4, accuracyM: 4 + r.nextDouble() * 4, weak: weak));
      }
      expect(b.meters, lessThanOrEqualTo(10));
      expect(b.still, isTrue);
    });

    test('ruch po postoju jest liczony (strata ≤ promień potwierdzenia)', () {
      final b = DogTrackBuilder(gapSec: 5);
      for (var s = 0; s < 60; s++) {
        b.add(DogSample(at(s), s.toDouble(), 0, lat0, lng0, speedMs: 0.1, accuracyM: 5));
      }
      expect(b.still, isTrue);
      for (var s = 60; s < 360; s++) {
        final m = (s - 60) * 1.5;
        b.add(DogSample(at(s), s.toDouble(), 0, lat0 + dLat(m), lng0, speedMs: 1.5, accuracyM: 5));
      }
      expect(b.meters, closeTo(448.5, 12));
      expect(b.still, isFalse);
    });

    test('powolny ruch bez prędkości z odbiornika (słaba jakość) po postoju też jest liczony', () {
      final b = DogTrackBuilder(gapSec: 5);
      for (var s = 0; s < 30; s++) {
        b.add(DogSample(at(s), s.toDouble(), 0, lat0, lng0, accuracyM: 6, weak: true));
      }
      for (var s = 30; s < 230; s++) {
        final m = (s - 30) * 1.2;
        b.add(DogSample(at(s), s.toDouble(), 0, lat0 + dLat(m), lng0, accuracyM: 6, weak: true));
      }
      expect(b.meters, greaterThan(200));
    });

    test('brak danych to nie postój: przerwa kończy odcinek, czas odpoczynku bez przerwy', () {
      final b = DogTrackBuilder(gapSec: 5);
      for (var s = 0; s < 20; s++) {
        b.add(DogSample(at(s), s.toDouble(), 0, lat0 + dLat(s * 2.0), lng0, speedMs: 2, accuracyM: 4));
      }
      // 10 min bez pomiarów (np. GNSS wyłączony), potem dalej
      for (var s = 620; s < 640; s++) {
        b.add(DogSample(at(s), s.toDouble(), 0, lat0 + dLat(40 + (s - 620) * 2.0), lng0, speedMs: 2, accuracyM: 4));
      }
      expect(b.segments.where((x) => x.isNotEmpty), hasLength(2));
      final st = DogStats.of(Track([], [], const [], b.nonEmpty));
      expect(st.restSec, lessThan(5)); // 600 s dziury nie jest „odpoczynkiem”
    });
  });

  group('Prędkość maksymalna – jedna definicja', () {
    List<List<TrackPoint>> run1Hz(double sprintMs) {
      final pts = <TrackPoint>[];
      var m = 0.0;
      for (var s = 0; s <= 120; s++) {
        final v = s >= 60 && s < 70 ? sprintMs : 1.5;
        if (s > 0) m += v;
        pts.add(TrackPoint(lat0 + dLat(m), lng0, s.toDouble(), v + (s == 65 ? 1.0 : 0)));
      }
      return [pts];
    }

    test('pomiar co 1 s: sprint wchodzi do maksimum (w 0.27.3 pomijany)', () {
      final st = DogStats.of(Track([], [], const [], run1Hz(7)));
      expect(st.maxSpeedMs, closeTo(7, 0.1));
      // chwilowa prędkość GNSS – osobno (tu 8 m/s w jednym pomiarze)
      expect(st.maxGnssSpeedMs, closeTo(8, 0.01));
    });

    test('okno < 3 s nie daje maksimum (szum)', () {
      final pts = [
        const TrackPoint(lat0, lng0, 0),
        TrackPoint(lat0 + dLat(1), lng0, 1),
        TrackPoint(lat0 + dLat(16), lng0, 2), // 15 m w 1 s – pojedynczy wyskok
        TrackPoint(lat0 + dLat(17), lng0, 3),
        TrackPoint(lat0 + dLat(18), lng0, 4),
        TrackPoint(lat0 + dLat(19), lng0, 5),
      ];
      final v = maxSegmentSpeedMs([pts])!;
      expect(v, lessThan(6)); // 17 m / 3 s, a nie 15 m/s
    });

    test('niemożliwy skok przerywa okno', () {
      final pts = [
        const TrackPoint(lat0, lng0, 0),
        TrackPoint(lat0 + dLat(100), lng0, 1),
        TrackPoint(lat0 + dLat(101), lng0, 2),
        TrackPoint(lat0 + dLat(102), lng0, 3),
        TrackPoint(lat0 + dLat(103), lng0, 4),
        TrackPoint(lat0 + dLat(104), lng0, 5),
      ];
      expect(maxSegmentSpeedMs([pts]), closeTo(1, 0.05));
    });
  });
}
