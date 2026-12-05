import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/collar/collar_link.dart';
import 'package:k9_coach/collar/mesh_proto.dart';
import 'package:k9_coach/gps/phone_location.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Wersja 0.27.6 (sekcja 6): stan GNSS oddzielony od Bluetooth.
/// Pomocnicze ramki jak w valkor_0276_test.dart.
/// (H7 / H8 z 04.12.2026 – aplikacja pokazywała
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

Uint8List position(double lat, DateTime fix, {bool historical = false, int fixId = 0, double speed = 0}) {
  final d = ByteData(36);
  final utc = fix.toUtc().millisecondsSinceEpoch;
  d
    ..setUint32(0, utc ~/ 1000, Endian.little)
    ..setUint16(4, utc % 1000, Endian.little)
    ..setInt32(6, (lat * 1e7).round(), Endian.little)
    ..setInt32(10, (20 * 1e7).round(), Endian.little)
    ..setInt32(14, 10000, Endian.little)
    ..setUint16(18, (speed * 100).round(), Endian.little)
    ..setUint16(22, 180, Endian.little)
    ..setUint16(24, 60, Endian.little)
    ..setUint8(26, 20)
    ..setUint8(27, 1)
    ..setUint16(28, historical ? 0xFFFF : 5, Endian.little)
    ..setUint16(30, 3990, Endian.little)
    ..setUint8(32, 84)
    ..setUint16(33, fixId, Endian.little);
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

  setUp(() async {
    _seq = 0;
    c = CollarLink.instance..resetForTest();
    c.deviceId = 'x';
    c.state = CollarState.connected;
    c.valkorWriteOverride = (d) async {};
    c.writeOverride = (d) async {};
    c.sessionStart = at(-60);
    c.handleEvents([const MeshMyInfo(1)], now: at(0));
    await PhoneLocation.instance.resetForTest();
    c.valkor ??= ValkorSession(at(0));
  });
  tearDown(() async {
    c.resetForTest();
    await PhoneLocation.instance.resetForTest();
  });

  /// Pomiary na żywo co 1 s; numer pomiaru GNSS = sekunda + [idBase].
  void live(int from, int to, {int idBase = 100}) {
    for (var s = from; s <= to; s++) {
      c.handleValkor(position(north(0.1 * (s % 3)), at(s), fixId: s + idBase), now: at(s + 0.02));
    }
  }

  void disconnect() {
    c.state = CollarState.lost;
    c.valkor!.onDisconnected();
  }

  void reconnect() {
    c.state = CollarState.connected;
    for (final n in c.nodes.values) {
      n.reconnectCheckPending = true; // jak w _openInner
    }
  }

  GnssState? q() => c.dog!.fix!.gnssState;

  test('H5–H8: rozłączenie 2 min przy ciągłym fixie – bez stabilizacji, bez powiększonej niepewności', () {
    live(1, 60);
    expect(c.dog!.fix!.trusted, isTrue);
    expect(q(), GnssState.reliable);
    final sigmaBefore = c.dog!.fix!.sigmaM!;
    disconnect();
    // W czasie rozłączenia: GNSS szary (nieznany), nie czerwony.
    final g = c.indicators(now: at(90)).firstWhere((i) => i.name == 'GNSS trackera');
    expect(g.level, IndicatorLevel.na);
    expect(g.text, contains('stan nieznany'));
    expect(g.text, contains('ostatni fix'));
    expect(c.status(now: at(90)), isNot(DogLink.gnssLost));
    reconnect();
    // Tracker liczył pomiary cały czas: numer rośnie o 1/s.
    live(180, 185);
    expect(c.dog!.fix!.trusted, isTrue, reason: 'pierwszy pomiar po połączeniu od razu wiarygodny');
    expect(q(), GnssState.reliable);
    expect(c.dog!.fix!.sigmaM!, lessThan(sigmaBefore + 1));
    expect(c.dog!.lastContinuity, isTrue);
    expect(c.dog!.trust.stabilizations, 1, reason: 'tylko pierwsza stabilizacja po starcie');
    final g2 = c.indicators(now: at(185.5)).firstWhere((i) => i.name == 'GNSS trackera');
    expect(g2.level, IndicatorLevel.ok);
  });

  test('restart trackera w czasie rozłączenia (numeracja od nowa) – ostrożna walidacja, stabilizacja', () {
    live(1, 60);
    disconnect();
    reconnect();
    live(180, 190, idBase: -175); // numery 5..15 – tracker uruchomił się ponownie
    expect(c.dog!.lastContinuity, isFalse);
    expect(c.dog!.trust.stabilizations, 2);
  });

  test('utracone epoki GNSS w przerwie (numer wzrósł za mało) – odzyskanie sygnału, nie ciągłość', () {
    live(1, 60);
    disconnect();
    reconnect();
    live(180, 185, idBase: 100 - 60); // brakuje 60 z 120 epok
    expect(c.dog!.lastContinuity, isFalse);
    // Bez dowodu ciągłości: okres odzyskania sygnału (powiększona niepewność).
    expect(c.nodes[1]!.qValkor.lastAssessment!.recovering, isTrue);
  });

  test('gnssContinuous: zawijanie licznika 65535 → 1', () {
    CollarFix fx(int s, int id) => CollarFix(1, 50, 20, at(s), fixId: id, source: FixSource.valkor);
    expect(CollarLink.gnssContinuous(fx(0, 65500), fx(100, 65)), isTrue);
    expect(CollarLink.gnssContinuous(fx(0, 100), fx(100, 200)), isTrue);
    expect(CollarLink.gnssContinuous(fx(0, 100), fx(100, 150)), isFalse);
    expect(CollarLink.gnssContinuous(fx(0, 100), fx(100, 200), periodSec: 5), isFalse);
    expect(CollarLink.gnssContinuous(fx(0, 100), fx(100, 120), periodSec: 5), isTrue);
    expect(CollarLink.gnssContinuous(fx(0, 0), fx(100, 200)), isFalse, reason: 'brak numeru = nie wiadomo');
  });

  test('łączność jest, tracker nic nie zgłasza, pomiarów brak – szary, nie czerwony', () {
    live(1, 10);
    final g = c.indicators(now: at(40)).firstWhere((i) => i.name == 'GNSS trackera');
    expect(g.level, isNot(IndicatorLevel.bad));
  });
}
