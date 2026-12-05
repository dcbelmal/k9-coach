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
    expect(b.dropPctPerHour, closeTo(8, 0.01));
    final csv = b.csvLines();
    expect(csv, contains('bateria;spadek_proc_na_h_ta_sesja;8.0'));
    expect(csv.last, contains('brak'));
  });
}
