import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/collar/dfu_package.dart';
import 'package:k9_coach/collar/firmware_updater.dart';

/// Firmware testowy: wektor stosu i resetu jak w prawdziwym T1000-E (S140 7.3.0,
/// aplikacja od 0x27000) i napis wersji jak w Valkor Track.
Uint8List fakeFirmware({String text = 'Valkor Track 0.1.5', int reset = 0x7d8ad, int size = 4096}) {
  final b = Uint8List(size);
  final d = ByteData.sublistView(b);
  d.setUint32(0, 0x20040000, Endian.little);
  d.setUint32(4, reset, Endian.little);
  final t = ascii.encode(text);
  b.setRange(100, 100 + t.length, t);
  for (var i = 200; i < size; i++) {
    b[i] = (i * 7) & 0xFF;
  }
  return b;
}

Uint8List initPacket(int crc, {int devType = 0x52, List<int> sds = const [0x0123]}) {
  final b = ByteData(12 + sds.length * 2);
  b.setUint16(0, devType, Endian.little);
  b.setUint16(2, 0xFFFF, Endian.little);
  b.setUint32(4, 0xFFFFFFFF, Endian.little);
  b.setUint16(8, sds.length, Endian.little);
  for (var i = 0; i < sds.length; i++) {
    b.setUint16(10 + i * 2, sds[i], Endian.little);
  }
  b.setUint16(10 + sds.length * 2, crc, Endian.little);
  return b.buffer.asUint8List();
}

Uint8List makeZip({
  Uint8List? fw,
  int? datCrc,
  int? manifestCrc,
  int devType = 0x52,
  List<int> sds = const [0x0123],
  bool withSoftDevice = false,
  bool withManifest = true,
}) {
  final f = fw ?? fakeFirmware();
  final crc = DfuPackage.crc16Ccitt(f);
  final manifest = {
    'manifest': {
      'application': {
        'bin_file': 'firmware.bin',
        'dat_file': 'firmware.dat',
        'init_packet_data': {
          'application_version': 4294967295,
          'device_revision': 65535,
          'device_type': devType,
          'firmware_crc16': manifestCrc ?? crc,
          'softdevice_req': sds,
        },
      },
      if (withSoftDevice) 'softdevice': {'bin_file': 'sd.bin', 'dat_file': 'sd.dat'},
      'dfu_version': 0.5,
    }
  };
  final a = Archive();
  if (withManifest) a.addFile(ArchiveFile.string('manifest.json', jsonEncode(manifest)));
  a.addFile(ArchiveFile.bytes('firmware.bin', f));
  a.addFile(ArchiveFile.bytes('firmware.dat', initPacket(datCrc ?? crc, devType: devType, sds: sds)));
  return Uint8List.fromList(ZipEncoder().encodeBytes(a));
}

void main() {
  test('CRC-16 jak w bootloaderze Nordic (wektor CCITT-FALSE)', () {
    expect(DfuPackage.crc16Ccitt(ascii.encode('123456789')), 0x29B1);
  });

  test('poprawna paczka Valkor: wersja, rozmiar, CRC', () {
    final p = DfuPackage.parse(makeZip());
    expect(p.valkorVersion, '0.1.5');
    expect(p.label, 'Valkor Track 0.1.5');
    expect(p.size, 4096);
    expect(p.sha256.length, 64);
  });

  test('paczka Meshtastic (powrót) jest rozpoznawana jako nie-Valkor', () {
    final p = DfuPackage.parse(makeZip(fw: fakeFirmware(text: 'firmware 2.7.15.567b8ea')));
    expect(p.valkorVersion, isNull);
    expect(p.meshtasticVersion, '2.7.15.567b8ea');
  });

  test('odrzuca: nie-zip, brak manifestu (.uf2), SoftDevice, zły typ, zły SoftDevice, złe CRC, nie-firmware', () {
    void bad(Uint8List b, String part) =>
        expect(() => DfuPackage.parse(b), throwsA(isA<DfuPackageException>().having((e) => e.message, 'msg', contains(part))));
    bad(Uint8List.fromList(List.filled(100, 7)), '.zip');
    bad(makeZip(withManifest: false), 'USB');
    bad(makeZip(withSoftDevice: true), 'bootloader albo SoftDevice');
    bad(makeZip(devType: 0x51), 'innego typu');
    bad(makeZip(sds: const [0x00B6]), 'SoftDevice');
    bad(makeZip(datCrc: 1234), 'Suma kontrolna');
    bad(makeZip(manifestCrc: 1234), 'Suma kontrolna');
    bad(makeZip(fw: fakeFirmware(reset: 0x1001)), 'nie wygląda');
  });

  test('porównanie wersji Valkor', () {
    expect(compareValkorVersions('0.1.5-alpha', '0.1.4-alpha'), 1);
    expect(compareValkorVersions('0.1.4', '0.1.4-alpha'), 0);
    expect(compareValkorVersions('0.1.3b', '0.1.3'), 1);
    expect(compareValkorVersions('0.1.3b-alpha', '0.1.4-alpha'), -1);
    expect(compareValkorVersions(null, '0.1.4'), isNull);
  });

  group('warunki przed aktualizacją', () {
    final p = DfuPackage.parse(makeZip());
    DfuPreflight check({
      bool connected = true,
      int? battery = 80,
      bool charging = false,
      int? unsent = 0,
      DfuPackage? package,
      bool usePackage = true,
      String? fw = '0.1.4-alpha',
      bool android = true,
    }) =>
        DfuPreflight.check(
            connected: connected,
            valkorChannel: true,
            batteryPct: battery,
            charging: charging,
            historyUnsent: unsent,
            package: usePackage ? (package ?? p) : null,
            currentFirmware: fw,
            isAndroid: android);

    test('wszystko OK', () {
      final r = check();
      expect(r.canStart, isTrue);
      expect(r.warnings, isEmpty);
    });
    test('blokady: brak pliku, brak połączenia, słaba / nieznana bateria, nie Android', () {
      expect(check(usePackage: false).canStart, isFalse);
      expect(check(connected: false).canStart, isFalse);
      expect(check(battery: 30).canStart, isFalse);
      expect(check(battery: null).canStart, isFalse);
      expect(check(android: false).canStart, isFalse);
      expect(check(battery: 10, charging: true).canStart, isTrue); // na ładowarce wolno
    });
    test('ostrzeżenia: historia w obroży, ta sama / starsza wersja', () {
      expect(check(unsent: 12).warnings.single, contains('12 pozycji'));
      expect(check(unsent: null).warnings.single, contains('historia'));
      expect(check(fw: '0.1.5-alpha').warnings.single, contains('ma już'));
      expect(check(fw: '0.1.6-alpha').warnings.single, contains('starsza'));
      final mesh = DfuPackage.parse(makeZip(fw: fakeFirmware(text: 'x 2.7.15.567b8ea')));
      expect(check(package: mesh).warnings.single, contains('Meshtastic'));
    });
  });

  group('przebieg aktualizacji (biblioteka DFU zastąpiona)', () {
    final u = FirmwareUpdater.instance;
    late Directory tmp;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('dfu');
      u.tempDirOverride = () async => tmp;
      u.selectPackage(DfuPackage.parse(makeZip()));
    });
    tearDown(() {
      u.dfuOverride = null;
      tmp.deleteSync(recursive: true);
    });

    test('udana: postęp, koniec, plik tymczasowy usunięty', () async {
      final seen = <int>[];
      u.dfuOverride = (addr, path, h) async {
        expect(File(path).existsSync(), isTrue);
        h.onDeviceConnecting!(addr);
        h.onEnablingDfuMode!(addr);
        h.onDfuProcessStarted!(addr);
        for (final pct in [10, 50, 100]) {
          h.onProgressChanged!(addr, pct, 2.0, 1.5, 1, 1);
          seen.add(u.percent);
        }
        h.onDfuCompleted!(addr);
      };
      await u.start(targetAddress: 'AA:BB');
      expect(seen, [10, 50, 100]);
      expect(u.stage, DfuStage.done);
      expect(u.eraseStarted, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(tmp.listSync(), isEmpty);
    });

    test('błąd przed przesyłaniem: stary firmware zostaje', () async {
      u.dfuOverride = (addr, path, h) async {
        h.onDeviceConnecting!(addr);
        h.onError!(addr, 4096, 1, 'GATT CONNECTION FAILED');
      };
      await u.start(targetAddress: 'AA:BB');
      expect(u.stage, DfuStage.failed);
      expect(u.eraseStarted, isFalse);
      expect(u.error, contains('Połączenie Bluetooth'));
    });

    test('błąd w trakcie przesyłania: wiadomo, że firmware skasowany', () async {
      u.dfuOverride = (addr, path, h) async {
        h.onDfuProcessStarted!(addr);
        h.onProgressChanged!(addr, 40, 2.0, 1.5, 1, 1);
        h.onError!(addr, 133, 1, 'Device disconnected');
      };
      await u.start(targetAddress: 'AA:BB');
      expect(u.stage, DfuStage.failed);
      expect(u.eraseStarted, isTrue);
    });

    test('adres MAC przekazany do DFU wielkimi literami (Android 17 odrzuca małe)', () async {
      String? got;
      u.dfuOverride = (addr, path, h) async {
        got = addr;
        h.onDfuCompleted!(addr);
      };
      await u.start(targetAddress: 'd1:35:cb:17:15:f1');
      expect(got, 'D1:35:CB:17:15:F1');
      expect(u.address, 'D1:35:CB:17:15:F1');
      expect(u.stage, DfuStage.done);
    });

    test('przerwana przez użytkownika', () async {
      u.dfuOverride = (addr, path, h) async => h.onDfuAborted!(addr);
      await u.start(targetAddress: 'AA:BB');
      expect(u.stage, DfuStage.aborted);
    });
  });
}
