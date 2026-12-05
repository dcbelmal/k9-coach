import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/collar/collar_link.dart';
import 'package:k9_coach/collar/mesh_proto.dart';
import 'package:k9_coach/gps/recorder.dart';
import 'package:k9_coach/notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 0.29.1: karta aktywności na ekranie blokady – treść i formatowanie.
/// Wygląd na telefonie (Live Update, własny widok, HyperOS) sprawdza tylko test na urządzeniu.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});
  final t0 = DateTime(2026, 12, 5, 13);

  test('dystans: poniżej 1 km w metrach, potem km; tempo „—” przy zerowym', () {
    expect(TrackRecorder.notifDistance(0), '0 m');
    expect(TrackRecorder.notifDistance(640.4), '640 m');
    expect(TrackRecorder.notifDistance(999.4), '999 m');
    expect(TrackRecorder.notifDistance(1240), '1,2 km');
    expect(TrackRecorder.notifPace(0), '—');
    expect(TrackRecorder.notifPace(814), '13:34');
  });

  test('karta: czas, dystans Twój i psa, tempo, GPS + LoRa, krótka bateria i wiek; imię psa raz', () {
    final c = CollarLink.instance..resetForTest();
    c.deviceId = 'x';
    c.state = CollarState.connected;
    c.handleEvents([
      const MeshMyInfo(1),
      const MeshNodeInfo(1, longName: 'Kieszeń', hwModel: hwT1000E, battery: 37),
      const MeshNodeInfo(2, longName: 'Pies', hwModel: hwT1000E, battery: 82),
      MeshPositionEvent(2, MeshPosition(50, 20, time: t0.subtract(const Duration(seconds: 1))), rssi: -90, snr: 5, packetId: 1),
    ], now: t0);
    final rec = TrackRecorder.instance;
    rec.startClockForTest(t0);
    rec.dogNode = 2;
    rec.dogLast = c.nodes[2]!.fix;
    final card = rec.live(t0.add(const Duration(seconds: 4))).card;
    expect(card['user'], '0 m');
    expect(card['pace'], '—');
    expect(card['dog'], '0 m');
    expect(card['link'], 'LoRa');
    expect(card['linkLevel'], 'ok');
    expect(card['gpsLevel'], isNotNull);
    expect(card['short'], '82% · 5 s temu');
    expect(card['paused'], false);
    expect(card['title'], isNot(contains('·')));
    expect(card['pauseLabel'], 'Pauza');
    rec.state = RecState.idle;
    rec.dogNode = null;
    rec.dogLast = null;
    c.resetForTest();
  });

  test('karta natywna: kanał „show”; brak kanału = powiadomienie zapasowe; zakończenie = „cancel”', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final calls = <MethodCall>[];
    const ch = MethodChannel('valkor/activity_card');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (m) async {
      calls.add(m);
      return m.method == 'show' ? 'wlasny_widok' : null;
    });
    await Notifications.instance.showLive(title: 't', body: 'b', card: const {'state': 'Spacer trwa'});
    expect(calls.single.method, 'show');
    expect(Notifications.instance.lastCardMode, 'wlasny_widok');
    await Notifications.instance.cancel(Notifications.liveId);
    expect(calls.last.method, 'cancel');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
    await Notifications.instance.showLive(title: 't', body: 'b', card: const {'state': 'Spacer trwa'});
    expect(Notifications.instance.lastCardMode, isNot('wlasny_widok'));
    debugDefaultTargetPlatformOverride = null;
  });
}
