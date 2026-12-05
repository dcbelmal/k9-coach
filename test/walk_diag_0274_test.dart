import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/collar/collar_link.dart';
import 'package:k9_coach/diagnostics/walk_diagnostics.dart';
import 'package:k9_coach/dogs/dog_profiles.dart';
import 'package:k9_coach/files/file_store.dart';
import 'package:k9_coach/gps/gps_drafts.dart';
import 'package:k9_coach/gps/track.dart';
import 'package:k9_coach/models.dart';
import 'package:k9_coach/store.dart';
import 'helpers/fake_prefs.dart';

/// 0.27.4: automatyczna diagnostyka spaceru i eksport CSV z historii.
/// Nic nie jest wysyłane – plik zostaje w telefonie.
GpsDraft walk({bool dog = true, String session = 'w1'}) => GpsDraft(
      sessionId: session,
      dogId: DogProfiles.instance.activeId,
      discipline: Discipline.canicross,
      startedAt: DateTime(2026, 11, 29, 17),
      seconds: 120,
      segments: [
        [const TrackPoint(52.0, 21.0, 0), const TrackPoint(52.001, 21.0, 60), const TrackPoint(52.002, 21.0, 120)]
      ],
      dogSegments: dog
          ? [
              [for (var i = 0; i <= 120; i++) TrackPoint(52.0 + i * 0.00002, 21.0001, i.toDouble(), 2.2)]
            ]
          : [],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() async {
    installFakeDisk();
    dir = await useTempFiles();
    await restartApp();
    await AppStore.instance.saveDog(Dog(name: 'A'));
    CollarLink.instance.resetForTest();
  });
  tearDown(() {
    CollarLink.instance.resetForTest();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('zapis spaceru z trackerem: diagnostyka zapisana sama i dostępna z historii', () async {
    final d = walk();
    final t = await GpsDrafts.finalize(d);
    expect(t.diagRef, isNotNull);
    final csv = await FileStore.readText(t.diagRef!);
    expect(csv, contains('valkor_analytics;schemat;1'));
    expect(csv, contains('valkor_analytics;wysylka;brak'));
    expect(csv, contains('pies;predkosc_max_odcinek_3s_kmh;'));
    expect(csv, contains('pies;predkosc_max_gnss_chwilowa_kmh;7.9'));
    expect(csv, contains('mapa;kafle_wczytane;'));
    // odczyt po ponownym uruchomieniu
    await restartApp();
    final again = AppStore.instance.trainings.firstWhere((e) => e.id == t.id);
    expect(again.diagRef, t.diagRef);
    // usunięcie treningu usuwa też plik diagnostyki
    await AppStore.instance.deleteTraining(again);
    expect(await FileStore.readText(t.diagRef!), isNull);
  });

  test('spacer bez trackera: bez pliku diagnostyki', () async {
    final d = walk(dog: false, session: 'w2');
    final t = await GpsDrafts.finalize(d);
    expect(t.diagRef, isNull);
  });

  test('zgodność: trening bez pola diag (0.27.3) czyta się jak dawniej, nowe pole nie psuje starego odczytu', () {
    final old = TrainingSession.fromJson({'id': 'a', 'discipline': 'canicross', 'date': '2026-11-20T10:00:00.000'});
    expect(old.diagRef, isNull);
    expect(old.toJson().containsKey('diag'), isFalse);
    final n = TrainingSession(id: 'b', discipline: Discipline.canicross, date: DateTime(2026), diagRef: 'file:diag_x.csv');
    expect(TrainingSession.fromJson(n.toJson()).diagRef, 'file:diag_x.csv');
  });

  test('identyfikator trackera anonimowy i stały', () {
    expect(WalkDiagnostics.anonId(123456), WalkDiagnostics.anonId(123456));
    expect(WalkDiagnostics.anonId(123456), isNot(contains('123456')));
    expect(WalkDiagnostics.anonId(123456), hasLength(8));
    expect(WalkDiagnostics.anonId(null), '');
  });
}
