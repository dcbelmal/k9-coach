import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/collar/collar_link.dart';
import 'package:k9_coach/collar/mesh_proto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Wersja 0.27.5: zgłoszenie z 30.11.2026 – po wgraniu firmware 0.1.3 telefon łączył się
/// przez Bluetooth, ale usługi Valkor nie było (GATT INVALID HANDLE przy subskrypcji,
/// pętla ponownych połączeń co ~6 s).
///
/// Symulacje logiki aplikacji bez prawdziwego Bluetooth: odświeżenie pamięci GATT i
/// zachowanie na telefonie potwierdza dopiero test z trackerem.

final t0 = DateTime(2026, 11, 30, 9);
DateTime at(num s) => t0.add(Duration(milliseconds: (s * 1000).round()));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});
  late CollarLink c;

  setUp(() {
    c = CollarLink.instance..resetForTest();
    c.deviceId = 'x';
    c.state = CollarState.connected;
    c.valkorWriteOverride = (d) async {};
    c.writeOverride = (d) async {};
    c.handleEvents([const MeshMyInfo(1)], now: at(0));
  });
  tearDown(() => c.resetForTest());

  test('UUID usług zgodne z firmware (Meshtastic 2.7.15 BluetoothCommon.h, Valkor PROTOKOL.md)', () {
    expect(MeshBle.service, '6ba1b218-15a8-461f-9fa8-5dcae273eafd');
    expect(MeshBle.fromNum, 'ed9da18c-a800-4f66-a670-aa7547e34453');
    expect(MeshBle.toRadio, 'f75c76d2-129e-4dad-a1dd-7866124401e7');
    expect(MeshBle.fromRadio, '2c55e69e-4993-11ed-b878-0242ac120002');
    expect(ValkorBle.service, '56410001-9136-4498-8cd8-64b60999c24d');
    expect(ValkorBle.data, '56410002-9136-4498-8cd8-64b60999c24d');
    expect(ValkorBle.command, '56410003-9136-4498-8cd8-64b60999c24d');
    expect(DisBle.softwareRev, '00002a28-0000-1000-8000-00805f9b34fb');
  });

  test('Software Revision rozpoznaje firmware Valkor (0.1.2, 0.1.3, 0.1.3b) i zwykły Meshtastic', () {
    expect(CollarLink.revIsValkor('Valkor Track 0.1.3-alpha b20 743c2f5 / Meshtastic 2.7.15.567b8ea'), isTrue);
    expect(CollarLink.revIsValkor('Valkor Track 0.1.2-alpha b17 5c8a2c5 / Meshtastic 2.7.15.567b8ea'), isTrue);
    expect(CollarLink.revIsValkor('Valkor Track 0.1.3b-alpha b21 abcdef0 / Meshtastic 2.7.15.567b8ea'), isTrue);
    expect(CollarLink.revIsValkor(null), isFalse);
    expect(CollarLink.revIsValkor('2.7.15.567b8ea'), isFalse);
  });

  test('firmware Valkor bez usługi Valkor: stan „tracker niezgodny”, nie „połączona i sprawna”', () {
    c.valkorService = ValkorService.missing;
    final ind = c.indicators(now: at(5)).firstWhere((i) => i.name == 'Valkor BLE');
    expect(ind.level, IndicatorLevel.bad);
    expect(ind.text, contains('tracker niezgodny'));
  });

  test('zwykły Meshtastic: bez usługi Valkor pokazany jako „zwykły Meshtastic”', () {
    c.valkorService = ValkorService.notValkor;
    final ind = c.indicators(now: at(5)).firstWhere((i) => i.name == 'Valkor BLE');
    expect(ind.level, IndicatorLevel.na);
    expect(ind.text, contains('zwykły Meshtastic'));
  });

  test('błąd subskrypcji w kolejnych połączeniach: najwyżej 3 wymuszone ponowne połączenia, potem koniec pętli', () {
    final v = c.valkor ??= ValkorSession(at(0));
    v
      ..onDetected(at(0))
      ..onSubscribeError(at(0.3), 'GATT INVALID HANDLE');
    // Pierwsze połączenia: jak w 0.27.3 – szybkie ponowne połączenie (martwe łącze po wyłączeniu Bluetooth).
    expect(c.recoveryActionDue(at(2.1)), RecoveryAction.reconnect);
    c.diag.valkorDeadConnects = CollarLink.valkorMaxDeadConnects;
    expect(c.valkorReconnectAllowed, isFalse);
    expect(c.recoveryActionDue(at(2.1)), RecoveryAction.none);
    expect(c.recoveryActionDue(at(120)), RecoveryAction.none, reason: 'brak pętli rozłączeń co ~6 s');
    final ind = c.indicators(now: at(120)).firstWhere((i) => i.name == 'Valkor BLE');
    expect(ind.level, IndicatorLevel.bad);
    expect(ind.text, contains('wstrzymano ponowne łączenie'));
  });

  test('pierwszy pakiet Valkor zeruje licznik martwych połączeń', () {
    final v = c.valkor ??= ValkorSession(at(0));
    v
      ..onDetected(at(0))
      ..onSubscribed(at(0.2));
    c.diag.valkorDeadConnects = 3;
    c.handleValkor(_status(), now: at(1));
    expect(c.diag.valkorDeadConnects, 0);
    expect(c.valkorReconnectAllowed, isTrue);
  });

  test('odczyty kolejki Meshtastic nadal pilnują łącza, gdy kanał Valkor jest wyłączony z odzyskiwania', () {
    final v = c.valkor ??= ValkorSession(at(0));
    v
      ..onDetected(at(0))
      ..onSubscribeError(at(0.3), 'GATT INVALID HANDLE');
    c.diag.valkorDeadConnects = CollarLink.valkorMaxDeadConnects;
    for (var i = 0; i < LinkRecovery.readFailLimit; i++) {
      c.noteReadFailForTest();
    }
    expect(c.recoveryActionDue(at(5)), RecoveryAction.reconnect);
  });

  test('CSV diagnostyki ma wiersze usługi Valkor, odświeżeń GATT i błędów subskrypcji', () {
    c.diag
      ..softwareRev = 'Valkor Track 0.1.3-alpha b20 743c2f5 / Meshtastic 2.7.15.567b8ea'
      ..valkorService = ValkorService.missing.name
      ..gattRefreshes = 1
      ..valkorSubscribeErrors = 8;
    final csv = c.diag.csv();
    expect(csv, contains('bluetooth;wersja_oprogramowania_dis;Valkor Track 0.1.3-alpha b20 743c2f5 / Meshtastic 2.7.15.567b8ea'));
    expect(csv, contains('bluetooth;usluga_valkor;missing'));
    expect(csv, contains('bluetooth;odswiezenia_pamieci_gatt;1'));
    expect(csv, contains('bluetooth;bledy_subskrypcji_valkor;8'));
    expect(BleEvent.gattRefresh, 'odswiezenie_uslug_gatt');
  });
}

int _seq = 0;

/// Pakiet nieznanego typu (nowsze firmware) – nagłówek v1 jak w protokole 1.2 i 1.3.
Uint8List _status() {
  final body = BytesBuilder();
  final h = ByteData(16)
    ..setUint8(0, 0x56)
    ..setUint8(1, 1)
    ..setUint8(2, 0x70)
    ..setUint8(3, 0)
    ..setUint32(4, 1, Endian.little)
    ..setUint32(8, ++_seq, Endian.little)
    ..setUint8(12, 0)
    ..setUint8(13, 1)
    ..setUint8(14, 2)
    ..setUint8(15, 0);
  body.add(h.buffer.asUint8List());
  body.add(List.filled(4, 0));
  final b = body.toBytes();
  final crc = valkorCrc16(b);
  return Uint8List.fromList([...b, crc & 0xff, crc >> 8]);
}
