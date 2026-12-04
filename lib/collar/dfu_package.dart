import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as crypto;

/// Paczka aktualizacji firmware obroży przez Bluetooth (Nordic „legacy DFU”,
/// format adafruit-nrfutil `dfu genpkg`, `dfu_version` 0.5) – ten sam format co
/// oficjalne paczki Meshtastic `-ota.zip` dla SenseCAP T1000-E i paczki `.zip`
/// z kompilacji Valkor Track.
///
/// Sprawdzamy wszystko, co da się sprawdzić w telefonie, ZANIM obroża
/// skasuje stary firmware:
/// - tylko aplikacja (paczka z SoftDevice albo bootloaderem jest odrzucana –
///   ich wymiana przez Bluetooth może trwale zepsuć urządzenie),
/// - typ urządzenia 0x0052 (nRF52) i wymagany SoftDevice S140 7.3.0 (0x0123),
/// - rozmiar mieszczący się w obszarze aplikacji T1000-E,
/// - CRC-16 pliku zgodne z pakietem inicjującym (.dat) i z manifestem,
/// - początek pliku wygląda jak program nRF52 (stos w RAM, wektor resetu w obszarze aplikacji).
class DfuPackage {
  final Uint8List zipBytes;
  final Uint8List firmware;
  final int crc16;

  /// Wersja z napisu „Valkor Track x.y.z” wbudowanego w firmware (null = nie
  /// Valkor, np. oficjalny Meshtastic przy powrocie).
  final String? valkorVersion;

  /// Wersja Meshtastic, jeśli znaleziona w pliku (np. 2.7.15.567b8ea).
  final String? meshtasticVersion;

  /// Skrót SHA-256 całego pliku .zip (do porównania z SHA256SUMS z kompilacji).
  final String sha256;

  const DfuPackage._(this.zipBytes, this.firmware, this.crc16, this.valkorVersion, this.meshtasticVersion,
      this.sha256);

  int get size => firmware.length;

  /// Krótki opis do ekranu.
  String get label {
    if (valkorVersion != null) return 'Valkor Track $valkorVersion';
    if (meshtasticVersion != null) return 'Meshtastic $meshtasticVersion';
    return 'firmware nRF52';
  }

  /// Typ urządzenia nRF52 w pakiecie inicjującym legacy DFU.
  static const deviceTypeNrf52 = 0x0052;

  /// SoftDevice S140 7.3.0 – ten jest w T1000-E (Seeed / Meshtastic).
  static const softDeviceS140v730 = 0x0123;

  /// Obszar aplikacji T1000-E (S140 7.x): 0x27000 … 0xED000.
  static const appStart = 0x27000;
  static const appEnd = 0xED000;
  static const maxAppSize = appEnd - appStart;

  /// Rozpakowuje i sprawdza paczkę. Rzuca [DfuPackageException] z opisem po polsku.
  static DfuPackage parse(Uint8List zipBytes) {
    Archive zip;
    try {
      zip = ZipDecoder().decodeBytes(zipBytes, verify: true);
    } catch (_) {
      throw const DfuPackageException('To nie jest poprawny plik .zip.');
    }
    ArchiveFile? find(String name) {
      for (final f in zip.files) {
        if (f.isFile && f.name == name) return f;
      }
      return null;
    }

    final mf = find('manifest.json');
    if (mf == null) {
      throw const DfuPackageException(
          'W pliku nie ma manifest.json – to nie jest paczka aktualizacji przez Bluetooth (DFU). '
          'Plik .uf2 wgrywa się tylko przez USB.');
    }
    Map<String, dynamic> manifest;
    try {
      manifest = (jsonDecode(utf8.decode(mf.content)) as Map<String, dynamic>)['manifest'] as Map<String, dynamic>;
    } catch (_) {
      throw const DfuPackageException('Uszkodzony manifest.json.');
    }
    for (final k in const ['softdevice', 'bootloader', 'softdevice_bootloader']) {
      if (manifest.containsKey(k)) {
        throw const DfuPackageException(
            'Paczka zawiera bootloader albo SoftDevice. Takiej aktualizacji przez Bluetooth nie robimy – '
            'może trwale zepsuć obrożę.');
      }
    }
    final app = manifest['application'];
    if (app is! Map<String, dynamic>) {
      throw const DfuPackageException('Paczka nie zawiera firmware aplikacji.');
    }
    final dfuVersion = manifest['dfu_version'];
    if (dfuVersion is! num || dfuVersion > 0.8) {
      throw const DfuPackageException('Nieobsługiwany format paczki (wymagany legacy DFU, jak w Meshtastic -ota.zip).');
    }
    final binName = app['bin_file'], datName = app['dat_file'];
    final bin = binName is String ? find(binName) : null;
    final dat = datName is String ? find(datName) : null;
    if (bin == null || dat == null) throw const DfuPackageException('W paczce brakuje pliku .bin albo .dat.');
    final fw = Uint8List.fromList(bin.content);
    final init = Uint8List.fromList(dat.content);

    // Pakiet inicjujący legacy DFU (14 B): typ urządzenia u16, rewizja u16,
    // wersja aplikacji u32, liczba SD u16, SD u16…, CRC-16 u16.
    if (init.length < 12) throw const DfuPackageException('Uszkodzony pakiet inicjujący (.dat).');
    final bd = ByteData.sublistView(init);
    final devType = bd.getUint16(0, Endian.little);
    final sdCount = bd.getUint16(8, Endian.little);
    if (init.length != 12 + sdCount * 2) throw const DfuPackageException('Uszkodzony pakiet inicjujący (.dat).');
    final sds = [for (var i = 0; i < sdCount; i++) bd.getUint16(10 + i * 2, Endian.little)];
    final datCrc = bd.getUint16(10 + sdCount * 2, Endian.little);
    if (devType != deviceTypeNrf52) throw const DfuPackageException('Paczka jest dla innego typu urządzenia.');
    if (!sds.contains(softDeviceS140v730)) {
      throw const DfuPackageException('Paczka wymaga innego SoftDevice niż ten w T1000-E (S140 7.3.0).');
    }
    if (fw.isEmpty || fw.length > maxAppSize) {
      throw DfuPackageException('Firmware ma nieprawidłowy rozmiar (${fw.length} B).');
    }
    final crc = crc16Ccitt(fw);
    final ipd = app['init_packet_data'];
    final mCrc = ipd is Map ? ipd['firmware_crc16'] : null;
    if (crc != datCrc || (mCrc is int && mCrc != crc)) {
      throw const DfuPackageException('Suma kontrolna firmware się nie zgadza – plik jest uszkodzony.');
    }
    if (fw.length < 8) throw const DfuPackageException('Firmware jest za krótki.');
    final fd = ByteData.sublistView(fw);
    final sp = fd.getUint32(0, Endian.little), reset = fd.getUint32(4, Endian.little);
    final spOk = sp >= 0x20000000 && sp <= 0x20040000;
    final resetOk = reset >= appStart && reset < appEnd && reset & 1 == 1;
    if (!spOk || !resetOk) {
      throw const DfuPackageException('Plik nie wygląda na firmware dla T1000-E.');
    }
    return DfuPackage._(Uint8List.fromList(zipBytes), fw, crc, findAscii(fw, _valkorRe), findAscii(fw, _meshRe),
        crypto.sha256.convert(zipBytes).toString());
  }

  static final _valkorRe = RegExp(r'Valkor Track (\d+\.\d+\.\d+[a-z]?(?:-[a-z]+)?)');
  static final _meshRe = RegExp(r'(\d\.\d+\.\d+\.[0-9a-f]{7})');

  /// Szuka napisu w ciągach ASCII pliku binarnego (pierwsze dopasowanie).
  static String? findAscii(Uint8List b, RegExp re) {
    final sb = StringBuffer();
    String? hit;
    void flush() {
      if (sb.length >= 6 && hit == null) {
        final m = re.firstMatch(sb.toString());
        if (m != null) hit = m.group(1);
      }
      sb.clear();
    }

    for (final c in b) {
      if (c >= 0x20 && c < 0x7F) {
        sb.writeCharCode(c);
      } else {
        flush();
        if (hit != null) return hit;
      }
    }
    flush();
    return hit;
  }

  /// CRC-16/CCITT-FALSE w wariancie z bootloadera Nordic (crc16_compute, init 0xFFFF).
  static int crc16Ccitt(List<int> data) {
    var crc = 0xFFFF;
    for (final x in data) {
      crc = ((crc >> 8) | (crc << 8)) & 0xFFFF;
      crc ^= x & 0xFF;
      crc ^= (crc & 0xFF) >> 4;
      crc ^= (crc << 12) & 0xFFFF;
      crc ^= ((crc & 0xFF) << 5) & 0xFFFF;
    }
    return crc;
  }
}

class DfuPackageException implements Exception {
  final String message;
  const DfuPackageException(this.message);
  @override
  String toString() => message;
}

/// Porównanie wersji Valkor „0.1.4-alpha” / „0.1.3b-alpha”: -1, 0, 1 (null = nie da się porównać).
int? compareValkorVersions(String? a, String? b) {
  if (a == null || b == null) return null;
  final re = RegExp(r'^(\d+)\.(\d+)\.(\d+)([a-z]?)');
  final ma = re.firstMatch(a), mb = re.firstMatch(b);
  if (ma == null || mb == null) return null;
  for (var i = 1; i <= 3; i++) {
    final d = int.parse(ma.group(i)!).compareTo(int.parse(mb.group(i)!));
    if (d != 0) return d;
  }
  return ma.group(4)!.compareTo(mb.group(4)!).sign;
}

/// Warunki przed aktualizacją (bez Bluetooth – testowalne).
class DfuPreflight {
  /// Twarde blokady: aktualizacji nie da się uruchomić.
  final List<String> blockers;

  /// Ostrzeżenia: użytkownik musi je świadomie zaakceptować.
  final List<String> warnings;
  const DfuPreflight(this.blockers, this.warnings);
  bool get canStart => blockers.isEmpty;

  /// Minimalna bateria obroży (bez ładowarki). Aktualizacja trwa kilka minut,
  /// a przerwanie w trakcie kasowania/zapisu zostawia obrożę bez firmware.
  static const minBatteryPct = 40;

  static DfuPreflight check({
    required bool connected,
    required bool valkorChannel,
    required int? batteryPct,
    required bool charging,
    required int? historyUnsent,
    required DfuPackage? package,
    required String? currentFirmware,
    required bool isAndroid,
  }) {
    final b = <String>[], w = <String>[];
    if (!isAndroid) b.add('Aktualizacja z aplikacji działa na razie tylko na Androidzie.');
    if (package == null) b.add('Wybierz plik aktualizacji (.zip).');
    if (!connected) b.add('Połącz obrożę z aplikacją (musi być w zasięgu Bluetooth).');
    if (!charging) {
      if (batteryPct == null) {
        b.add('Nie znam stanu baterii obroży. Poczekaj na odczyt albo podłącz ją do ładowarki.');
      } else if (batteryPct < minBatteryPct) {
        b.add('Bateria obroży $batteryPct% – za mało. Naładuj do co najmniej $minBatteryPct% albo podłącz ładowarkę.');
      }
    }
    if (connected && valkorChannel) {
      if (historyUnsent == null) {
        w.add('Nie wiem, czy cała historia z obroży jest w telefonie. Pozycje, których telefon jeszcze nie ma, '
            'zginą przy aktualizacji.');
      } else if (historyUnsent > 0) {
        w.add('W obroży czeka $historyUnsent pozycji, których telefon jeszcze nie ma. Zginą przy aktualizacji – '
            'najpierw pobierz historię.');
      }
    }
    final pv = package?.valkorVersion;
    if (package != null && pv == null) {
      w.add('To nie jest firmware Valkor Track (${package.label}). Po wgraniu obroża będzie działać jak zwykły '
          'Meshtastic, bez kanału Valkor.');
    }
    final cmp = compareValkorVersions(pv, currentFirmware);
    if (cmp == 0) w.add('Obroża ma już wersję $pv.');
    if (cmp != null && cmp < 0) w.add('Wybrana wersja $pv jest starsza niż obecna $currentFirmware (powrót do starszej).');
    return DfuPreflight(b, w);
  }
}
