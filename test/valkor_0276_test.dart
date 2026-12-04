import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/collar/collar_link.dart';
import 'package:k9_coach/collar/field_test.dart';
import 'package:k9_coach/collar/mesh_proto.dart';
import 'package:k9_coach/gps/phone_location.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Wersja 0.27.6: testy H7 / H8 z 04.12.2026 – aplikacja pokazywała
/// „done 1800/255” i „done 381/255”, a kompletność historii jako nieznaną.
///
/// Przyczyna: Ack na SyncHistory ma 1-bajtowe pole value, firmware obcina
/// liczbę wpisów do 255 („255 lub więcej”). Aplikacja brała tę wartość jako
/// zapowiedź i nie korzystała z 16-bitowego pola `announced` w pakiecie
/// HistorySync (protokół 1.3), który firmware wysyła zaraz po Ack.
///
/// Symulacje bez prawdziwego Bluetooth – na urządzeniu potwierdza to test H7/H8.

final t0 = DateTime(2026, 12, 4, 10);
DateTime at(num s) => t0.add(Duration(milliseconds: (s * 1000).round()));
double north(double m) => 50 + m / 111195.0;

int _seq = 0;

Uint8List frame(int type, int flags, List<int> payload) {
  final b = BytesBuilder();
  final h = ByteData(16)
    ..setUint8(0, 0x56)
    ..setUint8(1, 1)
    ..setUint8(2, type)
    ..setUint8(3, flags)
    ..setUint32(4, 1, Endian.little)
    ..setUint32(8, ++_seq, Endian.little)
    ..setUint8(12, 0)
    ..setUint8(13, 1)
    ..setUint8(14, 2)
    ..setUint8(15, 0);
  b.add(h.buffer.asUint8List());
  b.add(payload);
  final body = b.toBytes();
  final c = valkorCrc16(body);
  return Uint8List.fromList([...body, c & 0xFF, c >> 8]);
}

Uint8List position(double lat, DateTime fix, {bool historical = false}) {
  final d = ByteData(36);
  final utc = fix.toUtc().millisecondsSinceEpoch;
  d
    ..setUint32(0, utc ~/ 1000, Endian.little)
    ..setUint16(4, utc % 1000, Endian.little)
    ..setInt32(6, (lat * 1e7).round(), Endian.little)
    ..setInt32(10, (20 * 1e7).round(), Endian.little)
    ..setInt32(14, 10000, Endian.little)
    ..setUint16(18, 100, Endian.little)
    ..setUint16(22, 180, Endian.little)
    ..setUint16(24, 60, Endian.little)
    ..setUint8(26, 20)
    ..setUint8(27, 1)
    ..setUint16(28, historical ? 0xFFFF : 5, Endian.little)
    ..setUint16(30, 3990, Endian.little)
    ..setUint8(32, 84)
    ..setUint16(33, 0, Endian.little);
  final flags = ValkorFlags.fixValid |
      ValkorFlags.timeValid |
      ValkorFlags.accEstimated |
      (historical ? ValkorFlags.historical : 0);
  return frame(1, flags, d.buffer.asUint8List());
}

Uint8List ack(int command, int value) => frame(5, 0, [command, 0, value, 0]);

/// Pakiet HistorySync (typ 12, protokół 1.3) – układ jak encodeHistorySync w firmware.
Uint8List historySync(int syncId, int state,
    {required int announced, int sent = 0, int unsent = 0, int inflight = 0, int overwrittenSinceSync = 0}) {
  final d = ByteData(34)
    ..setUint8(0, syncId)
    ..setUint8(1, state)
    ..setUint16(2, announced, Endian.little)
    ..setUint16(4, sent, Endian.little)
    ..setUint16(6, unsent, Endian.little)
    ..setUint16(8, inflight, Endian.little)
    ..setUint16(10, 1800, Endian.little)
    ..setUint32(12, 0, Endian.little)
    ..setUint32(16, 0, Endian.little)
    ..setUint32(20, 0, Endian.little)
    ..setUint32(24, overwrittenSinceSync, Endian.little)
    ..setUint32(28, 0, Endian.little)
    ..setUint8(32, 1)
    ..setUint8(33, 0);
  return frame(12, 0, d.buffer.asUint8List());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  late CollarLink c;
  late ValkorSession v;

  void hist(double lat, num fixS, num rxS) => c.handleValkor(position(lat, at(fixS), historical: true), now: at(rxS));
  void hs(Uint8List p, num s) => c.handleValkor(p, now: at(s));
  // Uwaga: start testu terenowego zeruje liczniki sesji – liczniki sprawdzamy wcześniej.
  RangeStats rangeAt({required DateTime now}) =>
      FieldTests.instance.start(FieldTestKind.bleRange, now: at(0), link: c).range(c, now: now);

  setUp(() async {
    _seq = 0;
    c = CollarLink.instance..resetForTest();
    c.deviceId = 'x';
    c.state = CollarState.connected;
    c.valkorWriteOverride = (d) async {};
    c.writeOverride = (d) async {};
    c.sessionStart = at(-4000); // aplikacja działała przez cały test (~2 h)
    c.handleEvents([const MeshMyInfo(1)], now: at(0));
    await PhoneLocation.instance.resetForTest();
    FieldTests.instance.resetForTest();
    v = c.valkor ??= ValkorSession(at(0));
    // SetDetail z jawnym potwierdzaniem historii (aplikacja 0.27.4+, firmware 0.1.3+).
    c.handleValkor(ack(ValkorCmd.setDetail, 3), now: at(0.1));
  });
  tearDown(() async {
    FieldTests.instance.resetForTest();
    c.resetForTest();
    await PhoneLocation.instance.resetForTest();
  });

  test('H7: 1800 wpisów – zapowiedź 1800 z HistorySync, nie 255 z Ack; historia kompletna', () {
    expect(v.historyExplicitAck, isTrue);
    // Stan sprzed prośby (wysłany po SetDetail): poprzednie pobranie 4 zakończone.
    hs(historySync(4, ValkorHistorySync.complete, announced: 12, sent: 12), 0.2);
    v.onHistoryRequested(at(1));
    hs(ack(ValkorCmd.syncHistory, 255), 1.05);
    expect(v.historyExpectedLabel, '≥255', reason: 'z samego Ack znamy tylko dolną granicę');
    hs(historySync(5, ValkorHistorySync.sending, announced: 1800, unsent: 1800), 1.06);
    expect(v.historyExpected, 1800);
    expect(v.historyExpectedExact, isTrue);
    expect(v.historyExpectedSource, 'fw');
    expect(v.historySyncIdThis, 5);
    // Odstęp 2 s między wpisami, ~1 h od początku sesji.
    for (var i = 0; i < 1800; i++) {
      hist(north(1 + i * 0.01), -3700 + 2 * i, 2 + i * 0.012);
    }
    hs(historySync(5, ValkorHistorySync.waitingAck, announced: 1800, sent: 1800, inflight: 1800), 24);
    hs(historySync(5, ValkorHistorySync.complete, announced: 1800, sent: 1800), 24.5);
    expect(v.historySync, HistorySync.done);
    expect(v.historyReceivedThisSync, 1800);
    expect(v.historyRecovered, 1800, reason: '1800 unikalnych pozycji przyjętych do trasy');
    expect(v.historyComplete, isTrue);
    expect(rangeAt(now: at(25)).historyState, 'done 1800/1800 kompletna');
    final csv = v.csvLines().join('\n');
    expect(csv, contains('historia_zapowiedziana_ostatnio;1800'));
    expect(csv, contains('historia_zapowiedziana_zrodlo;fw'));
    expect(csv, contains('historia_kompletna;1'));
  });

  test('H8: pobieranie przerwane rozłączeniem, drugie pobranie 381/381 kompletne', () {
    v.onHistoryRequested(at(1));
    hs(ack(ValkorCmd.syncHistory, 255), 1.05);
    hs(historySync(8, ValkorHistorySync.sending, announced: 1254, unsent: 1254), 1.06);
    for (var i = 0; i < 976; i++) {
      hist(north(1), -2600 + 2 * i, 2 + i * 0.01);
    }
    v.onDisconnected();
    expect(v.historySync, HistorySync.idle);
    // Po ponownym połączeniu SetDetail wysyła stan przerwanego pobrania 8.
    hs(historySync(8, ValkorHistorySync.interrupted, announced: 1254, sent: 976, unsent: 381), 60);
    v.onHistoryRequested(at(60.5));
    // Spóźniony pakiet poprzedniego pobrania przed Ack – nie może ustawić zapowiedzi.
    hs(historySync(8, ValkorHistorySync.interrupted, announced: 1254, sent: 976, unsent: 381), 60.55);
    expect(v.historyExpected, isNull);
    hs(ack(ValkorCmd.syncHistory, 255), 60.6);
    hs(historySync(9, ValkorHistorySync.sending, announced: 381, unsent: 381), 60.61);
    expect(v.historyExpected, 381);
    for (var i = 0; i < 381; i++) {
      // 74 pierwsze to wpisy wysłane przed rozłączeniem, ale niepotwierdzone (duplikaty).
      final k = i < 74 ? 902 + i : 976 + (i - 74);
      hist(north(1), -2600 + 2 * k, 61 + i * 0.01);
    }
    hs(historySync(9, ValkorHistorySync.complete, announced: 381, sent: 381), 66);
    expect(v.historySync, HistorySync.done);
    expect(v.historyComplete, isTrue);
    expect(v.historyDuplicates, 74, reason: 'duplikaty nadal pomijane');
    expect(v.historyRecovered, 976 + 307, reason: '1283 unikalne wpisy jak w teście H8');
    expect(rangeAt(now: at(67)).historyState, 'done 381/381 kompletna');
  });

  test('stary firmware / brak HistorySync: Ack 255 = dolna granica, kompletność nieznana (bez zgadywania)', () {
    c.handleValkor(ack(ValkorCmd.setDetail, 0), now: at(0.15));
    v.historyExplicitAck = false;
    v.onHistoryRequested(at(1));
    hs(ack(ValkorCmd.syncHistory, 255), 1.05);
    for (var i = 0; i < 300; i++) {
      hist(north(1), -700 + 2 * i, 1.1 + i * 0.01);
    }
    expect(v.historyDoneDue(at(4.0)), isFalse);
    expect(v.historyDoneDue(at(7.2)), isTrue);
    v.onHistoryDone(at(7.2));
    expect(v.historyExpectedLabel, '≥255');
    expect(v.historyExpectedSource, 'ack_min');
    expect(v.historyComplete, isNull);
    expect(rangeAt(now: at(8)).historyState, 'done 300/≥255');
  });

  test('Ack poniżej 255: dokładna liczba jak dotąd (zgodność z firmware 0.1.2)', () {
    v.historyExplicitAck = false;
    v.onHistoryRequested(at(1));
    hs(ack(ValkorCmd.syncHistory, 40), 1.05);
    expect(v.historyExpectedSource, 'ack');
    for (var i = 0; i < 40; i++) {
      hist(north(1), -100 + 2 * i, 1.1 + i * 0.01);
    }
    expect(v.historyDoneDue(at(1.6)), isTrue);
    v.onHistoryDone(at(1.6));
    expect(v.historyComplete, isTrue);
  });

  test('zgubiony Ack: HistorySync z nowym identyfikatorem i stanem „wysyłanie” też ustala zapowiedź', () {
    hs(historySync(4, ValkorHistorySync.complete, announced: 10, sent: 10), 0.2);
    v.onHistoryRequested(at(1));
    hs(historySync(5, ValkorHistorySync.sending, announced: 700, unsent: 700), 1.06);
    expect(v.historyExpected, 700);
    expect(v.historySyncIdThis, 5);
  });

  test('nadpisanie w trakcie pobierania: mniej niż zapowiedziano = niekompletna (bez poprawiania wartości)', () {
    v.onHistoryRequested(at(1));
    hs(ack(ValkorCmd.syncHistory, 255), 1.05);
    hs(historySync(3, ValkorHistorySync.sending, announced: 1800, unsent: 1800), 1.06);
    for (var i = 0; i < 1790; i++) {
      hist(north(1), -3700 + 2 * i, 2 + i * 0.01);
    }
    hs(historySync(3, ValkorHistorySync.complete, announced: 1800, sent: 1790, overwrittenSinceSync: 10), 30);
    expect(v.historySync, HistorySync.done);
    expect(v.historyComplete, isFalse);
    expect(rangeAt(now: at(31)).historyState, 'done 1790/1800 niekompletna');
  });

  test('H7 – kompletność: przerwa 115 min, odzyskane ostatnie 60 min, początek nadpisany (nie 100%)', () {
    c.sessionStart = at(-8000);
    // Na żywo do chwili -6900 s, potem rozłączenie na 115 min.
    for (var s = -6960; s <= -6900; s++) {
      c.handleValkor(position(north(0), at(s)), now: at(s + 0.02));
    }
    v.onDisconnected();
    c.handleValkor(position(north(0), at(0)), now: at(0.02)); // pierwszy pomiar na żywo po połączeniu
    v.onHistoryRequested(at(1));
    hs(ack(ValkorCmd.syncHistory, 255), 1.05);
    hs(historySync(6, ValkorHistorySync.sending, announced: 1800, unsent: 1800, overwrittenSinceSync: 1679), 1.06);
    // W pamięci 1800 wpisów co 2 s: od -3600 s do -2 s.
    for (var i = 0; i < 1800; i++) {
      hist(north(0), -3600 + 2 * i, 2 + i * 0.01);
    }
    hs(historySync(6, ValkorHistorySync.complete, announced: 1800, sent: 1800, overwrittenSinceSync: 1679), 30);
    final g = v.historyCoverage.lastClosed!;
    final r = g.report();
    expect(r.gapSec, closeTo(6900, 0.1));
    expect(g.received, 1800);
    expect(g.overwritten, 1679);
    expect(r.coveredSec, closeTo(3600, 3));
    expect(r.lostAtStartSec, closeTo(3300, 1));
    expect(r.lostAtStartCause, 'nadpisanie');
    expect(r.percent, closeTo(52.2, 0.5));
    expect(r.holes, 0);
    final rows = FieldTest.historyGapRows(c);
    expect(rows.firstWhere((x) => x.$1 == 'Odzyskano z przerwy').$2, '52%');
    expect(v.historyGapCsv().single, contains(';1679;52.2'));
  });

  test('H8 – dwie przerwy, druga w trakcie pobierania: historia trafia do właściwej przerwy, 100%', () {
    for (var s = -2600; s <= -2590; s++) {
      c.handleValkor(position(north(0), at(s)), now: at(s + 0.02));
    }
    v.onDisconnected(); // 41 min 49 s
    c.handleValkor(position(north(0), at(-81)), now: at(-80.98));
    v.onHistoryRequested(at(-80));
    for (var i = 0; i < 600; i++) {
      hist(north(0), -2590 + 2 * i, -79 + i * 0.01);
    }
    v.onDisconnected(); // drugie rozłączenie 52 s
    c.handleValkor(position(north(0), at(-28)), now: at(-27.98));
    v.onHistoryRequested(at(-27));
    for (var i = 600; i < 1255; i++) {
      hist(north(0), -2590 + 2 * i, -26 + i * 0.01);
    }
    for (var s = -80; s < -28; s += 2) {
      hist(north(0), s, -10);
    }
    final gs = v.historyCoverage.gaps;
    expect(gs, hasLength(2));
    expect(gs[0].report().percent, greaterThan(99));
    expect(gs[1].report().percent, greaterThan(95));
    expect(gs[0].report().holes, 0);
  });

  test('CSV: duplikaty historii w podsumowaniu testu = w sesji; oczekiwanie na pierwszą pozycję osobno; UTC', () {
    final ft = FieldTests.instance.start(FieldTestKind.reconnect, now: at(0), link: c);
    for (var s = 30; s <= 60; s++) {
      c.handleValkor(position(north(0), at(s)), now: at(s + 0.02));
    }
    v.onHistoryRequested(at(61));
    hs(ack(ValkorCmd.syncHistory, 20), 61.05);
    for (var i = 0; i < 10; i++) {
      hist(north(0), -100 + 2 * i, 61.1 + i * 0.01);
    }
    for (var i = 0; i < 10; i++) {
      hist(north(0), -100 + 2 * i, 62.1 + i * 0.01); // ponownie wysłane, niepotwierdzone
    }
    final sum = ft.summary(c, now: at(63));
    expect(v.historyDuplicates, 10);
    expect(sum.historyDuplicates, v.historyDuplicates);
    expect(sum.historical, 20);
    expect(sum.initialWaitSec, closeTo(30, 0.1));
    expect(sum.maxGapSec, lessThan(3), reason: 'oczekiwanie na pierwszą pozycję nie jest przerwą transmisji');
    final csv = ft.csv(c, now: at(63));
    expect(csv, startsWith('csv;schemat;2'));
    expect(csv, contains('podsumowanie_testu;historia_duplikaty;10'));
    expect(csv, contains('podsumowanie_testu;oczekiwanie_na_pierwsza_pozycje_s;30.'));
    final row = csv.split('\n').firstWhere((l) => l.contains(';ok;') || l.contains(';postoj;'));
    expect(row.split(';').first, endsWith('Z'));
  });
}
