import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/collar/collar_link.dart';
import 'package:k9_coach/collar/mesh_proto.dart';
import 'package:k9_coach/collar/valkor_proto.dart';
import 'package:k9_coach/collar/valkor_session.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Wersja 0.27.4 + firmware 0.1.3: stan odbiornika GNSS (pakiet GnssHealth),
/// blokada wyłączania GPS przyciskiem, komendy GNSS_CONTROL.
///
/// Symulacje logiki aplikacji bez prawdziwego Bluetooth. To, że trzy kliknięcia
/// przycisku nie wyłączają GPS na prawdziwym trackerze, potwierdza tylko test
/// H3 / H14 (docs/TESTY.md w repozytorium firmware).

final t0 = DateTime(2026, 11, 29, 20);
DateTime at(num s) => t0.add(Duration(milliseconds: (s * 1000).round()));

int _seq = 0;

Uint8List frame(int type, List<int> payload) {
  final h = ByteData(16)
    ..setUint8(0, 0x56)
    ..setUint8(1, 1)
    ..setUint8(2, type)
    ..setUint8(3, 0)
    ..setUint32(4, 1, Endian.little)
    ..setUint32(8, ++_seq, Endian.little)
    ..setUint8(12, 0)
    ..setUint8(13, 1)
    ..setUint8(14, 3)
    ..setUint8(15, 0);
  final body = Uint8List.fromList([...h.buffer.asUint8List(), ...payload]);
  final c = valkorCrc16(body);
  return Uint8List.fromList([...body, c & 0xFF, c >> 8]);
}

Uint8List info(int caps) {
  final d = ByteData(24)
    ..setUint8(0, 1)
    ..setUint16(2, caps, Endian.little)
    ..setUint16(4, 1000, Endian.little)
    ..setUint16(6, 1800, Endian.little);
  final up = '2.7.15'.codeUnits;
  for (var i = 0; i < up.length; i++) {
    d.setUint8(8 + i, up[i]);
  }
  return frame(3, d.buffer.asUint8List());
}

Uint8List gnssHealth(int state, {int mode = 1, int flags = 0x37, int startKind = 1, int bytes = 5000, int lines = 70}) {
  final d = ByteData(46)
    ..setUint8(0, state)
    ..setUint8(1, mode)
    ..setUint8(2, 0)
    ..setUint8(3, 13)
    ..setUint8(4, flags)
    ..setUint8(5, startKind)
    ..setUint8(11, startKind == 6 ? 4 : 0)
    ..setUint32(12, bytes, Endian.little)
    ..setUint32(16, lines, Endian.little)
    ..setUint32(20, 100, Endian.little)
    ..setUint32(28, 31000, Endian.little)
    ..setUint16(34, 0xFFFF, Endian.little)
    ..setUint16(36, 0xFFFF, Endian.little)
    ..setUint16(40, 1, Endian.little);
  return frame(11, d.buffer.asUint8List());
}

const allCaps = ValkorCap.gnssHealth | ValkorCap.historyAck | ValkorCap.cmdQueue | ValkorCap.gnssLocked;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  late CollarLink c;
  final writes = <Uint8List>[];

  setUp(() {
    _seq = 0;
    writes.clear();
    c = CollarLink.instance..resetForTest();
    c.deviceId = 'x';
    c.state = CollarState.connected;
    c.valkorWriteOverride = (d) async => writes.add(Uint8List.fromList(d));
    c.writeOverride = (d) async {};
    c.handleEvents([const MeshMyInfo(1)], now: at(0));
  });
  tearDown(() => c.resetForTest());

  group('GnssHealth 0.1.3', () {
    test('pakiet: blokada GPS, włączenie przy starcie, automatyczne włączenie', () {
      final p = decodeValkor(gnssHealth(9, flags: 0x20 | 0x40 | 0x07, startKind: 6)) as ValkorGnssHealthPacket;
      expect(p.state, ValkorGnssHealth.fix);
      expect(p.keepEnabled, isTrue);
      expect(p.forcedAtBoot, isTrue);
      expect(ValkorGnssHealthPacket.startKindCsv(p.startKind), 'auto_wlaczenie');
      expect(p.lastLevel, 4);
      final old = decodeValkor(gnssHealth(9, flags: 0x07)) as ValkorGnssHealthPacket;
      expect(old.keepEnabled, isFalse);
      expect(old.forcedAtBoot, isFalse);
    });

    test('pięć stanów diagnozy: wyłączony / szuka / brak NMEA / pozycja / odzyskiwanie', () {
      expect(ValkorGnssHealth.disabledByConfig.category, 'gnss_wylaczony');
      expect(ValkorGnssHealth.noFix.category, 'szuka_satelitow');
      expect(ValkorGnssHealth.noData.category, 'brak_komunikacji_nmea');
      expect(ValkorGnssHealth.badData.category, 'brak_komunikacji_nmea');
      expect(ValkorGnssHealth.failed.category, 'brak_komunikacji_nmea');
      expect(ValkorGnssHealth.fix.category, 'prawidlowa_pozycja');
      expect(ValkorGnssHealth.recovering.category, 'odzyskiwanie');
      expect(ValkorGnssHealth.poweredDown.category, 'inne'); // ECO: planowe uśpienie to nie awaria
      expect(ValkorGnssHealth.poweredDown.receiverFault, isFalse);
      expect(ValkorGnssHealth.noFix.receiverFault, isFalse);
    });

    test('„szukam satelitów” nie jest mylone z brakiem komunikacji', () {
      c.handleValkor(info(allCaps), now: at(1));
      c.handleValkor(gnssHealth(8), now: at(2));
      expect(c.gnssProblem(at(2)), isNull);
      c.handleValkor(gnssHealth(6, bytes: 0, lines: 0), now: at(3));
      expect(c.gnssProblem(at(3)), contains('NMEA'));
      c.handleValkor(gnssHealth(1, mode: 0), now: at(4));
      expect(c.gnssProblem(at(4)), contains('wyłączony'));
      c.handleValkor(gnssHealth(10, startKind: 6), now: at(5));
      expect(c.gnssProblem(at(5)), contains('Odzyskiwanie'));
      c.handleValkor(gnssHealth(9, startKind: 6), now: at(6));
      expect(c.gnssProblem(at(6)), isNull);
    });

    test('CSV i diagnostyka pokazują blokadę i automatyczne włączenie', () {
      c.handleValkor(info(allCaps), now: at(1));
      c.handleValkor(gnssHealth(9, flags: 0x77, startKind: 6), now: at(2));
      final v = c.valkor!;
      final csv = v.gnssHealthCsv();
      expect(csv, contains('valkor_gnss;stan_diagnoza;prawidlowa_pozycja'));
      expect(csv, contains('valkor_gnss;blokada_wylaczenia;1'));
      expect(csv, contains('valkor_gnss;wlaczony_przez_firmware_przy_starcie;1'));
      final rows = v.rows().map((r) => r.$1).toList();
      expect(rows, contains('Blokada wyłączenia GPS'));
      expect(rows, contains('Ostatnie włączenie GPS'));
      expect(ValkorSession.gnssHealthText(ValkorGnssHealth.fix), 'Prawidłowa pozycja GPS');
    });

    test('stary firmware: GPS wyłączony w konfiguracji Meshtastic nadal rozpoznany', () {
      c.handleValkor(info(ValkorCap.fixDetail), now: at(1));
      expect(c.valkor!.supportsGnssHealth, isFalse);
      expect(c.gnssProblem(at(1)), isNull);
    });

    test('GNSS_CONTROL: komenda z tokenem; stary firmware dostaje wyjaśnienie', () async {
      c.handleValkor(info(allCaps), now: at(1));
      expect(await c.gnssControl(1), isNull);
      expect(writes, isNotEmpty);
      expect(writes.last[2], ValkorCmd.gnssControl);
      expect(writes.last[4], 1);
      c.resetForTest();
      c.deviceId = 'x';
      c.state = CollarState.connected;
      c.handleValkor(info(ValkorCap.fixDetail), now: at(2));
      expect(await c.gnssControl(1), contains('0.1.3'));
    });
  });

  group('Bluetooth: przyczyny rozłączeń', () {
    test('kod systemu → czytelna przyczyna w CSV', () {
      expect(CollarDiagnostics.disconnectReason('connectionTimeout', 8), 'utrata_zasiegu 8');
      expect(CollarDiagnostics.disconnectReason('deviceDisconnected', 19), 'tracker_zamknal 19');
      expect(CollarDiagnostics.disconnectReason(null, null), 'bez_kodu');
      final d = CollarDiagnostics();
      d.noteDisconnect('utrata_zasiegu 8', at(10));
      d.noteDisconnect('utrata_zasiegu 8', at(20));
      final csv = d.csv();
      expect(csv, contains('bluetooth;rozlaczenia_wg_przyczyny;utrata_zasiegu 8=2'));
      expect(csv, contains('bluetooth;phy_rzeczywiste;niedostepne'));
    });
  });
}
