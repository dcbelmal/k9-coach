import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/collar/battery_track.dart';

/// 0.27.4: bateria trackera – wygładzenie odczytu pod obciążeniem i pomiar
/// spadku w sesji. Czas pracy nie jest prognozowany (wymaga pełnego cyklu).
void main() {
  final t0 = DateTime(2026, 11, 29, 18);
  DateTime at(int s) => t0.add(Duration(seconds: s));

  test('mediana z 60 s: chwilowe skoki napięcia pod obciążeniem nie zmieniają procentu', () {
    final b = BatteryTrack();
    for (var s = 0; s < 60; s++) {
      final dip = s % 10 == 0; // np. nadawanie / start GNSS
      b.add(at(s), dip ? 92 : 97, dip ? 3990 : 4100);
    }
    expect(b.pct, 97);
    expect(b.mv, 4100);
    expect(b.minMv, 3990);
  });

  test('101 % (USB) nie jest poziomem baterii', () {
    final b = BatteryTrack();
    b.add(at(0), 101, 4250);
    expect(b.pct, isNull);
    expect(b.charging(101), isTrue);
    expect(b.mv, 4250);
  });

  test('spadek na godzinę dopiero po 30 min; bez prognozy czasu pracy', () {
    final b = BatteryTrack();
    b.add(at(0), 99, 4180);
    b.add(at(600), 97, 4150);
    expect(b.dropPctPerHour, isNull);
    for (var s = 3540; s <= 3600; s += 10) {
      b.add(at(s), 91, 4020);
    }
    // 0.27.6: regresja z median minutowych (99 → 97 → 91 w godzinę) zamiast dwóch punktów.
    expect(b.dropPctPerHour, closeTo(8, 0.6));
    final csv = b.csvLines();
    expect(csv.firstWhere((l) => l.startsWith('bateria;spadek_proc_na_h_ta_sesja;')), isNot(contains('za_krotko')));
    expect(csv.last, contains('brak'));
  });

  test('0.27.6: noc 7 h SPORT 65 → 50 %: ~2,1 p.p./h, pojedynczy niski odczyt na starcie nie zmienia wyniku, ekstrapolacja tylko w CSV', () {
    final b = BatteryTrack();
    b.add(at(0), 60, 3800); // chwilowy spadek pod obciążeniem (start GNSS)
    for (var s = 5; s <= 7 * 3600; s += 30) {
      final p = 65 - (15 * s / (7 * 3600)).round();
      final mv = 3855 - (77 * s / (7 * 3600)).round();
      b.add(at(s), p, mv);
    }
    expect(b.dropPctPerHour, closeTo(2.15, 0.15));
    expect(b.dropMvPerHour, closeTo(11, 1.5));
    expect(b.extrapolatedHoursLeft, closeTo(50 / 2.15, 3));
    expect(b.csvLines().firstWhere((l) => l.contains('ekstrapolacja')), contains('orientacyjnie'));
  });

  test('0.27.6: krótki test (1 h) – bez ekstrapolacji', () {
    final b = BatteryTrack();
    for (var s = 0; s <= 3600; s += 30) {
      b.add(at(s), 90 - s ~/ 1800, 4000);
    }
    expect(b.dropPctPerHour, isNotNull);
    expect(b.extrapolatedHoursLeft, isNull);
  });
}
