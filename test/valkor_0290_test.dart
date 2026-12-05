import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:k9_coach/collar/collar_link.dart';
import 'package:k9_coach/collar/field_test.dart';
import 'package:k9_coach/collar/mesh_proto.dart';
import 'package:k9_coach/gps/dog_track_builder.dart';
import 'package:k9_coach/gps/phone_location.dart';
import 'package:k9_coach/gps/recorder.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Wersja 0.29.0: diagnostyka zależna od źródła (LoRa co ~5 s zamiast
/// założenia 1 Hz), telemetria LoRa, tryb trackera (1 Bluetooth / 2 LoRa),
/// rozdzielone statusy łączności.
///
/// Symulacje logiki aplikacji bez radia. Wyniki testów terenowych (postój,
/// spacer, L10/P9, L7, P6, utrata LoRa/Bluetooth/GPS, ekran blokady,
/// bateria) potwierdza tylko test z dwoma trackerami T1000-E.

final t0 = DateTime(2026, 12, 5, 11);
DateTime at(num s) => t0.add(Duration(milliseconds: (s * 1000).round()));
double north(double m) => 50 + m / 111195.0;

Position pos(double lat, DateTime t, {double acc = 4}) => Position(
      latitude: lat,
      longitude: 20,
      timestamp: t,
      accuracy: acc,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});
  late CollarLink c;
  var packet = 1000;

  /// Pozycja psa radiem LoRa (węzeł 2) odebrana przez tracker przy telefonie (węzeł 1).
  void lora(double lat, num s, {int rssi = -95, double snr = 6.5, double? speed, double acc = 3}) {
    c.handleEvents([
      MeshPositionEvent(
          2,
          MeshPosition(lat, 20,
              time: at(s - 1), sentTime: at(s - 1), speedMs: speed, sats: 12, hdop: 0.8, reportedAccuracyM: acc),
          rssi: rssi,
          snr: snr,
          packetId: ++packet)
    ], now: at(s));
  }

  void phone(double lat, num s) => PhoneLocation.instance.onPosition(pos(lat, at(s)), now: at(s));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    c = CollarLink.instance..resetForTest();
    c.deviceId = 'x';
    c.deviceName = 'Meshtastic_8648';
    c.state = CollarState.connected;
    c.writeOverride = (d) async {};
    c.sessionStart = at(-60);
    c.handleEvents([
      const MeshMyInfo(1),
      const MeshNodeInfo(1, longName: 'Meshtastic_8648', hwModel: hwT1000E, battery: 37),
      const MeshNodeInfo(2, longName: 'Meshtastic 15f1', hwModel: hwT1000E, battery: 82),
    ], now: at(0));
    await PhoneLocation.instance.resetForTest();
    HandlerTrack.instance.clear();
    FieldTests.instance.resetForTest();
  });
  tearDown(() async {
    FieldTests.instance.resetForTest();
    c.resetForTest();
    await PhoneLocation.instance.resetForTest();
  });

  group('Rytm transmisji (czysta logika)', () {
    test('LoRa 5 s: odstęp 5 s zgodny, 12 s opóźnienie, 40 s przerwa (7 brakujących), bez założenia 1 Hz', () {
      const cad = Cadence(5, CadenceBasis.measured, PositionPath.lora);
      expect(cad.classify(5.01), IntervalClass.onTime);
      expect(cad.classify(7.4), IntervalClass.onTime);
      expect(cad.classify(12), IntervalClass.delayed);
      expect(cad.classify(40), IntervalClass.gap);
      expect(cad.missedIn(5.1), 0);
      expect(cad.missedIn(40), 7);
      final r = CadenceReport.of(cad, [5.0, 5.1, 4.9, 12, 40]);
      expect(r.onTime, 3);
      expect(r.delayed, 1);
      expect(r.gaps, 1);
      expect(r.noPositionSec, closeTo(35, 0.01));
      expect(r.delaySec, closeTo(7, 0.01));
    });

    test('1 Hz (Valkor przez Bluetooth): progi jak do 0.28.x (przerwa > 2 s, brakujące = sekundy - 1)', () {
      const cad = Cadence(1, CadenceBasis.trackerMode, PositionPath.valkorBluetooth);
      expect(cad.onTimeMaxSec, 2);
      expect(cad.missedIn(51), 50);
      expect(PositionPath.valkorBluetooth.numbered, isTrue);
      expect(PositionPath.lora.numbered, isFalse);
    });

    test('rytm nieznany: nie do oceny, brak szacunku brakujących pozycji', () {
      final r = CadenceReport.of(Cadence.unknown, [5, 6, 40]);
      expect(r.unassessed, 3);
      expect(r.missedEstimate, isNull);
    });

    test('zmierzony rytm odporny na długie przerwy (mediana bez odstępów > 3 × mediana)', () {
      expect(Cadence.measuredSec([5, 5.1, 4.9, 5, 90, 60]), closeTo(5, 0.11));
      expect(Cadence.measuredSec([5, 5]), isNull);
    });

    test('aktualność szybkiej LoRa: 12,5 s na żywo, 20 s opóźnienie, potem nieaktualna (nie 45 s „na żywo”)', () {
      final l = FreshnessLimits.fastMesh(5);
      expect(l.classify(10), Freshness.live);
      expect(l.classify(15), Freshness.delayed);
      expect(l.classify(30), Freshness.stale);
      expect(l.classify(70), Freshness.noData);
    });
  });

  group('Test terenowy przez LoRa (pozycja co 5 s)', () {
    test('postój: prawidłowe odstępy 5 s nie są utratą; utracone pakiety „niedostępne”, nie 0%', () {
      final ft = FieldTests.instance.start(FieldTestKind.standstill, now: at(0), link: c);
      for (var s = 5; s <= 300; s += 5) {
        phone(north(0), s);
        // Dryf GNSS w miejscu ±1,2 m przy dokładności 3 m.
        lora(north(s % 10 == 0 ? 1.2 : -1.2), s + 0.01);
      }
      final sum = ft.summary(c, now: at(300.5));
      expect(sum.cadence.path, PositionPath.lora);
      expect(sum.cadence.basis, CadenceBasis.measured);
      expect(sum.cadence.expectedSec, closeTo(5, 0.1));
      expect(sum.lossPct, isNull);
      expect(sum.lossNote, isNotNull);
      expect(sum.cadenceReport!.gaps, 0);
      expect(sum.cadenceReport!.delayed, 0);
      final r = ft.range(c, now: at(300.5));
      expect(r.missingLiveSeconds, 0);
      expect(r.noPositionSec, closeTo(0, 0.01));
      expect(r.gaps, isEmpty);
      // Telemetria radiowa z pakietów LoRa, nie z Bluetooth.
      expect(sum.meanLoraRssi, closeTo(-95, 0.01));
      expect(sum.meanSnr, closeTo(6.5, 0.01));
      expect(sum.meanTrackerRssi, isNull);
      // Czas ruchu/postoju liczony (do 0.28.x przy 5,01 s wszystko było „przerwą” = 0).
      final d = ft.dynamicStats(c, now: at(300.5));
      expect(d.stillSec, greaterThan(250));
      expect(d.unknownSec, 0);
      // Dystans treningowy testu – dryf w miejscu się nie liczy.
      expect(d.trainingPathM, lessThan(5));
      final csv = ft.csv(c, now: at(300.5));
      expect(csv, contains('podsumowanie_testu;utracone_pakiety_proc;niedostepne'));
      expect(csv, contains('podsumowanie_testu;zrodlo_pozycji;lora'));
      expect(csv, contains('liczniki_testu;brakujace_pozycje_szacowane;0'));
      expect(csv, contains('test;tryb_trackera;lora'));
      expect(csv, contains(';lora;37;'));
    });

    test('przerwa LoRa 40 s: jedna rzeczywista przerwa, ~7 brakujących pozycji, czas bez pozycji = nadwyżka ponad rytm', () {
      final ft = FieldTests.instance.start(FieldTestKind.walk, now: at(0), link: c);
      for (var s = 5; s <= 100; s += 5) {
        lora(north(s * 1.0), s + 0.01);
      }
      for (var s = 140; s <= 200; s += 5) {
        lora(north(s * 1.0), s + 0.01);
      }
      final r = ft.range(c, now: at(200.5));
      expect(r.gaps.where((g) => g.sec > 15), hasLength(1));
      expect(r.missingLiveSeconds, 7);
      expect(r.noPositionSec, closeTo(35, 0.5));
      final sum = ft.summary(c, now: at(200.5));
      expect(sum.cadenceReport!.gaps, 1);
    });

    test('LoRa: dystans treningowy testu liczy ruch, prędkość z odcinków ≥ 3 s, czas ruchu', () {
      final ft = FieldTests.instance.start(FieldTestKind.dynamic, now: at(0), link: c);
      // Pies biegnie 3 m/s przez 60 s (pozycja co 5 s, bez pola prędkości).
      for (var s = 5; s <= 60; s += 5) {
        lora(north(3.0 * s), s + 0.01);
      }
      final d = ft.dynamicStats(c, now: at(60.5));
      expect(d.trainingPathM, closeTo(165, 20));
      expect(d.maxSegmentSpeedMs, closeTo(3, 0.3));
      expect(d.movingSec, greaterThan(45));
    });
  });

  group('Statusy łączności (Bluetooth ≠ LoRa)', () {
    test('Bluetooth z trackerem przy telefonie działa, LoRa od psa cisza – osobne statusy; odzyskanie LoRa', () {
      for (var s = 5; s <= 50; s += 5) {
        lora(north(0), s + 0.01);
      }
      expect(c.setup, TrackerSetup.lora);
      expect(TrackerStatus.lora(c, now: at(51)).code, 'lora_polaczony');
      // 2 min ciszy radiowej, Bluetooth nadal połączony.
      expect(TrackerStatus.bluetooth(c, now: at(170)).code, 'bluetooth_polaczony');
      expect(TrackerStatus.lora(c, now: at(170)).code, 'lora_utracona');
      expect(c.status(now: at(170)), DogLink.loraSilent);
      // Telemetria od psa (bez pozycji) – odzyskiwanie komunikacji, potem pozycja.
      c.handleEvents([const MeshBattery(2, 80)], now: at(171));
      expect(TrackerStatus.lora(c, now: at(172)).code, 'lora_odzyskiwanie');
      lora(north(0), 175);
      expect(TrackerStatus.lora(c, now: at(176)).code, 'lora_polaczony');
    });

    test('utrata Bluetooth z trackerem przy telefonie: stan LoRa nieznany (nie „połączony”)', () {
      lora(north(0), 5);
      c.state = CollarState.lost;
      expect(TrackerStatus.bluetooth(c, now: at(10)).code, 'bluetooth_utracony');
      expect(TrackerStatus.lora(c, now: at(10)).code, 'lora_nieznany');
      expect(TrackerStatus.gps(c, now: at(10)).code, 'gps_nieznany');
    });

    test('jakość sygnału LoRa z RSSI/SNR', () {
      expect(LoraSignal.of(-80, 8), LoraSignal.good);
      expect(LoraSignal.of(-110, -3), LoraSignal.fair);
      expect(LoraSignal.of(-124, -14), LoraSignal.weak);
      expect(LoraSignal.of(null, null), isNull);
    });

    test('pakiet przez Bluetooth (rx_rssi 0) nie nadpisuje sygnału LoRa', () {
      lora(north(0), 5, rssi: -101, snr: 2.25);
      c.handleEvents([MeshPositionEvent(2, MeshPosition(north(0), 20, time: at(9)), rssi: 0, snr: 0, packetId: 7)], now: at(10));
      expect(c.nodes[2]!.rssi, -101);
      expect(c.nodes[2]!.snr, 2.25);
    });
  });

  group('Tryb trackera', () {
    test('zapamiętany wybór; Bluetooth ↔ LoRa przywraca tracker psa; w trakcie treningu bez zmian', () async {
      expect(c.dogNode, 2);
      expect(await c.setSetup(TrackerSetup.bluetooth, recording: true), isNotNull);
      expect(c.dogNode, 2);
      expect(await c.setSetup(TrackerSetup.bluetooth), isNull);
      expect(c.setup, TrackerSetup.bluetooth);
      expect(c.dogNode, 1);
      expect(c.direct, isTrue);
      await c.setSetup(TrackerSetup.lora);
      expect(c.dogNode, 2);
      // Zapis i odczyt z pamięci telefonu.
      final assigned = Map.of(c.assigned);
      c.resetForTest(loaded: false);
      await c.load();
      expect(c.setupChoice, TrackerSetup.lora);
      expect(c.loraDogNode.values, contains(2));
      expect(c.assigned, assigned);
    });
  });

  group('Trasa psa przy rzadszych pomiarach', () {
    test('LoRa 5 s: postój po 3 pomiarach (≈ 15 s), nie po 10 (≈ 50 s)', () {
      final b = DogTrackBuilder(gapSec: 15)..nominalIntervalSec = 5;
      for (var i = 0; i < 4; i++) {
        b.add(DogSample(at(i * 5), i * 5.0, 0, north(i.isEven ? 0.5 : -0.5), 20, accuracyM: 3, source: FixSource.meshtastic));
      }
      expect(b.still, isTrue);
      final one = DogTrackBuilder(gapSec: 5);
      for (var i = 0; i < 4; i++) {
        one.add(DogSample(at(i), i * 1.0, 0, north(i.isEven ? 0.5 : -0.5), 20, accuracyM: 3));
      }
      expect(one.still, isFalse);
    });
  });

  group('Karta aktywnego treningu (ekran blokady)', () {
    test('treść: rodzaj aktywności, dystans, LoRa, GPS, bateria trackera psa, wiek pozycji', () {
      final rec = TrackRecorder.instance;
      rec.startClockForTest(at(0));
      rec.dogNode = 2;
      lora(north(0), 5);
      rec.dogLast = c.nodes[2]!.fix;
      final card = rec.live(at(8));
      expect(card.title, contains(rec.discipline.label));
      expect(card.linkLine, contains('LoRa'));
      expect(card.linkLine, contains('GPS'));
      expect(card.trackerLine, contains('bateria trackera 82%'));
      expect(card.trackerLine, contains('pozycja 4 s temu'));
      expect(card.html, contains('<font color="#34C759">●</font> LoRa'));
      rec.state = RecState.idle;
      rec.dogNode = null;
      rec.dogLast = null;
    });
  });
}
