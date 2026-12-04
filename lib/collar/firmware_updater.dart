import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:nordic_dfu/nordic_dfu.dart';
import 'package:path_provider/path_provider.dart';
import 'package:universal_ble/universal_ble.dart';

import 'collar_link.dart';
import 'dfu_package.dart';

/// Etapy aktualizacji firmware obroży przez Bluetooth.
enum DfuStage {
  idle,

  /// Rozłączanie aplikacji od obroży (biblioteka DFU łączy się sama).
  preparing,

  /// Łączenie z obrożą i przełączanie jej w tryb aktualizacji (bootloader).
  connecting,
  enteringDfu,

  /// Przesyłanie firmware – stary firmware jest już skasowany.
  uploading,
  validating,

  /// Gotowe – obroża uruchamia nowy firmware, aplikacja łączy się ponownie.
  reconnecting,
  done,
  failed,
  aborted,
}

/// Aktualizacja firmware obroży z poziomu Valkor Coach (Nordic legacy DFU,
/// usługa `BLEDfu` z Meshtastic/Adafruit – obecna w Valkor Track i w zwykłym
/// Meshtastic na T1000-E). Ustawienia jak zaleca Meshtastic dla nRF52:
/// potwierdzenia pakietów co 8, bez zwiększania MTU.
class FirmwareUpdater extends ChangeNotifier {
  FirmwareUpdater._();
  static final FirmwareUpdater instance = FirmwareUpdater._();

  /// Nazwy, pod którymi bootloader T1000-E ogłasza się w trybie aktualizacji
  /// (Adafruit: AdaDFU, bootloader Meshtastic: T1KE_DFU).
  static const dfuNames = ['AdaDFU', 'T1KE_DFU'];

  /// Usługa legacy DFU (bootloader i tryb aplikacji).
  static const legacyDfuService = '00001530-1212-efde-1523-785feabcd123';

  DfuStage stage = DfuStage.idle;
  int percent = 0;
  double speedKbs = 0;
  String? error;
  DfuPackage? package;

  /// Adres, pod który wysyłamy (obroża albo jej bootloader po błędzie).
  String? address;
  DateTime? startedAt, finishedAt;

  /// Wersja odczytana z obroży po aktualizacji (null = jeszcze nie).
  String? firmwareAfter;

  /// Czy stary firmware mógł już zostać skasowany (przesyłanie się zaczęło).
  bool get eraseStarted => _uploadStarted;
  bool _uploadStarted = false;

  bool get running => switch (stage) {
        DfuStage.preparing ||
        DfuStage.connecting ||
        DfuStage.enteringDfu ||
        DfuStage.uploading ||
        DfuStage.validating ||
        DfuStage.reconnecting =>
          true,
        _ => false,
      };

  /// Zamiast prawdziwej biblioteki DFU (testy).
  @visibleForTesting
  Future<void> Function(String address, String path, DfuEventHandler h)? dfuOverride;

  /// Katalog na plik tymczasowy (testy – bez path_provider).
  @visibleForTesting
  Future<Directory> Function()? tempDirOverride;

  void selectPackage(DfuPackage? p) {
    if (running) return;
    package = p;
    if (stage != DfuStage.idle) _reset();
    notifyListeners();
  }

  void _reset() {
    stage = DfuStage.idle;
    percent = 0;
    speedKbs = 0;
    error = null;
    firmwareAfter = null;
    _uploadStarted = false;
  }

  void _set(DfuStage s) {
    stage = s;
    notifyListeners();
  }

  /// Uruchamia aktualizację. [targetAddress] = inny adres niż zapamiętana
  /// obroża (bootloader znaleziony po nieudanej próbie).
  Future<void> start({String? targetAddress}) async {
    final p = package;
    final link = CollarLink.instance;
    // 0.28.2: Android (BluetoothAdapter.getRemoteDevice) przyjmuje adres MAC tylko
    // WIELKIMI literami; universal_ble podaje małe – 0.28.0/0.28.1 zamykały się
    // z IllegalArgumentException „is not a valid Bluetooth address” (test 04.12).
    final rawId = targetAddress ?? link.deviceId;
    final id = rawId == null ? null : normalizeAddress(rawId);
    if (p == null || id == null || running) return;
    _reset();
    address = id;
    startedAt = DateTime.now();
    finishedAt = null;
    _set(DfuStage.preparing);

    // Aplikacja nie może trzymać połączenia ani ponawiać go w trakcie –
    // biblioteka DFU łączy się sama, a obroża restartuje się do bootloadera.
    await link.disconnect();
    if (dfuOverride == null) await Future<void>.delayed(const Duration(milliseconds: 800));

    final File file;
    try {
      final dir = await (tempDirOverride ?? getTemporaryDirectory)();
      file = File('${dir.path}/valkor-dfu-${DateTime.now().millisecondsSinceEpoch}.zip');
      await file.writeAsBytes(p.zipBytes, flush: true);
    } catch (e) {
      _fail('Nie udało się zapisać pliku aktualizacji w telefonie: $e');
      return;
    }

    final done = Completer<void>();
    // Błąd może przyjść, zanim zaczniemy czekać – nie może być „nieobsłużony”.
    unawaited(done.future.then((_) {}, onError: (Object _) {}));
    final handler = DfuEventHandler(
      onDeviceConnecting: (_) => _set(DfuStage.connecting),
      onEnablingDfuMode: (_) => _set(DfuStage.enteringDfu),
      onDfuProcessStarted: (_) {
        _uploadStarted = true;
        _set(DfuStage.uploading);
      },
      onProgressChanged: (_, pct, speed, avg, part, parts) {
        _uploadStarted = true;
        stage = DfuStage.uploading;
        percent = pct;
        speedKbs = avg;
        notifyListeners();
      },
      onFirmwareValidating: (_) => _set(DfuStage.validating),
      onDfuCompleted: (_) {
        if (!done.isCompleted) done.complete();
      },
      onDfuAborted: (_) {
        if (!done.isCompleted) done.completeError(const _Aborted());
      },
      onError: (_, code, type, msg) {
        if (!done.isCompleted) done.completeError(DfuPackageException(_errorText(code, msg)));
      },
    );

    try {
      final o = dfuOverride;
      if (o != null) {
        await o(id, file.path, handler);
      } else {
        unawaited(NordicDfu()
            .startDfu(
          id,
          file.path,
          numberOfPackets: 8,
          androidParameters: const AndroidParameters(
            packetReceiptNotificationsEnabled: true,
            disableMtuRequest: true, // legacy DFU: 20-bajtowa charakterystyka danych
            keepBond: true, // parowanie z PIN-em zostaje
            numberOfRetries: 3,
            // 0.28.1: bez usługi pierwszoplanowej. W 0.28.0 (true) aplikacja zamykała się
            // zaraz po starcie (test 04.12) – znany problem Android-DFU-Library na
            // Androidzie 14+ (startForeground). Aplikacja i tak musi być otwarta.
            startAsForegroundService: false,
            disableNotification: true,
          ),
          dfuEventHandler: handler,
        )
            .catchError((Object e) {
          if (!done.isCompleted) done.completeError(DfuPackageException('$e'));
          return null;
        }));
      }
      await done.future.timeout(const Duration(minutes: 20));
    } on _Aborted {
      finishedAt = DateTime.now();
      _set(DfuStage.aborted);
      _cleanup(file);
      return;
    } on TimeoutException {
      _fail('Aktualizacja trwa za długo (ponad 20 minut) i została przerwana.');
      _cleanup(file);
      return;
    } catch (e) {
      _fail(e is DfuPackageException ? e.message : '$e');
      _cleanup(file);
      return;
    }
    _cleanup(file);
    percent = 100;
    _set(DfuStage.reconnecting);
    await _reconnectAndVerify();
  }

  Future<void> _reconnectAndVerify() async {
    final link = CollarLink.instance;
    final id = link.deviceId;
    if (id != null && dfuOverride == null) {
      // Nowy firmware startuje kilka sekund; potem zwykłe połączenie aplikacji.
      await Future<void>.delayed(const Duration(seconds: 8));
      unawaited(link.connect(id, name: link.deviceName));
      final until = DateTime.now().add(const Duration(seconds: 60));
      while (DateTime.now().isBefore(until)) {
        final fw = link.valkor?.buildInfo?.firmware ?? link.valkor?.firmware;
        if (fw != null) {
          firmwareAfter = fw;
          break;
        }
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    }
    finishedAt = DateTime.now();
    _set(DfuStage.done);
  }

  void _fail(String msg) {
    error = msg;
    finishedAt = DateTime.now();
    _set(DfuStage.failed);
  }

  void _cleanup(File f) {
    f.delete().catchError((Object _) => f);
  }

  Future<void> abort() async {
    if (!running) return;
    if (dfuOverride == null) {
      try {
        await NordicDfu().abortDfu();
      } catch (_) {}
    }
  }

  /// Adres MAC w formie wymaganej przez Androida (AA:BB:CC:DD:EE:FF).
  static String normalizeAddress(String a) => a.trim().toUpperCase();

  /// Szuka obroży w trybie aktualizacji (po nieudanej próbie). Zwraca adres albo null.
  Future<String?> findBootloader({Duration timeout = const Duration(seconds: 12)}) async {
    final found = Completer<String?>();
    StreamSubscription<BleDevice>? sub;
    try {
      sub = UniversalBle.scanStream.listen((d) {
        final n = d.name ?? '';
        if (dfuNames.contains(n) && !found.isCompleted) found.complete(d.deviceId);
      });
      await UniversalBle.startScan();
      return await found.future.timeout(timeout, onTimeout: () => null);
    } catch (_) {
      return null;
    } finally {
      await sub?.cancel();
      try {
        await UniversalBle.stopScan();
      } catch (_) {}
    }
  }

  /// Przyczyna ostatniego nagłego zamknięcia aplikacji (zapisuje ją MainActivity.kt).
  static Future<String?> lastCrash() async {
    try {
      final f = File('${(await getApplicationSupportDirectory()).path}/valkor_last_crash.txt');
      if (!await f.exists()) return null;
      return await f.readAsString();
    } catch (_) {
      return null;
    }
  }

  static Future<void> clearLastCrash() async {
    try {
      final f = File('${(await getApplicationSupportDirectory()).path}/valkor_last_crash.txt');
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  static String _errorText(int code, String msg) {
    final m = msg.toLowerCase();
    if (m.contains('bond') || m.contains('auth') || m.contains('insufficient')) {
      return 'Obroża odmówiła dostępu (parowanie). Sprawdź, czy telefon jest sparowany z obrożą PIN-em. ($msg)';
    }
    if (m.contains('not supported') || m.contains('service not found') || m.contains('dfu service')) {
      return 'Obroża nie ma usługi aktualizacji przez Bluetooth. ($msg)';
    }
    if (m.contains('disconnect') || m.contains('gatt') || m.contains('connection')) {
      return 'Połączenie Bluetooth zostało przerwane. ($msg)';
    }
    return 'Błąd aktualizacji: $msg (kod $code)';
  }

  /// Odczyty z obroży potrzebne do [DfuPreflight].
  static ({bool connected, bool valkor, int? battery, bool charging, int? historyUnsent, String? firmware})
      readCollar() {
    final link = CollarLink.instance;
    final v = link.valkor;
    final connected = link.state == CollarState.connected;
    final node = link.myNode == null ? null : link.nodes[link.myNode];
    final pos = v?.lastPosition;
    final nodeBattery = node?.battery;
    // Meshtastic podaje 101 przy zasilaniu z kabla.
    final charging = (pos?.h.has(ValkorFlags.charging) ?? false) || (nodeBattery != null && nodeBattery > 100);
    final hs = v?.historySyncFw;
    return (
      connected: connected,
      valkor: v != null,
      battery: v?.battery.pct ?? (nodeBattery != null && nodeBattery <= 100 ? nodeBattery : null),
      charging: charging,
      historyUnsent: hs == null ? null : hs.unsent + hs.inflight,
      firmware: v?.buildInfo?.firmware ?? v?.firmware,
    );
  }
}

class _Aborted implements Exception {
  const _Aborted();
}
