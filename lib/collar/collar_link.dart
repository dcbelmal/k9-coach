import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:universal_ble/universal_ble.dart';

import '../dogs/dog_profiles.dart';
import '../models.dart' show jsonInt;
import '../storage/safe_prefs.dart';
import '../l10n/l10n.dart';
import 'dog_distance.dart';
import 'distance_view.dart';
import 'link_recovery.dart';
import '../gps/phone_location.dart';
import 'fast_mode.dart';
import 'fix_filter.dart';
import 'app_state.dart';
import 'fix_trust.dart';
import 'freshness.dart';
import 'gnss_quality.dart';
import 'link_cadence.dart';
import 'tracker_setup.dart';
import 'mesh_proto.dart';
import 'pos_filter.dart';
import 'tracker_config.dart';
import 'valkor_proto.dart';
import 'valkor_session.dart';

export 'app_state.dart';
export 'history_coverage.dart';
export 'dog_distance.dart';
export 'fast_mode.dart';
export 'link_recovery.dart' show LinkRecovery, RecoveryAction, RecoveryRecord;
export 'fix_filter.dart' show CollarFix, FixSource, FixReject, FixVerdict, CollarDiagnostics, FixLogEntry, Spread, BleEvent;
export 'freshness.dart';
export 'gnss_quality.dart';
export 'link_cadence.dart';
export 'tracker_setup.dart';
export 'pos_filter.dart';
export 'fix_trust.dart';
export 'tracker_config.dart';
export 'valkor_proto.dart';
export 'valkor_session.dart';

/// UUID usługi i charakterystyk Bluetooth urządzeń Meshtastic.
class MeshBle {
  static const service = '6ba1b218-15a8-461f-9fa8-5dcae273eafd';
  static const toRadio = 'f75c76d2-129e-4dad-a1dd-7866124401e7';
  static const fromRadio = '2c55e69e-4993-11ed-b878-0242ac120002';
  // 0.27.5: właściwy UUID FromNum z Meshtastic (BluetoothCommon.h). Do 0.27.4 był tu
  // błędny – subskrypcja zawsze się nie udawała, a aplikacja odpytywała co kilka sekund.
  static const fromNum = 'ed9da18c-a800-4f66-a670-aa7547e34453';
}

/// Device Information (standard Bluetooth): Software Revision niesie wersję Valkor Track.
class DisBle {
  static const service = '0000180a-0000-1000-8000-00805f9b34fb';
  static const softwareRev = '00002a28-0000-1000-8000-00805f9b34fb';
}

/// Usługa Valkor przy bieżącym połączeniu (0.27.5).
enum ValkorService {
  /// jeszcze nie sprawdzono
  unknown,
  /// zwykły Meshtastic – brak usługi i brak Valkor w Device Information
  notValkor,
  /// firmware Valkor (Device Information), ale usługi Valkor brak także po odświeżeniu pamięci GATT
  missing,
  /// usługa jest
  present,
}

enum CollarState { off, connecting, connected, lost }

/// Urządzenie w sieci Meshtastic widziane przez telefon.
class CollarNode {
  final int num;
  String? longName, shortName;
  int? hwModel;
  MeshPosition? position;
  DateTime? positionAt; // kiedy telefon dostał pozycję
  int? battery;
  DateTime? lastHeard;
  int? rssi;

  /// 0.29.0: SNR ostatniego pakietu LoRa (dB) i kiedy go odebrano. RSSI
  /// i SNR pochodzą wyłącznie z pakietów, które przeszły przez radio LoRa –
  /// nigdy z Bluetooth.
  double? snr;
  DateTime? radioAt;

  /// 0.29.0: chwila, w której tracker znów odezwał się radiem po ciszy
  /// dłuższej niż próg utraty LoRa (odzyskiwanie komunikacji).
  DateTime? loraRecoveredAt;

  /// Chwila odbioru poprzedniej przyjętej pozycji na żywo (odstęp odbioru do CSV).
  DateTime? lastLiveRxAt;

  /// Ostatni przyjęty (sprawdzony) pomiar GPS. Każdy nowy pomiar – także
  /// z identycznymi współrzędnymi (postój) – odświeża go.
  CollarFix? fix;
  final FixFilter filter;
  CollarNode(this.num) : filter = FixFilter(num);

  /// Kiedy telefon dostał ostatni pakiet od tego urządzenia (dowolny).
  DateTime? lastPacketAt;

  /// Filtr adaptacyjny – pozycja do wyświetlania i odległości (trasa i
  /// dystans liczą się z surowych pomiarów).
  final smooth = PosFilter();

  /// Stabilizacja: czy pozycji trackera można już ufać.
  final trust = FixTrust.dog();

  /// Ocena jakości GNSS (0.27.2): osobno dla kanału Valkor (1 Hz) i Meshtastic.
  final qValkor = GnssQuality.valkor(), qMesh = GnssQuality.mesh();
  GnssQuality quality = GnssQuality.valkor();
  GnssQuality qualityFor(FixSource s) => s == FixSource.meshtastic ? qMesh : qValkor;

  /// Ostatnia ocena pomiaru na żywo.
  GnssAssessment? get assessment => quality.lastAssessment;

  /// Ostatni zaległy pomiar (z kolejki po połączeniu) – nie „na żywo”.
  CollarFix? lastHistorical;

  /// 0.27.6: po (ponownym) połączeniu pierwszy pomiar na żywo sprawdza, czy
  /// odbiornik miał fix przez całą przerwę ([gnssContinuous]); dopiero brak
  /// dowodu ciągłości uruchamia stabilizację od nowa.
  bool reconnectCheckPending = false;

  /// Wynik ostatniego sprawdzenia ciągłości (null = jeszcze nie sprawdzano).
  bool? lastContinuity;
  int continuityConfirmed = 0, continuityUnconfirmed = 0;

  /// Pozycja do pokazania na mapie: po filtrze, a bez niego surowa.
  LatLng? get displayLl => fix == null ? null : (smooth.position ?? fix!.ll);

  /// Szacowany błąd pozycji do pokazania (m).
  double? get displayAccM {
    final f = fix;
    if (f == null) return null;
    final raw = f.uncertaintyM ?? DogDistance.unknownDogAccM;
    final a = smooth.accuracyM;
    return a == null ? raw : math.max(a, raw);
  }

  /// Chwila ostatniego pomiaru z ruchem (null = brak).
  DateTime? get movedAt => lastMoved?.fixAt;

  /// Dwa ostatnie pomiary z ruchem – do kierunku i prędkości.
  CollarFix? lastMoved, prevMoved;

  /// Prędkość (m/s): z trackera, a gdy jej nie podaje – z dwóch ostatnich
  /// pomiarów (najwyżej 2 min odstępu). Postój = 0. null = brak danych.
  double? get speedMs {
    final f = fix;
    if (f == null) return null;
    if (f.speedMs != null) return f.speedMs;
    if (!f.moved) return 0;
    final a = prevMoved, b = lastMoved;
    if (a == null || b == null) return null;
    final dt = b.fixAt.difference(a.fixAt).inMilliseconds / 1000;
    if (dt <= 0 || dt > 120) return null;
    return const Distance(roundResult: false)(a.ll, b.ll) / dt;
  }

  /// Kierunek ruchu (stopnie od północy) z dwóch ostatnich pomiarów z ruchem.
  double? get courseDeg {
    final a = prevMoved, b = lastMoved;
    if (a == null || b == null) return null;
    if (b.fixAt.difference(a.fixAt).inSeconds > 120) return null;
    if (const Distance(roundResult: false)(a.ll, b.ll) < 5) return null;
    return (const Distance(roundResult: false).bearing(a.ll, b.ll) + 360) % 360;
  }

  String get name => (longName?.isNotEmpty ?? false) ? longName! : (shortName ?? meshNodeId(num));
  bool get isT1000E => hwModel == hwT1000E;
}

/// Tryb pracy Valkor Track.
///
/// Częstotliwość pozycji ustawia firmware trackera (interwał rozgłaszania,
/// interwał GPS, limit nadawania radia) – zapytania z telefonu jej nie
/// zwiększą: Meshtastic odpowiada na zapytanie o pozycję najwyżej raz na
/// 3 minuty. Dlatego tryb ma swój [profile] ustawień trackera, który
/// użytkownik może zatwierdzić, a rzeczywisty odstęp pokazujemy osobno
/// ([CollarDiagnostics.medianInterval]).
enum TrackMode {
  sport('Sportowy', 'ok. 5 s', 2, 5, TrackerProfile.sport),
  walk('Spacerowy', 'ok. 15 s', 5, 15, TrackerProfile.walk),
  saver('Oszczędny', 'ok. 60 s', 5, 60, TrackerProfile.saver),
  search('Poszukiwanie', 'najczęściej (ok. 5 s)', 1, 5, TrackerProfile.sport);

  final String _label;
  final String range;

  /// Co ile sekund aplikacja odczytuje kolejkę wiadomości przez Bluetooth
  /// (dodatkowo od razu po powiadomieniu z urządzenia).
  final int readSec;

  /// Najdłuższy odstęp zgodny z trybem (do ostrzeżenia, że tracker wysyła rzadziej).
  final int targetSec;

  /// Ustawienia trackera dla tego trybu.
  final TrackerProfile profile;
  const TrackMode(this._label, this.range, this.readSec, this.targetSec, this.profile);
  String get label => tr(_label);
  String get rangeLabel => tr(range);
}

/// Stan zmiany ustawień trackera z aplikacji.
enum ProfileApply { idle, waiting, verified, failed }

/// Ostatnia znana pozycja psa – zapamiętana w telefonie, żeby była
/// widoczna także po zamknięciu aplikacji albo utracie łączności.
class LastSeen {
  final double lat, lng;

  /// Kiedy GPS trackera zmierzył tę pozycję.
  final DateTime at;
  final int? battery;
  final int? node;
  const LastSeen(this.lat, this.lng, this.at, {this.battery, this.node});

  LatLng get ll => LatLng(lat, lng);

  Map<String, dynamic> toJson() => {
        'lat': double.parse(lat.toStringAsFixed(6)),
        'lng': double.parse(lng.toStringAsFixed(6)),
        'at': at.toIso8601String(),
        if (battery != null) 'bat': battery,
        if (node != null) 'node': node,
      };

  static LastSeen? fromJson(Object? j) {
    if (j is! Map) return null;
    final lat = j['lat'], lng = j['lng'], at = DateTime.tryParse('${j['at']}');
    if (lat is! num || lng is! num || at == null) return null;
    if (lat.abs() > 90 || lng.abs() > 180) return null;
    return LastSeen(lat.toDouble(), lng.toDouble(), at,
        battery: j['bat'] is int ? j['bat'] as int : null, node: j['node'] is int ? j['node'] as int : null);
  }
}

/// Stan łączności z psem – rozróżnia Bluetooth, LoRa i GPS.
enum DogLink {
  /// Nie dodano trackera.
  none,

  /// Telefon nie jest połączony z urządzeniem Meshtastic (Bluetooth).
  bluetoothOff,

  /// Trwa łączenie albo ponowne łączenie przez Bluetooth.
  connecting,

  /// Bluetooth działa, ale tracker na psie nie odzywa się radiem LoRa.
  loraSilent,

  /// Tracker odpowiada, ale nie ma jeszcze pozycji GPS.
  waitingGps,

  /// Jest tylko ostatnia znana pozycja – brak świeżego pomiaru GPS.
  stale,

  /// Pozycja na żywo.
  live,

  /// Pozycja z opóźnieniem (np. SPORT: 3–5 s) – jeszcze pokazywana, z ostrzeżeniem.
  delayed,

  /// Od dłuższego czasu brak nowych danych (np. SPORT: ponad 10 s) – wyraźne ostrzeżenie.
  noData,

  /// Bluetooth połączony, ale kanał Valkor nie dostarcza pakietów.
  valkorSilent,

  /// Tracker zgłasza brak sygnału GNSS (szuka satelitów albo zgubił fix).
  gnssLost;

  /// Pozycja aktualna albo lekko opóźniona – można ją pokazać jako bieżącą
  /// (z ostrzeżeniem dla [delayed]). Alarmy odległości działają tylko dla [live].
  bool get current => this == live || this == delayed;
}

/// Poziom wskaźnika łączności.
enum IndicatorLevel { ok, warn, bad, na }

/// Stan GPS telefonu do wskaźników łączności.
class PhoneGpsSnapshot {
  /// Brak aktualnej lokalizacji – przyczyna (null = jest).
  final String? problem;
  final bool trusted;
  final String? why;
  final double? accuracyM;
  const PhoneGpsSnapshot({this.problem, required this.trusted, this.why, this.accuracyM});
}

/// Jeden wskaźnik łączności (Bluetooth, Valkor BLE, GNSS trackera, GPS telefonu, LoRa).
class ConnIndicator {
  final String name;
  final IndicatorLevel level;
  final String text;
  const ConnIndicator(this.name, this.level, this.text);
}

/// Połączenie z obrożą GPS SenseCAP T1000-E (oprogramowanie Meshtastic)
/// przez Bluetooth.
///
/// Dwa sposoby użycia:
/// * jedna obroża – telefon łączy się bezpośrednio z obrożą na psie
///   (zasięg Bluetooth, kilkadziesiąt metrów);
/// * obroża + drugie urządzenie Meshtastic w kieszeni – telefon łączy się
///   z urządzeniem w kieszeni, a pozycje psa przychodzą radiem LoRa (km).
class CollarLink extends ChangeNotifier {
  CollarLink._();
  static final CollarLink instance = CollarLink._();
  static const _key = 'valkor_collar_v1';

  CollarState state = CollarState.off;
  String? error;

  /// Zapamiętane urządzenie Bluetooth (łączymy się z nim automatycznie).
  String? deviceId;
  String? deviceName;

  /// Numer urządzenia, z którym połączony jest telefon.
  int? myNode;

  /// Urządzenie na psie wybrane przez użytkownika (null = wybór automatyczny).
  /// Starszy, wspólny wybór – nowsze wersje przypisują tracker do profilu psa.
  int? dogNodeChoice;

  /// Tryb pracy (częstotliwość próśb o pozycję).
  TrackMode mode = TrackMode.walk;

  /// 0.29.0: konfiguracja trackerów wybrana na ekranie „Obroża GPS”:
  /// jeden tracker przez Bluetooth albo dwa trackery przez LoRa. Zapamiętana.
  /// null = jeszcze nie wybrano (wnioskujemy z przypisania – [setup]).
  TrackerSetup? setupChoice;

  /// Ostatni tracker psa w trybie LoRa (id psa → numer węzła) – wraca po
  /// przełączeniu Bluetooth → LoRa, żeby nie wybierać go od nowa.
  final Map<String, int> loraDogNode = {};

  /// Konfiguracja: wybrana, a bez wyboru – z przypisania trackera do psa.
  TrackerSetup get setup {
    final s = setupChoice;
    if (s != null) return s;
    final dn = dogNode;
    return dn != null && myNode != null && dn != myNode ? TrackerSetup.lora : TrackerSetup.bluetooth;
  }

  /// Przełącza konfigurację. [recording] = trwa trening – wtedy nic nie
  /// zmieniamy (źródło pozycji psa nie może się zmienić w trakcie) i zwracamy
  /// komunikat. Bluetooth: tracker psa = tracker połączony z telefonem.
  /// LoRa: wraca ostatni tracker psa w sieci LoRa albo jedyny inny T1000-E.
  Future<String?> setSetup(TrackerSetup s, {bool recording = false}) async {
    if (recording) return tr('Zakończ trening, żeby zmienić tryb trackera. Źródło pozycji psa nie zmienia się w trakcie treningu.');
    final dogId = activeDog();
    final dn = dogNode;
    if (s == TrackerSetup.bluetooth && dn != null && dn != myNode) loraDogNode[dogId] = dn;
    setupChoice = s;
    if (s == TrackerSetup.bluetooth) {
      if (myNode != null && dn != myNode) await assign(myNode!, dogId);
    } else {
      final remembered = loraDogNode[dogId];
      final others = otherNodes.where((n) => n.isT1000E && (dogFor(n.num) == null || dogFor(n.num) == dogId)).toList();
      final pick = remembered != null && remembered != myNode
          ? remembered
          : (others.length == 1 ? others.first.num : null);
      if (pick != null) {
        await assign(pick, dogId);
      } else if (dn != null && dn == myNode) {
        // Tracker przy telefonie nie jest trackerem psa – użytkownik wybierze z listy.
        assigned.remove(dn);
        if (dogNodeChoice == dn) dogNodeChoice = null;
      }
    }
    notifyListeners();
    await _save();
    return null;
  }

  /// W trybie LoRa tracker psa musi być innym urządzeniem niż tracker przy telefonie.
  bool get setupNeedsDogPick => setup == TrackerSetup.lora && (dogNode == null || dogNode == myNode);

  /// Rytm pozycji psa (0.29.0): oczekiwany odstęp wg źródła. Valkor przez
  /// Bluetooth – tryb trackera; Meshtastic przez Bluetooth – ustawienia
  /// trackera albo pomiar; LoRa – zmierzony (interwału nadawania trackera
  /// na psie telefon nie zna).
  Cadence cadenceFor({FixSource? source, DateTime? now}) {
    final src = source ?? dog?.fix?.source;
    final dn = dogNode;
    if (dn == null) return Cadence.unknown;
    final isDirect = dn == myNode;
    if (isDirect && (src == FixSource.valkor || (src == null && valkorActive))) {
      final p = valkor?.periodSec?.toDouble() ?? (valkorActive ? valkorModeFor(mode).periodSec.toDouble() : null);
      return Cadence(p, p == null ? CadenceBasis.unknown : CadenceBasis.trackerMode, PositionPath.valkorBluetooth);
    }
    final path = isDirect ? PositionPath.meshBluetooth : PositionPath.lora;
    final measured = Cadence.measuredSec(diag.cadenceIntervals);
    if (measured != null) return Cadence(measured, CadenceBasis.measured, path);
    final cfg = isDirect ? config.expectedIntervalSec : null;
    if (cfg != null) return Cadence(cfg, CadenceBasis.trackerMode, path);
    return Cadence(null, CadenceBasis.unknown, path);
  }

  /// Próg utraty LoRa (s): przy szybkim rytmie (LoRa co kilka s) – 6 odstępów,
  /// co najmniej 30 s; przy wolnym albo nieznanym – [loraSilentSec].
  double get loraSilentLimitSec {
    if (direct) return loraSilentSec.toDouble();
    final e = Cadence.measuredSec(diag.cadenceIntervals);
    if (e == null || e >= 30) return loraSilentSec.toDouble();
    return math.max(30.0, 6 * e);
  }

  /// Tryb sprzed włączenia poszukiwania (przywracany po jego wyłączeniu).
  TrackMode? _beforeSearch;

  Future<void> setMode(TrackMode m) async {
    if (m == mode) return;
    if (m == TrackMode.search && mode != TrackMode.search) _beforeSearch = mode;
    mode = m;
    notifyListeners();
    await _save();
    await _sendValkorMode();
  }

  /// Tryb aplikacji → tryb firmware Valkor Track (sport 1 s, spacer 5 s, oszczędny 30 s, poszukiwanie).
  static ValkorMode valkorModeFor(TrackMode m) => switch (m) {
        TrackMode.sport => ValkorMode.sport,
        TrackMode.walk => ValkorMode.walk,
        TrackMode.saver => ValkorMode.eco,
        TrackMode.search => ValkorMode.search,
      };

  Future<void> _sendValkorMode() async {
    if (valkor == null || state != CollarState.connected) return;
    try {
      await _writeValkor(valkorCommand(ValkorCmd.setMode, token: 1, arg: valkorModeFor(mode).code));
    } catch (_) {}
  }

  /// Wyłącza poszukiwanie i wraca do poprzedniego trybu.
  Future<void> endSearch() async {
    if (mode != TrackMode.search) return;
    await setMode(_beforeSearch ?? TrackMode.walk);
    _beforeSearch = null;
  }

  /// Tracker wysyła wyraźnie rzadziej, niż zakłada tryb.
  bool get slowerThanMode {
    final m = diag.medianInterval;
    return m != null && m > mode.targetSec * 1.5;
  }

  /// Ustawienia urządzenia połączonego przez Bluetooth (odczytane po połączeniu).
  final config = TrackerConfig();

  /// Oczekiwany odstęp pozycji psa wg ustawień trackera (s). Tylko przy
  /// połączeniu bezpośrednim – przy dwóch modułach odczytujemy ustawienia
  /// urządzenia w kieszeni, a nie trackera na psie.
  double? get expectedIntervalSec {
    if (!direct) return null;
    // Firmware Valkor Track: odstęp wynika z trybu w trackerze (pomiar GNSS → Bluetooth).
    final v = valkor;
    if (valkorActive && v?.periodSec != null) return v!.periodSec!.toDouble();
    return config.expectedIntervalSec;
  }

  /// Ustawienia trackera pasują do trybu (null = nie wiadomo).
  bool? get trackerMatchesMode => direct && config.known ? mode.profile.matches(config) : null;

  /// Tryb, którego ustawienia są zapisane w trackerze (odczyt z urządzenia);
  /// null = ustawienia własne albo nieznane.
  TrackMode? get deviceMode {
    if (!direct || !config.known) return null;
    for (final m in const [TrackMode.sport, TrackMode.walk, TrackMode.saver]) {
      if (m.profile.matches(config)) return m;
    }
    return null;
  }

  /// Obserwowany odstęp wyraźnie gorszy niż wynika z ustawień trackera
  /// (mediana ponad 1,5 × albo pojedyncze przerwy ponad 4 × i ponad 30 s).
  bool get intervalMismatch {
    final e = expectedIntervalSec, m = diag.medianInterval, sp = diag.intervalSpread;
    if (e == null || m == null) return false;
    return m > e * 1.5 || (sp != null && sp.max > math.max(30, e * 4));
  }

  /// Zmiana ustawień trackera: stan, profil, błąd.
  ProfileApply applyState = ProfileApply.idle;
  TrackerProfile? pendingProfile;
  String? applyError;
  DateTime? _appliedAt;
  Timer? _verify;

  /// Zapisuje w trackerze ustawienia profilu [p]. Tracker po zmianie
  /// uruchamia się ponownie; po ponownym połączeniu aplikacja odczytuje
  /// ustawienia i sprawdza, czy zmiana się zapisała. Zwraca błąd albo null.
  Future<String?> applyProfile(TrackerProfile p) async {
    final me = myNode;
    if (!connected || me == null || !config.known) return tr('Najpierw połącz tracker i poczekaj na odczyt jego ustawień.');
    if (!direct) {
      return tr('Zmiana ustawień działa, gdy telefon jest połączony bezpośrednio z trackerem na psie.');
    }
    final lora = p.loraBytes(config);
    final pos = p.positionBytes(config);
    pendingProfile = p;
    applyState = ProfileApply.waiting;
    applyError = null;
    _appliedAt = DateTime.now();
    _verifyPending = false;
    _expectReboot = true;
    notifyListeners();
    try {
      // Każda sekcja osobno, przez kolejkę Bluetooth (bez równoległego
      // odczytu). Firmware zapisuje sekcję od razu i po kilku sekundach
      // uruchamia się ponownie – wtedy Android zgłasza zwykle błąd GATT 133
      // albo rozłączenie. To oczekiwane: łączymy się ponownie i sprawdzamy.
      if (lora != null) await _write(encodeSetConfig(me, 6, lora, id: meshRandomId()));
      await _write(encodeSetConfig(me, 2, pos, id: meshRandomId()));
    } catch (e) {
      _expectReboot = false;
      applyState = ProfileApply.failed;
      applyError = gattHint(e) ?? tr('Nie udało się wysłać ustawień: {0}', [e]);
      notifyListeners();
      return applyError;
    }
    // Gdy tracker nie uruchomi się ponownie, sami odczytujemy ustawienia.
    _verify?.cancel();
    _verify = Timer(const Duration(seconds: 25), () async {
      if (applyState != ProfileApply.waiting) return;
      if (connected) {
        try {
          await verifyRead();
          await _drain();
        } catch (_) {}
      }
      _verify = Timer(const Duration(seconds: 35), () {
        if (applyState != ProfileApply.waiting) return;
        applyState = ProfileApply.failed;
        applyError = tr('Tracker nie potwierdził zmiany. Sprawdź ustawienia w aplikacji Meshtastic.');
        notifyListeners();
      });
    });
    return null;
  }

  /// Prosi tracker o pełny odczyt ustawień, który potwierdzi (albo nie)
  /// zapis profilu. Zwraca identyfikator odczytu.
  @visibleForTesting
  Future<int> verifyRead() async {
    _expectReboot = false;
    _configId = meshRandomId();
    _verifyPending = true;
    await _write(encodeWantConfig(_configId));
    return _configId;
  }

  /// Po odczycie ustawień: czy zmiana z aplikacji naprawdę się zapisała.
  /// Liczy się tylko pełny odczyt ustawień rozpoczęty po zapisie (po
  /// ponownym połączeniu albo nasz ponowny odczyt) – nie wcześniejszy.
  void _checkApplied(DateTime t, int completeId) {
    final p = pendingProfile, at = _appliedAt;
    if (applyState != ProfileApply.waiting || p == null || at == null || !t.isAfter(at)) return;
    if (!_verifyPending || completeId != _configId) return;
    _verifyPending = false;
    _verify?.cancel();
    if (p.matches(config)) {
      applyState = ProfileApply.verified;
      applyError = null;
    } else {
      applyState = ProfileApply.failed;
      applyError = tr('Tracker nie przyjął wszystkich zmian: {0}.', [p.diff(config).map((d) => d.$1).join(', ')]);
    }
  }

  /// Ile czasu (s) firmware Meshtastic nie odpowiada na kolejne zapytanie
  /// o pozycję (PositionModule: „Skip Position reply since we sent a reply
  /// <3min ago”). Częstsze zapytania tylko zajmują Bluetooth i radio.
  static const requestThrottleSec = 180;

  /// Identyfikatory wysłanych zapytań o pozycję (do liczenia odpowiedzi).
  final Set<int> _requestIds = {};
  DateTime? _openedAt;

  /// Odczyt ustawień po zapisie – tylko on potwierdza zmianę.
  bool _verifyPending = false;

  /// Tracker uruchomi się ponownie po zapisie ustawień (rozłączenie oczekiwane).
  bool _expectReboot = false;

  /// Czytelny opis błędu Bluetooth GATT (133 i podobne), null = inny błąd.
  static String? gattHint(Object e) {
    final s = e.toString();
    if (s.contains('133') || s.toUpperCase().contains('GATT')) {
      return tr('Błąd Bluetooth (GATT {0}). Zwykle znaczy, że połączenie zerwało się w trakcie operacji – np. tracker uruchamia się ponownie albo jest za daleko. Aplikacja połączy się ponownie i sprawdzi ustawienia.',
          [RegExp(r'133|\d{2,3}').firstMatch(s)?.group(0) ?? '?']);
    }
    return null;
  }

  /// Przypisanie trackerów do profili psów: numer urządzenia → id psa.
  final Map<int, String> assigned = {};

  /// Id aktualnie wybranego psa (podmieniane w testach).
  static String Function() activeDog = () => DogProfiles.instance.activeId;

  final Map<int, CollarNode> nodes = {};
  final _fixes = StreamController<CollarFix>.broadcast();

  /// Sprawdzone pomiary GPS ze wszystkich urządzeń w sieci. Odbiorca wybiera
  /// urządzenie po [CollarFix.node] – trening blokuje je na starcie.
  Stream<CollarFix> get fixes => _fixes.stream;

  /// Liczniki do ekranu diagnostyki.
  final diag = CollarDiagnostics();

  /// Firmware Valkor Track w połączonym trackerze (null = zwykły Meshtastic).
  ValkorSession? valkor;
  StreamSubscription<Uint8List>? _valkorSub;

  /// Kanał Valkor potwierdzony w tym połączeniu (przyszedł poprawny pakiet).
  bool get valkorActive => valkor?.confirmed == true && state == CollarState.connected;

  /// Progi aktualności dla trybu ustawionego w trackerze (a gdy nieznany – w aplikacji).
  FreshnessLimits get valkorLimits => FreshnessLimits.of(valkor?.deviceMode ?? valkorModeFor(mode));

  /// Kanał Valkor dostarcza pakiety teraz: potwierdzony, Bluetooth połączony
  /// i ostatni pakiet nie starszy niż próg ciszy dla trybu. Gdy kanał
  /// zamilknie, pozycje Meshtastic tego trackera są przyjmowane (tryb
  /// awaryjny), a po powrocie pakietów Valkor – znowu pomijane.
  /// 0.27.6: czy odbiornik trackera miał ważny fix przez całą przerwę między
  /// dwoma pomiarami na żywo [prev] → [f]. Dowód: numer pomiaru GNSS (fixId,
  /// protokół Valkor 1.1+) rośnie o 1 przy każdym ważnym pomiarze, także bez
  /// połączenia; przyrost zgodny z czasem pomiarów (okres [periodSec], 1 Hz
  /// gdy nieznany) = brak utraconych epok. Restart trackera zeruje numerację,
  /// więc przyrost się nie zgadza. Brak numerów (Meshtastic, firmware 0.1.0)
  /// albo czasu GNSS = nie wiadomo → false (ostrożna walidacja).
  static bool gnssContinuous(CollarFix? prev, CollarFix f, {double? periodSec}) {
    if (prev == null || prev.source != FixSource.valkor || f.source != FixSource.valkor) return false;
    final a = prev.fixId, b = f.fixId;
    if (a == null || b == null || a == 0 || b == 0 || !prev.timeIsFix || !f.timeIsFix) return false;
    final dt = f.fixAt.difference(prev.fixAt).inMilliseconds / 1000;
    if (dt <= 0 || dt > 12 * 3600) return false;
    var delta = b - a;
    if (delta <= 0) delta += 0xFFFF; // licznik 1..65535 (0 = brak)
    final period = (periodSec ?? 1.0).clamp(0.5, 30.0);
    final expected = dt / period;
    return delta >= 0.9 * expected - 1 && delta <= 1.1 * expected + 2;
  }

  bool valkorDelivering(DateTime t) {
    final v = valkor, rx = v?.lastRx;
    if (v == null || rx == null || state != CollarState.connected) return false;
    return t.difference(rx).inMilliseconds / 1000 <= valkorLimits.channelSilentSec;
  }

  /// Po tylu sekundach od subskrypcji bez żadnego pakietu Valkor (albo od
  /// ostatniego pakietu – patrz [FreshnessLimits.channelSilentSec]) aplikacja
  /// ponawia inicjalizację kanału; najwyżej [valkorMaxReinit] razy na połączenie.
  static const valkorFirstPacketSec = 6;

  /// Historia z trackera starsza niż tyle sekund przed uruchomieniem
  /// aplikacji to poprzednia sesja (pojemność bufora trackera to ~12 min
  /// w SPORT, więc 30 min obejmuje każdą przerwę z bieżącego spaceru).
  static const historyBeforeSessionSec = 1800;
  static const valkorMaxReinit = 3;

  /// Zamiast zapisu komend Valkor przez Bluetooth (testy).
  @visibleForTesting
  Future<void> Function(Uint8List data)? valkorWriteOverride;

  /// Eksperymentalny tryb szybkiego śledzenia (diagnostyka).
  late final fast = FastModeExperiment(this);

  /// Początek śledzenia w tej sesji aplikacji (pierwsze łączenie). Pomiary
  /// starsze to poprzednia sesja – nie trafiają do pozycji ani trasy.
  DateTime? sessionStart;

  /// Przez tyle sekund po połączeniu opóźnione pakiety traktujemy jako
  /// zaległą kolejkę trackera (pomiary historyczne).
  static const backlogWindowSec = 30;

  /// Po tylu sekundach bez wiadomości od trackera w sieci LoRa uznajemy go za niesłyszalnego.
  static const loraSilentSec = 180;

  /// Automatyczne odzyskiwanie łączności (0.27.3): decyzje, liczniki, przerwy.
  final recovery = LinkRecovery();
  StreamSubscription<AvailabilityState>? _adapterSub;

  /// Nieudane odczyty kanału Meshtastic z rzędu (martwe połączenie GATT).
  int _readFails = 0;

  bool _loaded = false;
  bool _wanted = false;

  /// „Chcę być połączony” (testy odzyskiwania połączenia).
  @visibleForTesting
  set wantedForTest(bool v) => _wanted = v;

  /// Czy czeka zaplanowana próba łączenia (testy).
  @visibleForTesting
  bool get retryPending => _retry?.isActive ?? false;
  StreamSubscription<BleConnectionChange>? _connSub;
  StreamSubscription<Uint8List>? _notifySub;
  Timer? _poll;
  Timer? _retry;
  bool _opening = false;
  bool _draining = false;
  bool _drainAgain = false;
  int _configId = 0;

  bool get supported => !kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS);
  bool get connected => state == CollarState.connected;
  bool get paired => deviceId != null;

  /// Urządzenie, którego pozycje traktujemy jako pozycje psa.
  ///
  /// Gdy użytkownik nie wybrał: jedyna inna obroża T1000-E w sieci,
  /// a gdy jej nie ma – urządzenie połączone z telefonem (obroża na psie).
  int? get dogNode => nodeForDog(activeDog());

  /// Tracker psa [dogId]: przypisany do jego profilu, a gdy go nie ma –
  /// wcześniejszy wspólny wybór albo wybór automatyczny (z pominięciem
  /// trackerów przypisanych innym psom).
  int? nodeForDog(String dogId) {
    for (final e in assigned.entries) {
      if (e.value == dogId) return e.key;
    }
    bool free(int? n) => n != null && !assigned.containsKey(n);
    if (free(dogNodeChoice)) return dogNodeChoice;
    final others = nodes.values.where((n) => n.num != myNode && n.isT1000E && free(n.num)).toList();
    if (others.length == 1) return others.first.num;
    return free(myNode) ? myNode : null;
  }

  /// Id psa, do którego przypisano tracker [node] (null = nieprzypisany).
  String? dogFor(int node) => assigned[node];

  /// Przypisuje tracker do psa (jeden tracker na psa). [dogId] null = odpina.
  Future<void> assign(int node, String? dogId) async {
    if (dogId == null) {
      assigned.remove(node);
    } else {
      assigned.removeWhere((_, d) => d == dogId);
      assigned[node] = dogId;
    }
    notifyListeners();
    await _save();
  }

  /// true = telefon połączony bezpośrednio z obrożą na psie.
  bool get direct => dogNode != null && dogNode == myNode;

  CollarNode? get dog => dogNode == null ? null : nodes[dogNode];

  /// Tracker psa [dogId] do podglądu na ekranie Valkor Track. Aktywny pies –
  /// jak [dogNode] (także wybór automatyczny); inne psy – tylko tracker
  /// przypisany do ich profilu (nie zgadujemy cudzego).
  int? viewNode(String dogId) {
    if (dogId == activeDog()) return dogNode;
    for (final e in assigned.entries) {
      if (e.value == dogId) return e.key;
    }
    return null;
  }

  CollarNode? nodeOf(String dogId) {
    final n = viewNode(dogId);
    return n == null ? null : nodes[n];
  }

  /// Ostatnie znane pozycje psów (id psa → pozycja), zapisywane w telefonie.
  final Map<String, LastSeen> lastSeen = {};
  final Map<String, DateTime> _lastSeenSaved = {};

  /// Najświeższa znana pozycja psa: bieżący pomiar albo zapamiętana.
  LastSeen? lastKnown(String dogId) {
    final n = nodeOf(dogId);
    final f = n?.fix;
    final saved = lastSeen[dogId];
    if (f != null && (saved == null || !f.fixAt.isBefore(saved.at))) {
      return LastSeen(f.lat, f.lng, f.fixAt, battery: n!.battery, node: n.num);
    }
    return saved;
  }

  /// Zapamiętuje pozycję psa, do którego należy tracker [node] (co najwyżej
  /// raz na [_lastSeenEverySec] s, żeby nie zapisywać przy każdym pomiarze).
  static const _lastSeenEverySec = 30;
  void _rememberLast(int node, CollarFix f, DateTime now) {
    final ids = <String>{
      for (final e in assigned.entries)
        if (e.key == node) e.value,
      if (node == dogNode) activeDog(),
    };
    var changed = false;
    for (final id in ids) {
      final old = lastSeen[id];
      if (old != null && f.fixAt.isBefore(old.at)) continue;
      lastSeen[id] = LastSeen(f.lat, f.lng, f.fixAt, battery: nodes[node]?.battery, node: node);
      final saved = _lastSeenSaved[id];
      if (saved == null || now.difference(saved).inSeconds >= _lastSeenEverySec) {
        _lastSeenSaved[id] = now;
        changed = true;
      }
    }
    if (changed) unawaited(_save());
  }

  /// Usuwa zapamiętaną pozycję psa (np. po usunięciu profilu).
  Future<void> forgetLastSeen(String dogId) async {
    if (lastSeen.remove(dogId) == null) return;
    notifyListeners();
    await _save();
  }

  /// Inne urządzenia w sieci (do wyboru, które jest na psie).
  List<CollarNode> get otherNodes => nodes.values.where((n) => n.num != myNode).toList()
    ..sort((a, b) => (b.lastHeard ?? DateTime(2000)).compareTo(a.lastHeard ?? DateTime(2000)));

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    AppState.instance.observe();
    _watchAdapter();
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_key);
      if (raw == null) return;
      final j = jsonDecode(raw) as Map<String, dynamic>;
      deviceId = j['id'] as String?;
      deviceName = j['name'] as String?;
      dogNodeChoice = jsonInt(j['dog']);
      mode = TrackMode.values.asNameMap()[j['mode']] ?? TrackMode.walk;
      setupChoice = TrackerSetup.values.asNameMap()[j['setup']];
      final ld = j['loraDog'];
      if (ld is Map) {
        for (final e in ld.entries) {
          final n = jsonInt(e.value);
          if (n != null) loraDogNode['${e.key}'] = n;
        }
      }
      if (mode == TrackMode.search) mode = TrackMode.walk; // poszukiwanie nie przetrwa restartu
      final a = j['assign'];
      if (a is Map) {
        for (final e in a.entries) {
          final n = int.tryParse('${e.key}');
          if (n != null && e.value is String) assigned[n] = e.value as String;
        }
      }
      final l = j['last'];
      if (l is Map) {
        for (final e in l.entries) {
          final v = LastSeen.fromJson(e.value);
          if (v != null) lastSeen['${e.key}'] = v;
        }
      }
    } catch (e) {
      logError('Obroża GPS', e);
    }
  }

  Future<void> _save() async {
    try {
      final p = await SharedPreferences.getInstance();
      await SafePrefs.setString(p, _key, jsonEncode({
        'id': deviceId,
        'name': deviceName,
        'dog': dogNodeChoice,
        'assign': {for (final e in assigned.entries) '${e.key}': e.value},
        'mode': (mode == TrackMode.search ? (_beforeSearch ?? TrackMode.walk) : mode).name,
        if (setupChoice != null) 'setup': setupChoice!.name,
        if (loraDogNode.isNotEmpty) 'loraDog': loraDogNode,
        if (lastSeen.isNotEmpty) 'last': {for (final e in lastSeen.entries) e.key: e.value.toJson()},
      }));
    } catch (e) {
      logError('Obroża GPS', e);
    }
  }

  /// Wybór urządzenia na psie – przypisuje je do aktualnego psa.
  Future<void> chooseDog(int? node) async {
    // 0.29.0: wybór z listy ustala też tryb trackera (tracker połączony z
    // telefonem = Bluetooth, inne urządzenie w sieci = LoRa).
    if (node != null && setupChoice != null && myNode != null) {
      setupChoice = node == myNode ? TrackerSetup.bluetooth : TrackerSetup.lora;
      if (node != myNode) loraDogNode[activeDog()] = node;
    }
    if (node == null) {
      assigned.removeWhere((_, d) => d == activeDog());
      dogNodeChoice = null;
      notifyListeners();
      await _save();
      return;
    }
    await assign(node, activeDog());
  }

  /// Uprawnienia i włączony Bluetooth. Zwraca komunikat błędu albo null.
  Future<String?> prepare() async {
    if (!supported) return tr('Obroża GPS działa tylko w aplikacji na telefonie.');
    try {
      await UniversalBle.requestPermissions(withAndroidFineLocation: false);
    } catch (_) {
      return tr('Bez zgody na Bluetooth aplikacja nie połączy się z obrożą. Włącz ją w ustawieniach telefonu.');
    }
    try {
      final s = await UniversalBle.getBluetoothAvailabilityState();
      if (s == AvailabilityState.poweredOff) return tr('Włącz Bluetooth w telefonie.');
      if (s == AvailabilityState.unsupported) return tr('Ten telefon nie obsługuje Bluetooth LE.');
    } catch (_) {}
    return null;
  }

  /// Wyszukiwanie urządzeń Meshtastic w pobliżu.
  Stream<BleDevice> scan() {
    final out = StreamController<BleDevice>();
    final sub = UniversalBle.scanStream.listen(out.add);
    UniversalBle.startScan(scanFilter: ScanFilter(withServices: [MeshBle.service])).catchError((Object e) {
      out.addError(e);
    });
    out.onCancel = () async {
      await sub.cancel();
      try {
        await UniversalBle.stopScan();
      } catch (_) {}
    };
    return out.stream;
  }

  /// Łączy z zapamiętanym urządzeniem, jeśli jest i nie jest już połączone.
  Future<void> reconnectSaved() async {
    await load();
    if (!supported || deviceId == null || state != CollarState.off) return;
    if (await prepare() != null) return;
    unawaited(connect(deviceId!, name: deviceName));
  }

  Future<void> connect(String id, {String? name}) async {
    if (deviceId != id) {
      valkor = null;
      nodes.clear();
      myNode = null;
      dogNodeChoice = null;
    }
    deviceId = id;
    deviceName = name ?? deviceName;
    _wanted = true;
    await _save();
    await _open();
  }

  Future<void> _open() async {
    final id = deviceId;
    // Nigdy dwie próby łączenia naraz (np. ręczne „Połącz” w trakcie ponawiania).
    if (id == null || !_wanted || _opening || state == CollarState.connected) return;
    _opening = true;
    try {
      await _openInner(id);
    } finally {
      _opening = false;
    }
  }

  Future<void> _openInner(String id) async {
    _retry?.cancel();
    if (recovery.adapterOff) return; // czekamy na włączenie Bluetooth
    sessionStart ??= DateTime.now();
    recovery.onAttempt();
    // Po połączeniu pozycję trackera sprawdzamy przy pierwszym pomiarze na żywo:
    // gdy numeracja pomiarów GNSS potwierdza ciągły fix przez przerwę (H5–H8),
    // bez ponownej stabilizacji; w przeciwnym razie – od nowa (seria spójnych pomiarów).
    for (final n in nodes.values) {
      n.reconnectCheckPending = true;
    }
    state = CollarState.connecting;
    error = null;
    notifyListeners();
    try {
      await _connSub?.cancel();
      // Po „urządzenie nie znalezione” Android nie zna już trackera – krótkie
      // skanowanie odświeża go w systemie (tylko pierwsza próba po błędzie).
      if (recovery.needScan) {
        recovery.needScan = false;
        recovery.scans++;
        await _scanFor(id, const Duration(seconds: 8));
      }
      await UniversalBle.connect(id, timeout: const Duration(seconds: 20));
      // 0.27.4: przyczyna rozłączenia z systemu (utrata zasięgu / tracker
      // zamknął połączenie / nieudane połączenie) – do diagnostyki i CSV.
      _connSub = UniversalBle.connectionChangeStream(id).listen((c) {
        if (c.isConnected) return;
        final reason = CollarDiagnostics.disconnectReason(c.errorCode?.name, c.nativeErrorCode);
        diag.noteDisconnect(reason);
        _onLost(why: '${tr('Bluetooth rozłączony')} ($reason)');
      });
      final services = await UniversalBle.discoverServices(id);
      if (!services.any((s) => s.uuid.toLowerCase() == MeshBle.service)) {
        throw Exception(tr('To urządzenie nie ma oprogramowania Meshtastic.'));
      }
      if (defaultTargetPlatform == TargetPlatform.android) {
        try {
          if (await UniversalBle.isPaired(id) != true) await UniversalBle.pair(id);
        } catch (_) {
          // Część urządzeń paruje się dopiero przy pierwszym odczycie.
        }
        await _negotiateMtu(id);
      }
      await _notifySub?.cancel();
      _notifySub = UniversalBle.characteristicValueStream(id, MeshBle.fromNum).listen((_) => _drain());
      try {
        await UniversalBle.subscribeNotifications(id, MeshBle.service, MeshBle.fromNum);
      } catch (_) {
        // Bez powiadomień i tak odpytujemy urządzenie co kilka sekund.
      }
      _gattRefreshedThisConn = false;
      _valkorUnavailable = false;
      final rev = await _readSoftwareRev(id);
      if (rev != null) diag.softwareRev = rev;
      var hasValkor = hasService(services, ValkorBle.service);
      // 0.27.5: Android pamięta listę usług sparowanego trackera. Po zmianie firmware
      // może podawać starą listę – wtedy jedno odświeżenie pamięci GATT na połączenie.
      if (!hasValkor && revIsValkor(diag.softwareRev)) {
        final fresh = await _refreshServices(id, tr('brak usługi Valkor, a firmware to Valkor Track'));
        if (fresh != null) hasValkor = hasService(fresh, ValkorBle.service);
      }
      valkorService = hasValkor
          ? ValkorService.present
          : (revIsValkor(diag.softwareRev) ? ValkorService.missing : ValkorService.notValkor);
      diag.valkorService = valkorService.name;
      if (valkorService == ValkorService.missing) {
        diag.addBleEvent(DateTime.now(), BleEvent.valkorMissing, diag.softwareRev);
      }
      await _openValkor(id, hasValkor);
      _openedAt = DateTime.now();
      config.clear();
      _configId = meshRandomId();
      // Po zapisie ustawień ten odczyt je weryfikuje.
      if (applyState == ProfileApply.waiting) _verifyPending = true;
      _expectReboot = false;
      await _write(encodeWantConfig(_configId));
      await _drain();
      state = CollarState.connected;
      _readFails = 0;
      diag.connectedAt = DateTime.now();
      recovery.onConnected(diag.connectedAt!);
      final loss = diag.lastLoss;
      diag.addBleEvent(diag.connectedAt!, BleEvent.connected,
          loss == null ? null : tr('po {0} s przerwy', [diag.connectedAt!.difference(loss.at).inSeconds]));
      notifyListeners();
      _poll?.cancel();
      _poll = Timer.periodic(const Duration(seconds: 1), (_) => _tickPoll());
      await _startValkor();
    } catch (e) {
      error = _message(e);
      diag.lastError = CollarDiagnostics.bleErrorText(e);
      diag.addBleEvent(DateTime.now(), BleEvent.failed, CollarDiagnostics.bleErrorText(e));
      final code = CollarDiagnostics.bleErrorCode(e);
      recovery.onConnectFailed(code == 'gatt_133' ? 'gatt133' : code);
      recovery.onLost(DateTime.now(), tr('nieudane łączenie'));
      // Zamknięcie klienta GATT po nieudanej próbie (błąd 133 zostawia go
      // otwartego – kolejna próba znowu kończy się 133).
      try {
        await UniversalBle.disconnect(id);
      } catch (_) {}
      _onLost();
    }
  }

  /// Żądane MTU i wymagane przez protokół Valkor.
  static const mtuRequest = 512;

  /// Negocjacja MTU (Android): zapamiętuje rzeczywistą wartość. Gdy jest
  /// mniejsza niż wymaga protokół Valkor ([ValkorBle.minMtu]) – jedna
  /// ponowna próba po chwili.
  Future<void> _negotiateMtu(String id) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      diag.mtuAttempts++;
      try {
        final m = await bleOp(() => UniversalBle.requestMtu(id, mtuRequest), retries: 0);
        noteMtu(m, at: DateTime.now());
        if (m >= ValkorBle.minMtu) return;
      } catch (e) {
        diag.mtuError = CollarDiagnostics.bleErrorText(e);
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }

  /// Wynik negocjacji MTU (także z testów).
  @visibleForTesting
  void noteMtu(int mtu, {DateTime? at}) {
    diag.mtu = mtu;
    diag.mtuAt = at ?? DateTime.now();
    diag.mtuError = null;
    valkor?.mtu = mtu;
    notifyListeners();
  }

  String _message(Object e) {
    final s = e.toString();
    if (s.contains('Meshtastic')) return s.replaceFirst('Exception: ', '');
    return tr('Nie udało się połączyć z obrożą. Sprawdź, czy jest włączona i blisko telefonu, a aplikacja Meshtastic jest z nią rozłączona.');
  }

  void _onLost({String? why, DateTime? at}) {
    _poll?.cancel();
    _poll = null;
    if (_wanted) recovery.onLost(at ?? DateTime.now(), why ?? error ?? tr('utrata połączenia'));
    valkor?.stats.resetLink();
    valkor?.onDisconnected();
    if (state == CollarState.connected) {
      diag.addBleEvent(DateTime.now(), BleEvent.lost, why ?? error);
    }
    if (!_wanted) {
      state = CollarState.off;
      notifyListeners();
      return;
    }
    // Już czekamy na ponowne łączenie – drugie zgłoszenie utraty nic nie zmienia.
    if (state == CollarState.lost && _retry?.isActive == true) return;
    state = CollarState.lost;
    diag.reconnects++;
    notifyListeners();
    // Po zapisie ustawień tracker uruchamia się ponownie – łączymy po 8 s.
    if (_expectReboot) {
      _retry?.cancel();
      _retry = Timer(const Duration(seconds: 8), _open);
      return;
    }
    // Bluetooth w telefonie wyłączony – czekamy na jego włączenie (bez prób).
    if (recovery.adapterOff) return;
    // Ponawianie z rosnącą przerwą: 1, 2, 3, 5, 8 s przez pierwsze 5 min,
    // potem co 15 s, po 15 min co 30 s (bateria telefonu).
    _retry?.cancel();
    _retry = Timer(recovery.nextDelay(DateTime.now()), _open);
  }

  /// Zmiany adaptera Bluetooth w telefonie: po wyłączeniu połączenie GATT
  /// jest martwe (wtyczka nie zawsze zgłasza rozłączenie) – zamykamy je i
  /// czekamy; po włączeniu łączymy się od razu.
  void _watchAdapter() {
    if (!supported || _adapterSub != null) return;
    try {
      _adapterSub = UniversalBle.availabilityStream.listen(onAdapterState, onError: (_) {});
    } catch (_) {}
  }

  /// Zmiana stanu Bluetooth w telefonie (także z testów).
  @visibleForTesting
  void onAdapterState(AvailabilityState s, {DateTime? now}) {
    final t = now ?? DateTime.now();
    if (s == AvailabilityState.poweredOff) {
      if (recovery.adapterOff) return;
      recovery.adapterOff = true;
      recovery.adapterOffEvents++;
      diag.addBleEvent(t, BleEvent.adapterOff);
      if (!_wanted) return;
      final wasUp = state == CollarState.connected || state == CollarState.connecting;
      _retry?.cancel();
      if (wasUp) {
        unawaited(_teardown());
        error = tr('Bluetooth w telefonie jest wyłączony.');
        _onLost(why: tr('Bluetooth w telefonie wyłączony'), at: t);
      } else {
        recovery.onLost(t, tr('Bluetooth w telefonie wyłączony'));
      }
      notifyListeners();
    } else if (s == AvailabilityState.poweredOn) {
      if (!recovery.adapterOff) return;
      recovery.adapterOff = false;
      diag.addBleEvent(t, BleEvent.adapterOn);
      if (!_wanted || state == CollarState.connected) return;
      recovery.resetBackoff();
      error = null;
      state = CollarState.lost;
      _retry?.cancel();
      // Chwila na uruchomienie stosu Bluetooth.
      _retry = Timer(reconnectOpenDelay, _open);
      notifyListeners();
    }
  }

  /// Opóźnienie łączenia po włączeniu Bluetooth / wymuszonym rozłączeniu.
  static const reconnectOpenDelay = Duration(milliseconds: 1200);

  /// Zamyka połączenie GATT i subskrypcje (bez zmiany „chcę być połączony”).
  Future<void> _teardown() async {
    _poll?.cancel();
    _poll = null;
    await _notifySub?.cancel();
    await _connSub?.cancel();
    await _valkorSub?.cancel();
    _notifySub = null;
    _connSub = null;
    _valkorSub = null;
    valkor?.onDisconnected();
    // Operacje czekające na martwym połączeniu nie mogą blokować nowego.
    _bleChain = Future.value();
    _draining = false;
    final id = deviceId;
    if (id != null && supported) {
      try {
        await UniversalBle.disconnect(id);
      } catch (_) {}
    }
  }

  /// Pełne ponowne połączenie: Bluetooth „połączony”, ale bez transmisji.
  Future<void> _forceReconnect(String why) async {
    if (_opening || state != CollarState.connected) return;
    recovery.forcedReconnects++;
    final v = valkor;
    if (v != null && v.lastRxThisConnection == null) diag.valkorDeadConnects++;
    diag.addBleEvent(DateTime.now(), BleEvent.forcedReconnect, why);
    await _teardown();
    recovery.onLost(DateTime.now(), why);
    recovery.resetBackoff();
    state = CollarState.lost;
    diag.reconnects++;
    valkor?.stats.resetLink();
    notifyListeners();
    _retry?.cancel();
    _retry = Timer(reconnectOpenDelay, _open);
  }

  /// Krótkie skanowanie, aż system zobaczy tracker [id] (po DEVICE_NOT_FOUND).
  Future<void> _scanFor(String id, Duration max) async {
    final found = Completer<void>();
    StreamSubscription<BleDevice>? sub;
    try {
      sub = UniversalBle.scanStream.listen((d) {
        if (d.deviceId.toLowerCase() == id.toLowerCase() && !found.isCompleted) found.complete();
      });
      await UniversalBle.startScan(scanFilter: ScanFilter(withServices: [MeshBle.service]));
      await found.future.timeout(max, onTimeout: () {});
    } catch (_) {
    } finally {
      await sub?.cancel();
      try {
        await UniversalBle.stopScan();
      } catch (_) {}
    }
  }

  Future<void> disconnect({bool forget = false}) async {
    _wanted = false;
    recovery.current = null;
    _poll?.cancel();
    _retry?.cancel();
    await _notifySub?.cancel();
    await _connSub?.cancel();
    await _valkorSub?.cancel();
    _notifySub = null;
    _connSub = null;
    _valkorSub = null;
    valkor = null;
    final id = deviceId;
    if (id != null && supported) {
      try {
        await UniversalBle.disconnect(id);
      } catch (_) {}
    }
    state = CollarState.off;
    if (forget) {
      deviceId = null;
      deviceName = null;
      dogNodeChoice = null;
      myNode = null;
      nodes.clear();
      await _save();
    }
    notifyListeners();
  }

  /// Zamiast zapisu przez Bluetooth (testy).
  @visibleForTesting
  Future<void> Function(Uint8List data)? writeOverride;

  Future<void> _write(Uint8List data) async {
    final w = writeOverride;
    final id = deviceId;
    if (w == null && id == null) return;
    await bleOp(() => w != null ? w(data) : UniversalBle.write(id!, MeshBle.service, MeshBle.toRadio, data), retries: 2);
  }

  /// Kolejka operacji Bluetooth: jedna naraz. Android nie obsługuje dwóch
  /// operacji GATT jednocześnie – zapis w trakcie odczytu kończy się często
  /// błędem 133. Nieudana operacja jest ponawiana najwyżej [retries] razy
  /// (po 0,4 s, 0,8 s…), potem błąd idzie dalej.
  Future<void> _bleChain = Future.value();

  @visibleForTesting
  Future<T> bleOp<T>(Future<T> Function() op, {int retries = 1}) {
    final c = Completer<T>();
    _bleChain = _bleChain.then((_) async {
      for (var attempt = 0;; attempt++) {
        try {
          c.complete(await op());
          return;
        } catch (e) {
          // Po zerwaniu połączenia operacje w toku kończą się błędem – to
          // skutek utraty, nie osobny problem: liczymy osobno i nie ponawiamy.
          final down = state == CollarState.off || state == CollarState.lost;
          diag.noteBleError(e, down: down, at: DateTime.now());
          if (attempt >= retries || down || _disconnectError(e)) {
            diag.bleFailures++;
            c.completeError(e);
            return;
          }
          diag.bleRetries++;
          await Future<void>.delayed(Duration(milliseconds: 400 * (attempt + 1)));
        }
      }
    });
    return c.future;
  }

  static bool _disconnectError(Object e) {
    final c = CollarDiagnostics.bleErrorCode(e);
    return c == 'deviceDisconnected' || c == 'connectionTerminated' || c == 'operationCancelled' || c == 'deviceNotFound';
  }

  int _tick = 0;

  void _tickPoll() {
    if (state != CollarState.connected) return;
    final tick = _tick++;
    // W trakcie zapisu ustawień nie odczytujemy – kolejka i tak by czekała.
    if (_expectReboot) return;
    // Odczyt kolejki co [TrackMode.readSec] s (powiadomienia i tak budzą odczyt od razu).
    if (tick % mode.readSec == 0) _drain();
    final now = DateTime.now();
    if (valkor?.historyDoneDue(now) ?? false) {
      valkor!.onHistoryDone(now);
      recovery.onHistoryDone(now);
      notifyListeners();
    }
    _historyHousekeeping(now);
    switch (recoveryActionDue(now)) {
      case RecoveryAction.resubscribe:
        recovery.resubscribes++;
        unawaited(_reinitValkor(valkorReinitDue(now) ?? tr('brak pakietów')));
      case RecoveryAction.reconnect:
        unawaited(_forceReconnect(_readFails >= LinkRecovery.readFailLimit
            ? tr('{0} nieudanych odczytów z rzędu', [_readFails])
            : tr('Bluetooth połączony bez transmisji')));
        return;
      case RecoveryAction.none:
        break;
    }
    // Sygnał Bluetooth co 10 s.
    final id = deviceId;
    // Przez kolejkę – odczyt sygnału równolegle z odczytem danych daje błędy GATT.
    if (id != null && tick % 10 == 0) {
      bleOp(() => UniversalBle.readRssi(id), retries: 0).then((v) {
        diag.bleRssi = v;
        diag.bleRssiAt = DateTime.now();
      }).catchError((_) {});
    }
    final req = positionRequestDue(now);
    if (req != null) {
      final rid = meshRandomId();
      _requestIds.add(rid);
      if (_requestIds.length > 20) _requestIds.remove(_requestIds.first);
      diag.requestsSent++;
      diag.lastRequestAt = now;
      _write(encodePositionRequest(req, id: rid)).catchError((_) {});
    }
  }

  /// Do kogo wysłać zapytanie o pozycję teraz (null = nie wysyłać).
  ///
  /// Firmware odpowiada najwyżej raz na 3 minuty, więc pytamy tylko wtedy,
  /// gdy naprawdę brakuje pozycji: chwilę po połączeniu, jeśli jeszcze jej
  /// nie ma, albo gdy ostatni pomiar psa ma ponad 3 minuty. Pozycje na
  /// bieżąco przychodzą same – co interwał rozgłaszania trackera.
  @visibleForTesting
  int? positionRequestDue(DateTime now) {
    final target = dogNode, me = myNode, opened = _openedAt;
    if (target == null || me == null || opened == null) return null;
    // Kanał Valkor podaje pozycję sam – zapytanie Meshtastic wymusza tylko nadawanie LoRa.
    if (valkorDelivering(now) && target == me) return null;
    final f = dog?.fix;
    final need = f == null ? now.difference(opened).inSeconds >= 3 : f.ageSec(now) >= requestThrottleSec;
    final last = diag.lastRequestAt;
    if (!need || (last != null && now.difference(last).inSeconds < requestThrottleSec)) return null;
    return target;
  }

  /// Odczyt wszystkich oczekujących wiadomości z urządzenia.
  Future<void> _drain() async {
    final id = deviceId;
    if (id == null) return;
    if (_draining) {
      _drainAgain = true;
      return;
    }
    _draining = true;
    try {
      do {
        _drainAgain = false;
        for (var i = 0; i < 200; i++) {
          final Uint8List bytes;
          try {
            bytes = await bleOp(() => UniversalBle.read(id, MeshBle.service, MeshBle.fromRadio));
            _readFails = 0;
          } catch (e) {
            _readFails++;
            rethrow;
          }
          diag.bleReads++;
          if (bytes.isEmpty) break;
          diag.packets++;
          diag.lastPacketAt = DateTime.now();
          try {
            handleEvents(decodeFromRadio(bytes));
          } on FormatException catch (e) {
            logError('Obroża GPS', e);
          }
        }
      } while (_drainAgain);
    } catch (e) {
      logError('Obroża GPS', e);
    } finally {
      _draining = false;
    }
  }

  /// Aktualizacja stanu na podstawie zdarzeń z urządzenia.
  @visibleForTesting
  void handleEvents(List<MeshEvent> events, {DateTime? now}) {
    if (events.isEmpty) return;
    final t = now ?? DateTime.now();
    for (final e in events) {
      switch (e) {
        case MeshMyInfo(:final myNode):
          this.myNode = myNode;
        case MeshNodeInfo():
          final n = nodes.putIfAbsent(e.node, () => CollarNode(e.node));
          n.longName = e.longName ?? n.longName;
          n.shortName = e.shortName ?? n.shortName;
          n.hwModel = e.hwModel ?? n.hwModel;
          n.battery = e.battery ?? n.battery;
          if (e.lastHeard != null) n.lastHeard = e.lastHeard;
          // Pozycja z bazy urządzenia bywa stara – nie trafia do trasy.
          if (e.position != null && n.position == null) n.position = e.position;
        case MeshPositionEvent():
          // Tracker z firmware Valkor: pozycje tego trackera bierzemy z kanału Valkor
          // (każdy pomiar GNSS), a kopie z modułu pozycji Meshtastic pomijamy – ale
          // tylko dopóki kanał Valkor dostarcza pakiety. Gdy zamilknie przy
          // działającym Bluetooth, pozycje Meshtastic są trybem awaryjnym
          // (oznaczone jako źródło „meshtastic”, osobne statystyki).
          final fromValkorTracker = !e.valkor && valkor != null && e.node == myNode;
          if (fromValkorTracker && valkorDelivering(t)) {
            valkor!.meshIgnored++;
            break;
          }
          final n = nodes.putIfAbsent(e.node, () => CollarNode(e.node));
          // Aktywność LoRa tylko z pakietów Meshtastic (kanał Valkor to Bluetooth).
          if (!e.valkor) _heard(n, t);
          n.lastPacketAt = t;
          final source = e.valkor ? FixSource.valkor : FixSource.meshtastic;
          if (fromValkorTracker) valkor!.meshFallback++;
          // RSSI/SNR tylko z pakietu radiowego (rx_rssi ≠ 0) – pakiet z własnego
          // trackera przez Bluetooth ma 0 i nie zmienia sygnału LoRa.
          if (e.rssi != null && e.rssi != 0) {
            n.rssi = e.rssi;
            n.snr = e.snr;
            n.radioAt = t;
          }
          diag.positions++;
          final isDog = e.node == dogNode;
          final reply = e.requestId != null && _requestIds.remove(e.requestId);
          if (reply) diag.requestReplies++;
          if (isDog) diag.addSeq(e.position.seq);
          if (isDog) diag.addRx(t);
          // Tuż po (ponownym) połączeniu tracker oddaje zaległą kolejkę pakietów.
          final opened = _openedAt;
          final afterConnect = opened != null && t.difference(opened).inSeconds.abs() <= backlogWindowSec;
          // Zegar: czas wysłania z trackera (zegar GPS) a chwila odbioru.
          if (isDog) diag.addClock(t, e.position.sentTime);
          var v = n.filter.check(e.position, t,
              packetId: e.packetId,
              afterConnect: afterConnect,
              clockOffsetSec: diag.clockOffsetSec,
              sessionStart: sessionStart,
              refUnconfirmed: !n.trust.stable,
              source: source);
          if (!v.accepted) {
            _log(e, t, v, reply, n);
            diag.reject(v.reject!);
            if (v.reject == FixReject.previousSession) diag.previousSession++;
            // Zaokrąglona pozycja: pokazujemy ostrzeżenie, ale nie traktujemy jej jako pomiaru.
            if (v.reject == FixReject.coarse) n.position = e.position;
            break;
          }
          var f = v.fix!;
          if (f.historical) {
            // Zaległy pomiar z tej sesji: do trasy i ostatniej znanej pozycji,
            // ale nie do pozycji na żywo, filtra Kalmana ani oceny wiarygodności.
            _log(e, t, v, reply, n);
            diag.historical++;
            diag.accepted++;
            n.lastHistorical = f;
            _rememberLast(e.node, f, t);
            _fixes.add(f);
            break;
          }
          // Stabilizacja: seria spójnych pomiarów; po skoku albo przerwie
          // filtr Kalmana zaczyna od nowa w nowym miejscu (bez wleczenia się
          // za starą, błędną pozycją).
          // Ciągłość GNSS przez przerwę w danych (Bluetooth): numer pomiaru trackera.
          final prevLive = n.fix;
          final continuous = gnssContinuous(prevLive, f, periodSec: valkor?.gnssIntervalSec);
          if (prevLive != null && f.fixAt.difference(prevLive.fixAt).inMilliseconds > 5000) {
            n.lastContinuity = continuous;
            if (continuous) {
              n.continuityConfirmed++;
            } else {
              n.continuityUnconfirmed++;
            }
          }
          if (n.reconnectCheckPending) {
            n.reconnectCheckPending = false;
            if (!continuous) n.trust.reset(tr('połączenie trackera'), f.fixAt);
          }
          final ev = n.trust.add(f.ll, f.fixAt,
              accuracyM: f.accuracyM, hdop: f.hdop, sats: f.sats, speedMs: f.speedMs, continuous: continuous);
          // Jakość GNSS (0.27.2): realistyczna niepewność, korekty, odzyskanie
          // sygnału, pozycja zatrzymana. Spójność serii (FixTrust) nie wystarcza.
          final q = n.qualityFor(f.source);
          n.quality = q;
          final vp = e.valkorPacket;
          final a = q.add(f.ll, f.fixAt,
              accuracyM: f.accuracyM,
              hdop: f.hdop,
              sats: f.sats,
              speedMs: f.speedMs,
              detail: f.source == FixSource.valkor ? valkor?.detailFor(f.fixId) : null,
              accFromHdop: vp?.accuracyEstimated ?? true,
              continuous: continuous);
          if (ev == TrustEvent.jump || ev == TrustEvent.start || a.correction) n.smooth.reset();
          // Trasa: pomiar spójny (FixTrust) i bez korekty. Odległość i alarmy
          // wymagają dodatkowo końca stabilizacji GNSS (unstableReason).
          f = f.withTrust(n.trust.stable && a.state != GnssState.suspect, a: a);
          v = FixVerdict.ok(f);
          n.smooth.update(f.ll, f.fixAt, accuracyM: f.uncertaintyM, speedMs: f.weak ? null : f.speedMs);
          if (isDog && f.timeIsFix) diag.addLag(f.lagSec);
          // Odstęp tylko między pomiarami z tego samego źródła: statystyki
          // Valkor 1 Hz i Meshtastic się nie mieszają.
          if (isDog && n.fix != null && n.fix!.source == f.source) {
            diag.addInterval(f.fixAt.difference(n.fix!.fixAt).inMilliseconds / 1000);
          }
          if (f.moved) {
            n.prevMoved = n.lastMoved;
            n.lastMoved = f;
          }
          n.fix = f;
          n.position = e.position;
          n.positionAt = t;
          diag.accepted++;
          if (!f.moved) diag.still++;
          _rememberLast(e.node, f, t);
          _fixes.add(f);
          _log(e, t, v, reply, n);
          if (isDog) fast.onLiveFix(f, t);
        case MeshBattery():
          final n = nodes.putIfAbsent(e.node, () => CollarNode(e.node));
          n.battery = e.level;
          _heard(n, t);
        case MeshConfigEvent():
          config.set(e.section, e.raw, t);
        case MeshConfigComplete():
          _checkApplied(t, e.id);
        case MeshRoutingEvent():
          // Błąd dostarczenia (np. limit nadawania radia) – do diagnostyki.
          if (e.error != 0) diag.lastError = tr('Błąd Meshtastic nr {0} (pakiet {1})', [e.error, e.requestId]);
        case MeshRebooted():
          break;
      }
    }
    notifyListeners();
  }

  /// Pakiet Meshtastic od urządzenia [n] (aktywność radiowa). Po ciszy dłuższej
  /// niż próg utraty LoRa zapisujemy chwilę odzyskania komunikacji.
  void _heard(CollarNode n, DateTime t) {
    final prev = n.lastHeard;
    if (n.num != myNode && prev != null && t.difference(prev).inMilliseconds / 1000 > loraSilentLimitSec) {
      n.loraRecoveredAt = t;
    }
    n.lastHeard = t;
  }

  /// Po odkryciu usług: subskrypcja kanału Valkor, jeśli tracker go ma.
  Future<void> _openValkor(String id, bool present) async {
    await _valkorSub?.cancel();
    _valkorSub = null;
    if (!present) {
      valkor = null;
      return;
    }
    // Ta sama sesja po ponownym połączeniu (liczniki zostają), nowa po zmianie urządzenia.
    final v = valkor ??= ValkorSession(DateTime.now());
    v.onDetected(DateTime.now(), mtu: diag.mtu);
    _valkorSub = UniversalBle.characteristicValueStream(id, ValkorBle.data).listen((b) => handleValkor(b));
    await _subscribeValkor(id);
  }

  Future<void> _subscribeValkor(String id) async {
    final v = valkor;
    if (v == null) return;
    try {
      await bleOp(() => UniversalBle.subscribeNotifications(id, ValkorBle.service, ValkorBle.data));
      v.onSubscribed(DateTime.now());
    } catch (e) {
      v.onSubscribeError(DateTime.now(), CollarDiagnostics.bleErrorText(e));
      diag.valkorSubscribeErrors++;
      diag.lastError = tr('Kanał Valkor: {0}', [CollarDiagnostics.bleErrorText(e)]);
      // 0.27.5: np. GATT INVALID HANDLE – telefon używa uchwytów z poprzedniego firmware.
      // Raz na połączenie: odświeżenie pamięci usług i ponowna subskrypcja.
      if (_gattRefreshedThisConn) return;
      final fresh = await _refreshServices(id, tr('błąd subskrypcji Valkor: {0}', [CollarDiagnostics.bleErrorText(e)]));
      if (fresh == null) return;
      if (!hasService(fresh, ValkorBle.service)) {
        _valkorUnavailable = true;
        valkorService = ValkorService.missing;
        diag.valkorService = valkorService.name;
        diag.addBleEvent(DateTime.now(), BleEvent.valkorMissing, tr('brak po odświeżeniu usług'));
        notifyListeners();
        return;
      }
      try {
        await bleOp(() => UniversalBle.subscribeNotifications(id, ValkorBle.service, ValkorBle.data));
        v.onSubscribed(DateTime.now());
      } catch (e2) {
        v.onSubscribeError(DateTime.now(), CollarDiagnostics.bleErrorText(e2));
        diag.valkorSubscribeErrors++;
      }
    }
  }

  @visibleForTesting
  void noteReadFailForTest() => _readFails++;

  /// Usługa Valkor przy bieżącym połączeniu.
  ValkorService valkorService = ValkorService.unknown;
  bool _gattRefreshedThisConn = false;

  /// Kanał Valkor niedostępny w tym połączeniu (usługa znikła po odświeżeniu) –
  /// bez wymuszonych ponownych połączeń, żeby nie zapętlić rozłączeń.
  bool _valkorUnavailable = false;

  /// Po tylu połączeniach z rzędu bez żadnego pakietu Valkor (subskrypcja nieudana)
  /// aplikacja przestaje wymuszać ponowne łączenie z powodu kanału Valkor.
  static const valkorMaxDeadConnects = 3;

  /// Czy wymuszone ponowne łączenie z powodu kanału Valkor jest jeszcze dozwolone.
  bool get valkorReconnectAllowed => !_valkorUnavailable && diag.valkorDeadConnects < valkorMaxDeadConnects;

  static bool hasService(List<BleService> services, String uuid) =>
      services.any((s) => s.uuid.toLowerCase() == uuid);

  /// Czy Software Revision z Device Information wskazuje firmware Valkor Track.
  static bool revIsValkor(String? rev) => rev != null && rev.contains('Valkor Track');

  Future<String?> _readSoftwareRev(String id) async {
    try {
      final b = await bleOp(() => UniversalBle.read(id, DisBle.service, DisBle.softwareRev), retries: 0);
      final s = utf8.decode(b, allowMalformed: true).replaceAll('\u0000', '').trim();
      return s.isEmpty ? null : s;
    } catch (_) {
      return null;
    }
  }

  /// Odświeżenie pamięci usług GATT w telefonie (Android, raz na połączenie).
  Future<List<BleService>?> _refreshServices(String id, String why) async {
    if (defaultTargetPlatform != TargetPlatform.android || _gattRefreshedThisConn) return null;
    _gattRefreshedThisConn = true;
    diag.gattRefreshes++;
    diag.addBleEvent(DateTime.now(), BleEvent.gattRefresh, why);
    try {
      return await UniversalBle.discoverServices(id,
          platformConfig: DiscoverServicesPlatformConfig(android: AndroidDiscoverServicesOptions(clearGattCache: true)));
    } catch (e) {
      diag.lastError = tr('Odświeżenie usług: {0}', [CollarDiagnostics.bleErrorText(e)]);
      return null;
    }
  }

  /// Czy ponowić inicjalizację kanału Valkor teraz (powód) – kanał wykryty,
  /// Bluetooth działa, ale pakiety nie przychodzą (brak pierwszego pakietu po
  /// subskrypcji albo cisza dłuższa niż próg dla trybu). Ponowienia co
  /// 10 / 20 / 40 s, najwyżej [valkorMaxReinit] na połączenie.
  @visibleForTesting
  String? valkorReinitDue(DateTime now) {
    final v = valkor;
    if (v == null || state != CollarState.connected || _expectReboot || _reiniting) return null;
    if (v.reinitThisConnection >= valkorMaxReinit) return null;
    final last = v.lastReinitAt;
    if (last != null && now.difference(last).inSeconds < 10 * (1 << v.reinitThisConnection)) return null;
    final since = v.subscribedAt ?? v.detectedThisConnectionAt;
    if (since == null) return null;
    final rx = v.lastRxThisConnection;
    if (rx == null) {
      if (now.difference(since).inMilliseconds / 1000 >= valkorFirstPacketSec) {
        return v.subscribedAt == null ? tr('subskrypcja nieudana') : tr('brak pierwszego pakietu po subskrypcji');
      }
      return null;
    }
    final silent = now.difference(rx).inMilliseconds / 1000;
    if (silent >= valkorLimits.channelSilentSec + 3) return tr('brak pakietów od {0} s', [silent.round()]);
    return null;
  }

  bool _reiniting = false;

  /// Strażnik transmisji: co zrobić teraz z połączeniem (patrz [LinkRecovery.decide]).
  @visibleForTesting
  RecoveryAction recoveryActionDue(DateTime now) {
    if (state != CollarState.connected || _expectReboot || _reiniting || _opening) return RecoveryAction.none;
    final v0 = valkor;
    // 0.27.5: kanał Valkor niedostępny albo martwy w kolejnych połączeniach – bez pętli
    // ponownych połączeń (Meshtastic działa dalej, odczyty kolejki pilnują łącza).
    final v = (v0 != null && v0.lastRxThisConnection == null && !valkorReconnectAllowed) ? null : v0;
    final since = v == null ? null : (v.lastRxThisConnection ?? v.subscribedAt ?? v.detectedThisConnectionAt);
    final silentSec = valkorLimits.channelSilentSec;
    if (v != null && since != null && now.difference(since).inMilliseconds / 1000 >= silentSec + 1) {
      // Bluetooth połączony bez transmisji – początek przerwy w pozycjach.
      recovery.onLost(v.lastRxThisConnection ?? now, tr('Bluetooth połączony bez transmisji'));
    }
    return LinkRecovery.decide(
      now: now,
      valkor: v != null,
      since: since,
      silentSec: silentSec,
      subscribeFailed: v != null && v.subscribedAt == null && v.subscribeError != null,
      resubscribedAt: v?.lastReinitAt,
      resubscribes: v?.reinitThisConnection ?? 0,
      readFails: _readFails,
    );
  }

  /// Kontrolowane ponowienie inicjalizacji kanału Valkor: MTU (gdy za małe),
  /// ponowna subskrypcja powiadomień, GetInfo i tryb.
  Future<void> _reinitValkor(String why) async {
    final v = valkor, id = deviceId;
    if (v == null || id == null || _reiniting) return;
    _reiniting = true;
    v.onReinit(DateTime.now(), why);
    diag.addBleEvent(DateTime.now(), BleEvent.valkorReinit, why);
    notifyListeners();
    try {
      final m = diag.mtu;
      if (defaultTargetPlatform == TargetPlatform.android && m != null && m < ValkorBle.minMtu) await _negotiateMtu(id);
      try {
        await bleOp(() => UniversalBle.unsubscribe(id, ValkorBle.service, ValkorBle.data), retries: 0);
      } catch (_) {}
      await _subscribeValkor(id);
      // Po przerwie w transmisji tracker mógł zapisać pozycje w historii.
      await _startValkor(sync: true);
    } finally {
      _reiniting = false;
      notifyListeners();
    }
  }

  /// Po połączeniu: odczyt informacji, tryb z aplikacji i pobranie historii z trackera.
  Future<void> _startValkor({bool sync = true}) async {
    if (valkor == null || _valkorUnavailable) return;
    try {
      await _writeValkor(valkorCommand(ValkorCmd.getInfo, token: 1));
      await _writeValkor(valkorCommand(ValkorCmd.setMode, token: 2, arg: valkorModeFor(mode).code));
      final v = valkor!;
      // 0.27.4: przy ponownym połączeniu możliwości trackera są już znane – tryb
      // szczegółów (i jawnego potwierdzania historii) włączamy PRZED prośbą o historię.
      if (v.supportsDetail && !v.detailRequested) {
        v.detailRequested = true;
        await _writeValkor(valkorCommand(ValkorCmd.setDetail, token: 4, arg: _detailArg(v)));
      }
      if (sync) {
        v.onHistoryRequested(DateTime.now());
        await _writeValkor(valkorCommand(ValkorCmd.syncHistory, token: _nextToken()));
      }
    } catch (e) {
      diag.lastError = tr('Kanał Valkor: {0}', [CollarDiagnostics.bleErrorText(e)]);
    }
  }

  int _token = 10;

  /// Token komendy (protokół 1.3 odsyła go w Ack): 10–250, nigdy 0–9 (stałe tokeny startu).
  int _nextToken() {
    _token = _token >= 250 ? 10 : _token + 1;
    return _token;
  }

  /// SET_DETAIL: bit0 szczegóły, bit1 jawne potwierdzanie historii (protokół 1.3).
  static int _detailArg(ValkorSession v) => v.supportsHistoryAck ? 3 : 1;

  /// Ponowienie prośby o historię i potwierdzenia odebranej historii (co 1 s z [_tickPoll]).
  void _historyHousekeeping(DateTime now) {
    final v = valkor;
    if (v == null) return;
    if (v.historyRetryDue(now)) {
      v.onHistoryRetry(now);
      diag.addBleEvent(now, BleEvent.valkorReinit, tr('ponowienie prośby o historię'));
      unawaited(_writeValkor(valkorCommand(ValkorCmd.syncHistory, token: _nextToken())).catchError((Object _) {}));
    } else if (v.historyGiveUpDue(now)) {
      v.onHistoryGiveUp(now);
      recovery.onHistoryDone(now);
      notifyListeners();
    }
    _sendHistoryAck();
  }

  void _sendHistoryAck() {
    final v = valkor;
    if (v == null) return;
    final n = v.historyAckDue();
    if (n <= 0) return;
    final k = n > 0xFFFF ? 0xFFFF : n;
    v.onHistoryAckSent(k);
    unawaited(_writeValkor(valkorCommand(ValkorCmd.historyAck, token: _nextToken(), arg16: k)).catchError((Object _) {
      v.historyUnacked += k; // nie dotarło – potwierdzimy przy następnej okazji
    }));
  }

  /// Restart / włączenie odbiornika GNSS w trackerze (panel deweloperski,
  /// protokół 1.3). [what]: 1 restart, 2 restart z RESET, 3 włącz.
  /// Zwraca null po wysłaniu albo opis, dlaczego nie można.
  Future<String?> gnssControl(int what) async {
    final v = valkor;
    if (v == null || state != CollarState.connected) return tr('Najpierw połącz tracker Valkor.');
    if (!v.supportsGnssHealth) return tr('Ten firmware nie ma restartu GNSS (wymagany Valkor Track 0.1.3).');
    try {
      v.lastGnssControlAt = DateTime.now();
      await _writeValkor(valkorCommand(ValkorCmd.gnssControl, token: _nextToken(), arg: what));
      return null;
    } catch (e) {
      return CollarDiagnostics.bleErrorText(e);
    }
  }

  /// Dlaczego tracker nie podaje pozycji – przyczyna po stronie odbiornika GNSS
  /// (null = brak znanego problemu). Firmware 0.1.3: pakiet GnssHealth;
  /// starsze: ustawienie `gps_mode` z konfiguracji Meshtastic i liczniki NMEA.
  String? gnssProblem(DateTime now) {
    final v = valkor;
    final g = v?.gnssHealth;
    if (g != null && g.state.receiverFault) return ValkorSession.gnssHealthText(g.state);
    if (g != null && g.state == ValkorGnssHealth.recovering) return ValkorSession.gnssHealthText(g.state);
    if (g == null && config.known && config.gpsMode == 0) {
      return tr('GPS wyłączony w ustawieniach trackera (np. 3 kliknięcia przycisku)');
    }
    final p = v?.perf, d = v?.diag;
    if (g == null && p != null && d != null && p.nmeaOk == 0 && p.nmeaBad == 0 && d.uptimeS >= 60) {
      return tr('Brak danych z odbiornika GPS (0 zdań NMEA) – sprawdź, czy GPS nie jest wyłączony (3 kliknięcia przycisku)');
    }
    return null;
  }

  Future<void> _writeValkor(Uint8List data) async {
    final w = valkorWriteOverride;
    final id = deviceId;
    if (w == null && id == null) return;
    await bleOp(() => w != null ? w(data) : UniversalBle.write(id!, ValkorBle.service, ValkorBle.command, data), retries: 2);
  }

  /// Pakiet z kanału Valkor (powiadomienie Bluetooth).
  @visibleForTesting
  void handleValkor(List<int> raw, {DateTime? now}) {
    final t = now ?? DateTime.now();
    final v = valkor ??= ValkorSession(t);
    final pkt = decodeValkor(raw);
    if (pkt == null) {
      v.stats.badFrames++;
      notifyListeners();
      return;
    }
    final h = switch (pkt) {
      ValkorPosition p => p.h,
      ValkorStatus s => s.h,
      ValkorInfo i => i.h,
      ValkorDiag d => d.h,
      ValkorAck a => a.h,
      ValkorPerf p => p.h,
      ValkorBuildInfo b => b.h,
      ValkorFixDetail d => d.h,
      ValkorGnssStats g => g.h,
      ValkorTrackerLink l => l.h,
      ValkorGnssHealthPacket g => g.h,
      ValkorHistorySync s => s.h,
      ValkorUnknown u => u.h,
      _ => null,
    };
    if (h == null || !v.stats.seq(h.seq)) {
      notifyListeners();
      return;
    }
    v.onPacket(t);
    diag.valkorDeadConnects = 0;
    v.firmware = h.firmware;
    v.deviceMode = ValkorMode.fromCode(h.mode) ?? v.deviceMode;
    v.insecure = h.insecure;
    v.lastSeq = h.seq;
    diag.packets++;
    diag.lastPacketAt = t;
    final node = myNode ?? h.deviceId;
    // Pakiet przez Bluetooth: odświeża „ostatni pakiet”, ale nie aktywność LoRa.
    nodes.putIfAbsent(node, () => CollarNode(node)).lastPacketAt = t;
    switch (pkt) {
      case ValkorPosition p when !p.h.historical:
        v.stats.liveRx(t);
        v.noteLive(p.fixTime);
        recovery.onLivePosition(t);
        v.lastPosition = p;
        v.lastPositionAt = t;
        v.battery.add(t, p.batteryPct, p.batteryMv);
        if (p.batteryPct != null) nodes[node]!.battery = v.battery.pct ?? p.batteryPct;
        if (p.batteryMv != null) v.batteryMv = p.batteryMv;
        handleEvents([MeshPositionEvent(node, valkorToMesh(p), valkor: true, valkorPacket: p)], now: t);
        return; // handleEvents powiadamia słuchaczy
      case ValkorPosition p:
        v.stats.historical++;
        _valkorHistorical(node, p, t);
      case ValkorStatus s:
        v.status = s;
        v.statusAt = t;
        v.stats.status++;
        // Brak fixu w trackerze: jakość „brak sygnału / wyszukiwanie” – osobno od Bluetooth.
        if (s.gnss == ValkorGnss.searching || s.gnss == ValkorGnss.lost) {
          nodes[node]!.qValkor.noFix(everHadFix: s.lastFixAgeMs != null);
        }
        v.battery.add(t, s.batteryPct, s.batteryMv);
        if (s.batteryPct != null) nodes[node]!.battery = v.battery.pct ?? s.batteryPct;
        if (s.batteryMv != null) v.batteryMv = s.batteryMv;
      case ValkorInfo i:
        v.info = i;
        // Firmware 0.1.2+: prośba o surowe dane odbiornika (raz na połączenie).
        // Firmware 0.1.1 nie ma tej możliwości – nic nie wysyłamy.
        if (v.supportsDetail && !v.detailRequested) {
          v.detailRequested = true;
          unawaited(_writeValkor(valkorCommand(ValkorCmd.setDetail, token: 4, arg: _detailArg(v))).catchError((Object err) {
            v.detailRequested = false;
            diag.lastError = tr('Kanał Valkor: {0}', [CollarDiagnostics.bleErrorText(err)]);
          }));
        }
      case ValkorFixDetail d:
        v.addDetail(d);
        diag.attachDetail(d);
      case ValkorGnssStats g:
        v.gnssStats = g;
      case ValkorTrackerLink l:
        v.onTrackerLink(l);
      case ValkorGnssHealthPacket g:
        v.gnssHealth = g;
        v.gnssHealthAt = t;
        if (g.state.receiverFault || g.state == ValkorGnssHealth.recovering) {
          nodes[node]!.qValkor.noFix(everHadFix: g.ttffBootMs != null || g.ttffLastMs != null);
        }
      case ValkorHistorySync s:
        final was = v.historySync;
        v.onHistorySyncPacket(s, t);
        if (was != HistorySync.done && v.historySync == HistorySync.done) recovery.onHistoryDone(t);
        if (s.state == ValkorHistorySync.waitingAck) _sendHistoryAck();
      case ValkorDiag d:
        v.onDiag(d);
      case ValkorPerf p:
        v.perf = p;
      case ValkorBuildInfo b:
        v.buildInfo = b;
      case ValkorAck a:
        v.lastAck = a;
        if (a.command == ValkorCmd.syncHistory) v.onHistoryAck(a.value, t);
        if (a.command == ValkorCmd.setDetail && a.ok) v.historyExplicitAck = (a.value & 2) != 0;
        if (a.command == ValkorCmd.gnssControl) v.lastGnssControlAck = a;
    }
    notifyListeners();
  }

  /// Pomiar zapisany w trackerze, gdy telefon był poza zasięgiem. Nigdy nie
  /// jest pozycją na żywo, nie zmienia bieżącej pozycji, prędkości ani
  /// znacznika na mapie i nie uruchamia alarmów. Po sprawdzeniu (prawidłowy
  /// fix, czas GNSS, satelity, HDOP, dokładność) i usunięciu duplikatów trafia
  /// do trasy aktywnego treningu – w swoje miejsce w czasie (TrackRecorder).
  void _valkorHistorical(int node, ValkorPosition p, DateTime t) {
    final at = p.fixTime;
    final v = valkor!;
    if (at != null) v.historyCoverage.onHistorical(at);
    final reason = historyRejectReason(p);
    final n = nodes.putIfAbsent(node, () => CollarNode(node));
    final e = MeshPositionEvent(node, valkorToMesh(p), valkor: true, valkorPacket: p);
    v.onHistoryPacket(t);
    if (reason != null || at == null) {
      v.historyRejected++;
      v.noteHistoryReject((reason ?? FixReject.invalid).name);
      diag.reject(reason ?? FixReject.invalid);
      _log(e, t, FixVerdict.no(reason ?? FixReject.invalid), false, n, source: FixSource.valkorHistory);
      return;
    }
    // Poprzednia sesja: pomiar starszy niż [historyBeforeSessionSec] przed
    // startem aplikacji (np. sprzed 5 godzin). Do 0.27.2 limit wynosił 120 s,
    // więc po ponownym uruchomieniu aplikacji odrzucana była prawie cała
    // historia z czasu, gdy aplikacja nie działała (test 27.11: 140 z 201).
    final ss = sessionStart;
    if (ss != null && at.isBefore(ss.subtract(const Duration(seconds: historyBeforeSessionSec)))) {
      diag.previousSession++;
      v.historyRejected++;
      v.noteHistoryReject('poprzednia_sesja');
      _log(e, t, const FixVerdict.no(FixReject.previousSession), false, n, source: FixSource.valkorHistory);
      return;
    }
    // Ten sam pomiar dotarł już na żywo (firmware 0.1.2 ponawia pozycje
    // wysłane tuż przed zerwaniem połączenia) – nie dublujemy go w trasie.
    if (v.liveSeen.contains(at.millisecondsSinceEpoch)) {
      v.historyDuplicates++;
      v.noteHistoryReject('juz_odebrany_na_zywo');
      _log(e, t, const FixVerdict.no(FixReject.duplicate), false, n, source: FixSource.valkorHistory);
      return;
    }
    if (!v.historySeen.add(at.millisecondsSinceEpoch)) {
      v.historyDuplicates++;
      v.noteHistoryReject('duplikat_historii');
      _log(e, t, const FixVerdict.no(FixReject.duplicate), false, n, source: FixSource.valkorHistory);
      return;
    }
    final local = at.toLocal();
    final f = CollarFix(node, p.lat, p.lng, local,
        receivedAt: t,
        speedMs: p.speedMs,
        accuracyM: p.accuracyM ?? (p.hdop > 0 ? p.hdop * 3 : null),
        sats: p.sats,
        courseDeg: p.courseDeg,
        hdop: p.hdop > 0 ? p.hdop : null,
        historical: true,
        rawFixAt: at,
        source: FixSource.valkorHistory,
        fixId: p.fixId,
        trackerStill: p.stationary);
    _log(e, t, FixVerdict.ok(f), false, n, source: FixSource.valkorHistory);
    diag.historical++;
    diag.accepted++;
    v.historyRecovered++;
    final live = n.fix?.fixAt;
    if (live != null && !local.isAfter(live)) v.historyBeforeLive++;
    n.lastHistorical = f;
    _rememberLast(node, f, t);
    _fixes.add(f);
  }

  /// Powód odrzucenia pomiaru historycznego (null = poprawny).
  static FixReject? historyRejectReason(ValkorPosition p) {
    if (!p.fixValid || p.fixQuality == 0) return FixReject.invalid;
    if (p.fixTime == null) return FixReject.invalid;
    if (p.sats > 0 && p.sats < FixFilter.minSats) return FixReject.weak;
    if (p.hdop > 5) return FixReject.weak;
    final a = p.accuracyM;
    if (a != null && a > FixFilter.maxAccuracyM) return FixReject.weak;
    if (p.lat.abs() > 90 || p.lng.abs() > 180 || (p.lat == 0 && p.lng == 0)) return FixReject.invalid;
    return null;
  }

  void _log(MeshPositionEvent e, DateTime t, FixVerdict v, bool reply, CollarNode n, {FixSource? source}) {
    final p = e.position;
    final f = v.fix;
    final vp = e.valkorPacket;
    final src = source ?? f?.source ?? (e.valkor ? FixSource.valkor : FixSource.meshtastic);
    final vs = valkor;
    final at = f?.fixAt ?? (p.timeIsFix ? p.time : null);
    final h = at == null ? null : HandlerTrack.instance.at(at);
    final dd = f == null
        ? null
        : DogDistance.of(f, HandlerTrack.instance, now: t, dogFiltered: n.smooth.position, dogFilteredAccM: n.smooth.accuracyM);
    final phone = HandlerTrack.instance.last;
    final isLiveAccepted = f != null && !f.historical && identical(n.fix, f);
    final a = isLiveAccepted ? n.assessment : null;
    final dogId = isLiveAccepted && e.node == dogNode ? CollarLink.activeDog() : null;
    final dv = dogId == null ? null : DistanceView.of(this, dogId, now: t);
    final pl = PhoneLocation.instance;
    final phoneSrc = pl.last == null ? null : (pl.last!.isMocked ? 'symulowana' : 'fused_android');
    final phoneTrusted = pl.last == null ? null : pl.trust.stable;
    // 0.29.0: odstęp odbioru od poprzedniej pozycji na żywo i jego klasa wg rytmu źródła.
    double? rxGap;
    Cadence? cad;
    if (isLiveAccepted) {
      final prev = n.lastLiveRxAt;
      rxGap = prev == null ? null : t.difference(prev).inMilliseconds / 1000;
      n.lastLiveRxAt = t;
      if (e.node == dogNode) {
        if (rxGap != null) diag.addLiveRx(rxGap);
        cad = cadenceFor(source: src);
      }
    }
    diag.addLog(FixLogEntry(
      receivedAt: t,
      node: e.node,
      packetId: e.packetId,
      phoneAgeSec: phone == null ? null : t.difference(phone.at).inMilliseconds / 1000,
      compareDtSec: dd?.compareDtSec,
      filteredDistanceM: dd?.matchedM,
      uncertaintyM: dd?.matchedUncertaintyM,
      fixAt: p.timeIsFix ? p.time : null,
      sentAt: p.sentTime,
      lat: p.lat,
      lng: p.lng,
      accuracyM: p.accuracyM,
      hdop: p.hdop,
      speedMs: p.speedMs,
      courseDeg: p.courseDeg,
      sats: p.sats,
      seq: p.seq,
      loraRssi: e.rssi == 0 ? null : e.rssi,
      snr: e.rssi == null || e.rssi == 0 ? null : e.snr,
      bleRssi: diag.bleRssi,
      phoneAccuracyM: h?.accuracyM,
      distanceM: h == null ? null : const Distance(roundResult: false)(h.ll, LatLng(p.lat, p.lng)),
      reply: reply,
      verdict: f == null ? v.reject!.name : (f.moved ? 'ok' : 'postoj'),
      // 0.27.6: odrzucony wpis historii też jest historyczny (do 0.27.5 false –
      // stąd „0 duplikatów” w podsumowaniu testu przy 74 w sesji).
      historical: f?.historical ?? (src == FixSource.valkorHistory),
      trusted: f?.trusted,
      clockOffsetSec: diag.clockOffsetSec,
      noDistanceReason: f == null || dd?.matchedM != null ? null : DogDistance.whyNot(f, HandlerTrack.instance, now: t),
      source: src.csv,
      valkorSeq: vp?.h.seq,
      fixId: p.fixId,
      gnssUtc: vp?.fixTime ?? (p.timeIsFix ? p.time?.toUtc() : null),
      timeSource: f == null ? null : (f.timeIsFix ? 'gnss' : 'odbior'),
      correctedAgeSec: f == null ? null : t.difference(f.fixAt).inMilliseconds / 1000,
      gnssToBleMs: vp?.ageMs,
      rxGapSec: e.valkor && !(vp?.h.historical ?? false) ? vs?.stats.lastLiveIntervalSec : null,
      mtu: diag.mtu,
      // RSSI Bluetooth zmierzone przez tracker połączony z telefonem – tylko
      // dla jego własnych pozycji (w trybie LoRa to nie jest sygnał obroży psa).
      trackerRssi: e.node != myNode || vs?.diag?.rssi == 0 ? null : vs?.diag?.rssi,
      batteryPct: vp?.batteryPct ?? n.battery,
      batteryMv: vp?.batteryMv,
      fixQuality: p.fixQuality,
      stationaryFlag: vp?.stationary,
      appState: AppState.instance.csv,
      filteredLat: f == null ? null : n.smooth.position?.latitude,
      filteredLng: f == null ? null : n.smooth.position?.longitude,
      phoneRawLat: phone?.lat,
      phoneRawLng: phone?.lng,
      phoneUsedLat: h?.best.latitude,
      phoneUsedLng: h?.best.longitude,
      phoneFixAt: phone?.at,
      phoneSource: phoneSrc,
      phoneTrusted: phoneTrusted,
      dogSigmaM: dd?.dogSigmaM ?? f?.uncertaintyM,
      phoneSigmaM: dd?.phoneSigmaM,
      sigmaSource: a?.sigmaSource,
      gnssState: f?.gnssState?.csv,
      gnssChange: a?.changeReason,
      correction: a?.correction,
      frozen: a?.frozen,
      recovering: a?.recovering,
      sameRun: a?.sameRun,
      jumpM: a?.jumpM,
      gapSec: a?.gapSec,
      bleConflict: dv?.bleConflict,
      shownState: dv?.csv,
      shownText: dv?.text,
      suspectSource: f == null ? null : _suspect(f, dv, phoneTrusted, h),
      detail: vp == null ? null : vs?.details[vp.fixId],
      positionPath: _pathOf(e.node, src).csv,
      receiverBatteryPct: e.node != myNode && myNode != null ? nodes[myNode]?.battery : null,
      expectedIntervalSec: cad?.expectedSec,
      rxIntervalSec: rxGap,
      intervalClass: rxGap == null || cad == null ? null : cad.classify(rxGap).csv,
    ));
  }

  PositionPath _pathOf(int node, FixSource src) {
    if (node != myNode) return PositionPath.lora;
    return src == FixSource.meshtastic ? PositionPath.meshBluetooth : PositionPath.valkorBluetooth;
  }

  /// Które urządzenie najpewniej odpowiada za błąd odległości (heurystyka do CSV).
  static String _suspect(CollarFix f, DistanceView? dv, bool? phoneTrusted, HandlerFix? h) {
    final dogBad = f.gnssState != null && f.gnssState != GnssState.reliable || f.correction;
    final phoneBad = phoneTrusted == false ||
        (h?.accuracyM ?? 0) > PhoneLocation.weakAccuracyM ||
        (h?.gapSec ?? 0) > 2;
    if (dogBad && phoneBad) return 'oba';
    if (dogBad) return 'tracker';
    if (phoneBad) return 'telefon';
    if (dv?.bleConflict ?? false) return 'nieznane';
    return '';
  }

  /// Odległość psa od przewodnika z dopasowaniem czasu i niepewnością.
  DogDistance? distanceTo(String dogId, {DateTime? now}) {
    final n = nodeOf(dogId);
    return DogDistance.of(n?.fix, HandlerTrack.instance,
        now: now ?? DateTime.now(), dogFiltered: n?.smooth.position, dogFilteredAccM: n?.smooth.accuracyM);
  }

  /// Bieżąca prędkość psa (m/s) – tylko z pomiaru na żywo, nie starszego
  /// niż 2 × rzeczywisty odstęp pomiarów (min. 15 s). Postój = 0. Starej
  /// prędkości nie pokazujemy jako bieżącej (null = „–”).
  double? currentSpeedMs(String dogId, {DateTime? now}) {
    final t = now ?? DateTime.now();
    if (status(now: t, dogId: dogId) != DogLink.live) return null;
    final n = nodeOf(dogId);
    final f = n?.fix;
    if (f == null) return null;
    final m = diag.medianInterval;
    // Kanał Valkor: prędkość tylko z pomiaru aktualnego wg trybu (SPORT: do 3 s).
    final limit = valkor?.confirmed == true && f.source != FixSource.meshtastic ? valkorLimits.liveSec : math.max(15.0, (m ?? 7.5) * 2);
    if (f.ageSec(t) > limit) return null;
    return n!.speedMs;
  }

  /// Tracker na psie wysyła pozycję zaokrągloną przez ustawienia kanału.
  bool get dogCoarse => dog?.position?.coarse ?? false;

  /// Pies z co najmniej jednym przyjętym pomiarem (może być nieaktualny – patrz [status]).
  CollarNode? get dogWithFix {
    final d = dog;
    return d?.fix == null ? null : d;
  }

  /// Po ilu sekundach pomiar przestaje być „na żywo”. Kanał Valkor: próg
  /// trybu trackera (SPORT 3 s, WALK 8 s, ECO 35 s). Zwykły Meshtastic:
  /// 3 × rzeczywisty odstęp między pomiarami, co najmniej 45 s.
  double get liveLimitSec => valkor?.confirmed == true ? valkorLimits.liveSec : meshLiveLimitSec;

  double get meshLiveLimitSec {
    final m = diag.medianInterval;
    if (m != null && m < FreshnessLimits.fastMeshMaxSec) return FreshnessLimits.fastMesh(m).liveSec;
    return m == null ? 45 : (m * 3).clamp(45, 600).toDouble();
  }

  /// Progi aktualności dla pomiaru [f]: Valkor – wg trybu trackera,
  /// Meshtastic (także tryb awaryjny) – wg rzeczywistego odstępu. 0.29.0:
  /// szybka LoRa (pozycja co kilka s) ma progi jak tryb trackera – pozycja
  /// sprzed 40 s nie jest już „na żywo”.
  FreshnessLimits limitsFor(CollarFix f) {
    if (f.source == FixSource.meshtastic || valkor?.confirmed != true) {
      final m = diag.medianInterval;
      if (m != null && m < FreshnessLimits.fastMeshMaxSec) return FreshnessLimits.fastMesh(m);
      return FreshnessLimits.mesh(meshLiveLimitSec);
    }
    return valkorLimits;
  }

  /// Ocena wieku pozycji psa (null = brak pomiaru na żywo).
  Freshness? freshness({DateTime? now, String? dogId}) {
    final f = (dogId == null ? dog : nodeOf(dogId))?.fix;
    if (f == null || f.historical) return null;
    return limitsFor(f).classify(f.ageSec(now ?? DateTime.now()));
  }

  /// Stan łączności z psem: osobno Bluetooth, kanał Valkor, LoRa, GNSS trackera
  /// i wiek pozycji (aktualna / opóźniona / nieaktualna / brak danych).
  DogLink status({DateTime? now, String? dogId}) {
    final t = now ?? DateTime.now();
    if (deviceId == null) return DogLink.none;
    final other = dogId != null && dogId != activeDog();
    final nodeNum = other ? viewNode(dogId) : dogNode;
    // Inny pies bez przypisanego trackera – nie ma czego śledzić.
    if (other && nodeNum == null) return DogLink.none;
    final d = nodeNum == null ? null : nodes[nodeNum];
    final direct = nodeNum != null && nodeNum == myNode;
    switch (state) {
      case CollarState.off:
        return DogLink.bluetoothOff;
      case CollarState.connecting:
      case CollarState.lost:
        return DogLink.connecting;
      case CollarState.connected:
        break;
    }
    final f = d?.fix;
    // Pomiar zaległy (historyczny) nigdy nie jest „na żywo”.
    final fr = f == null || f.historical ? null : limitsFor(f).classify(f.ageSec(t));
    if (fr == Freshness.live) return DogLink.live;
    if (fr == Freshness.delayed) return DogLink.delayed;
    final v = valkor;
    if (direct && v != null) {
      // Kanał Valkor wykryty, a pakiety nie przychodzą (przy działającym Bluetooth).
      if (!valkorDelivering(t)) {
        final since = v.lastRxThisConnection ?? v.subscribedAt ?? v.detectedThisConnectionAt;
        final silent = since == null ? 0.0 : t.difference(since).inMilliseconds / 1000;
        if (v.lastRxThisConnection != null || silent >= valkorFirstPacketSec) return DogLink.valkorSilent;
      }
      // Tracker sam zgłasza, że nie ma fixu GNSS (Status nowszy niż ostatni pomiar).
      final s = v.status, sAt = v.statusAt;
      if (s != null && sAt != null && (s.gnss == ValkorGnss.searching || s.gnss == ValkorGnss.lost) &&
          (f == null || sAt.isAfter(f.receivedAt))) {
        return DogLink.gnssLost;
      }
    }
    final heardAge = d?.lastHeard == null ? null : t.difference(d!.lastHeard!).inSeconds;
    final loraSilent = !direct && (heardAge == null || heardAge > loraSilentLimitSec);
    if (f == null) return loraSilent ? DogLink.loraSilent : DogLink.waitingGps;
    if (loraSilent) return DogLink.loraSilent;
    return fr == Freshness.noData ? DogLink.noData : DogLink.stale;
  }

  /// Wskaźniki łączności – osobno: Bluetooth, kanał Valkor, GNSS trackera,
  /// GPS telefonu i LoRa. Pakiety z kanału Valkor nie świadczą o LoRa.
  List<ConnIndicator> indicators({DateTime? now, PhoneGpsSnapshot? phone}) {
    final t = now ?? DateTime.now();
    String s1(double v) => v.toStringAsFixed(1).replaceAll('.', ',');
    final bt = switch (state) {
      // Połączenie fizyczne osobno od transmisji Valkor (0.27.3).
      CollarState.connected when valkor != null && !valkorDelivering(t) =>
        ConnIndicator(tr('Bluetooth'), IndicatorLevel.warn, tr('połączony bez transmisji')),
      CollarState.connected => ConnIndicator(tr('Bluetooth'), IndicatorLevel.ok, tr('połączony')),
      CollarState.connecting => ConnIndicator(tr('Bluetooth'), IndicatorLevel.warn, tr('łączenie…')),
      CollarState.lost when recovery.adapterOff =>
        ConnIndicator(tr('Bluetooth'), IndicatorLevel.bad, tr('wyłączony w telefonie')),
      CollarState.lost => ConnIndicator(tr('Bluetooth'), IndicatorLevel.bad, tr('odzyskiwanie połączenia…')),
      CollarState.off => ConnIndicator(tr('Bluetooth'), paired ? IndicatorLevel.bad : IndicatorLevel.na, paired ? tr('rozłączony') : tr('brak trackera')),
    };
    final v = valkor;
    ConnIndicator valkorInd() {
      final name = tr('Valkor BLE');
      // 0.27.5: firmware Valkor (Device Information), a usługi Valkor brak – tracker niezgodny.
      if (state == CollarState.connected && (valkorService == ValkorService.missing || _valkorUnavailable)) {
        return ConnIndicator(name, IndicatorLevel.bad, tr('brak usługi Valkor mimo firmware Valkor – tracker niezgodny'));
      }
      if (v == null) return ConnIndicator(name, IndicatorLevel.na, tr('brak usługi Valkor (zwykły Meshtastic)'));
      if (state != CollarState.connected) return ConnIndicator(name, IndicatorLevel.bad, tr('Bluetooth rozłączony'));
      if (v.lastRxThisConnection == null && !valkorReconnectAllowed) {
        return ConnIndicator(name, IndicatorLevel.bad,
            tr('kanał Valkor nie działa w {0} kolejnych połączeniach – wstrzymano ponowne łączenie', [diag.valkorDeadConnects]));
      }
      final m = diag.mtu;
      if (m != null && m < ValkorBle.minMtu) {
        return ConnIndicator(name, IndicatorLevel.bad, tr('za małe MTU: {0} (wymagane {1})', [m, ValkorBle.minMtu]));
      }
      switch (v.channel(t, delivering: valkorDelivering(t))) {
        case ValkorChannel.detected:
          return ConnIndicator(name, IndicatorLevel.warn,
              v.subscribeError == null ? tr('usługa wykryta') : tr('błąd subskrypcji: {0}', [v.subscribeError!]));
        case ValkorChannel.subscribed:
          return ConnIndicator(name, IndicatorLevel.warn, tr('subskrypcja – czekam na pierwszy pakiet'));
        case ValkorChannel.silent:
          final rx = v.lastRxThisConnection;
          return ConnIndicator(name, IndicatorLevel.bad,
              rx == null ? tr('brak pakietów po subskrypcji') : tr('brak nowych pakietów od {0} s', [t.difference(rx).inSeconds]));
        case ValkorChannel.confirmed:
          return ConnIndicator(name, IndicatorLevel.warn, tr('protokół potwierdzony – brak pozycji'));
        case ValkorChannel.receiving:
          final med = v.stats.medianLiveInterval;
          final base = med == null ? tr('odbiór pozycji') : tr('odbiór pozycji co ~{0} s', [s1(med)]);
          // Synchronizacja historii w tle (pozycje na żywo mają pierwszeństwo).
          if (v.historySync == HistorySync.receiving) {
            final e = v.historyExpectedLabel;
            return ConnIndicator(name, IndicatorLevel.ok,
                '$base · ${tr('pobieranie historii {0}', [e == null ? '${v.historyReceivedThisSync}' : '${v.historyReceivedThisSync}/$e'])}');
          }
          return ConnIndicator(name, IndicatorLevel.ok, base);
      }
    }

    ConnIndicator gnssInd() {
      final name = tr('GNSS trackera');
      final f = dog?.fix;
      final s = v?.status, sAt = v?.statusAt;
      final statusNewer = s != null && sAt != null && (f == null || sAt.isAfter(f.receivedAt));
      // 0.27.6: stan odbiornika znamy tylko przy działającej łączności. Bez niej
      // – szary „nieznany” z wiekiem ostatniego fixu, nigdy „utrata GNSS”
      // (H5–H8: odbiornik miał fix przez całe rozłączenie).
      final dn = dogNode;
      final direct = dn != null && dn == myNode;
      final linkUp = state == CollarState.connected &&
          (v == null || !direct || valkorDelivering(t) || (f != null && !f.historical && f.ageSec(t) <= valkorLimits.channelSilentSec));
      if (!linkUp) {
        final age = f?.ageSec(t).round();
        return ConnIndicator(name, IndicatorLevel.na,
            age == null ? tr('stan nieznany – brak łączności z trackerem') : tr('stan nieznany – brak łączności; ostatni fix {0} s temu', [age]));
      }
      // Czerwony tylko, gdy tracker sam potwierdza brak fixu.
      if (statusNewer && s.gnss == ValkorGnss.lost) return ConnIndicator(name, IndicatorLevel.bad, tr('tracker zgubił sygnał GNSS'));
      if (statusNewer && s.gnss == ValkorGnss.searching) return ConnIndicator(name, IndicatorLevel.bad, tr('tracker szuka satelitów (brak fixu)'));
      if (f == null || f.historical) return ConnIndicator(name, IndicatorLevel.na, tr('brak pomiaru'));
      final fr = limitsFor(f).classify(f.ageSec(t));
      final detail = [
        if (f.sats != null) tr('{0} sat.', [f.sats!]),
        if (f.hdop != null) 'HDOP ${f.hdop!.toStringAsFixed(2).replaceAll('.', ',')}',
        if (f.accuracyM != null) '±${s1(f.accuracyM!)} m',
      ].join(' · ');
      // Żółty: pogorszona jakość albo rzeczywista stabilizacja (ocena GNSS pomiaru).
      final qs = f.gnssState;
      final degraded = qs == GnssState.weak || qs == GnssState.suspect || qs == GnssState.stabilizing || qs == GnssState.recovered;
      return switch (fr) {
        Freshness.live when degraded =>
          ConnIndicator(name, IndicatorLevel.warn, [GnssQuality.stateText(qs!) ?? '', if (detail.isNotEmpty) detail].join(' · ')),
        Freshness.live => ConnIndicator(name, IndicatorLevel.ok, detail.isEmpty ? tr('fix') : detail),
        Freshness.delayed => ConnIndicator(name, IndicatorLevel.warn, tr('pomiar opóźniony ({0} s)', [f.ageSec(t).round()])),
        // Łączność jest, a pomiarów brak i tracker nie zgłosił braku fixu – nieznany, nie awaria.
        _ => ConnIndicator(name, IndicatorLevel.na, tr('brak nowego pomiaru od {0} s – stan nieznany', [f.ageSec(t).round()])),
      };
    }

    ConnIndicator phoneInd() {
      final name = tr('GPS telefonu');
      final p = phone;
      if (p == null) return ConnIndicator(name, IndicatorLevel.na, tr('nieużywany'));
      if (p.problem != null) return ConnIndicator(name, IndicatorLevel.bad, p.problem!);
      if (!p.trusted) return ConnIndicator(name, IndicatorLevel.warn, p.why ?? tr('ustalanie pozycji'));
      return ConnIndicator(name, IndicatorLevel.ok, p.accuracyM == null ? tr('wiarygodna') : '±${p.accuracyM!.round()} m');
    }

    ConnIndicator loraInd() {
      final name = tr('LoRa');
      final dn = dogNode;
      if (dn == null || dn == myNode) {
        return ConnIndicator(name, IndicatorLevel.na, tr('nie dotyczy – telefon połączony z trackerem bezpośrednio przez Bluetooth'));
      }
      final d = nodes[dn];
      final heard = d?.lastHeard == null ? null : t.difference(d!.lastHeard!).inSeconds;
      if (heard == null || heard > loraSilentLimitSec) return ConnIndicator(name, IndicatorLevel.bad, tr('brak sygnału LoRa od psa'));
      final q = LoraSignal.of(d!.rssi, d.snr);
      final sig = [
        if (d.rssi != null) '${d.rssi} dBm',
        if (d.snr != null) 'SNR ${d.snr!.toStringAsFixed(1).replaceAll('.', ',')} dB',
        if (q != null) q.label,
      ].join(' · ');
      return ConnIndicator(name, q == LoraSignal.weak ? IndicatorLevel.warn : IndicatorLevel.ok,
          sig.isEmpty ? tr('słyszany {0} s temu', [heard]) : '${tr('słyszany {0} s temu', [heard])} · $sig');
    }

    return [bt, valkorInd(), gnssInd(), phoneInd(), loraInd()];
  }

  /// Udaje otwarte połączenie od chwili [t] (testy zapytań o pozycję).
  @visibleForTesting
  void markOpenedForTest(DateTime t) => _openedAt = t;

  @visibleForTesting
  void resetForTest({bool loaded = true}) {
    DistanceView.nearbyLatches.clear();
    state = CollarState.off;
    deviceId = null;
    deviceName = null;
    myNode = null;
    dogNodeChoice = null;
    assigned.clear();
    mode = TrackMode.walk;
    setupChoice = null;
    loraDogNode.clear();
    _beforeSearch = null;
    nodes.clear();
    diag.clear();
    config.clear();
    applyState = ProfileApply.idle;
    pendingProfile = null;
    applyError = null;
    _appliedAt = null;
    _verify?.cancel();
    fast.reset();
    _requestIds.clear();
    _openedAt = null;
    sessionStart = null;
    writeOverride = null;
    _verifyPending = false;
    _expectReboot = false;
    _bleChain = Future.value();
    valkor = null;
    valkorService = ValkorService.unknown;
    _gattRefreshedThisConn = false;
    _valkorUnavailable = false;
    valkorWriteOverride = null;
    recovery
      ..resetSession()
      ..current = null
      ..adapterOff = false
      ..needScan = false
      ..resetBackoff();
    _readFails = 0;
    _wanted = false;
    _retry?.cancel();
    lastSeen.clear();
    _lastSeenSaved.clear();
    _loaded = loaded;
  }
}
