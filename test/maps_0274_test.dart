import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:k9_coach/gps/tile_health.dart';

/// 0.27.4: znikające kafle mapy. Logika ponawiania – symulacja bez sieci.
/// Zachowanie na telefonie (wygaszony ekran, brak zasięgu) potwierdza test H11.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final h = TileHealth.instance;
  setUp(h.resetForTest);
  tearDown(h.resetForTest);

  test('pojedynczy brakujący kafel jest ponawiany raz po 10 s', () {
    fakeAsync((async) {
      var resets = 0;
      final sub = h.resetStream.listen((_) => resets++);
      h.markLoaded();
      async.elapse(const Duration(seconds: 1));
      h.onError(null, Exception('SocketException: Failed host lookup'));
      expect(h.failing, isFalse);
      async.elapse(const Duration(seconds: 9));
      expect(resets, 0);
      async.elapse(const Duration(seconds: 2));
      expect(resets, 1);
      expect(h.softRetries, 1);
      expect(h.csvLines(), contains('mapa;ponowienia_pojedynczych_kafli;1'));
      sub.cancel();
    });
  });

  test('kafel wczytany przed upływem 10 s – bez zbędnego przeładowania', () {
    fakeAsync((async) {
      var resets = 0;
      final sub = h.resetStream.listen((_) => resets++);
      h.onError(null, Exception('x'));
      async.elapse(const Duration(seconds: 3));
      h.markLoaded();
      async.elapse(const Duration(seconds: 10));
      expect(resets, 0);
      sub.cancel();
    });
  });

  test('powrót z tła po błędach: kafle wczytywane od razu', () {
    fakeAsync((async) {
      var resets = 0;
      final sub = h.resetStream.listen((_) => resets++);
      h.markLoaded();
      async.elapse(const Duration(seconds: 1));
      h.onResume();
      async.flushMicrotasks();
      expect(resets, 0); // bez błędów nic nie przeładowujemy
      h.onError(null, Exception('x'));
      h.onResume();
      async.flushMicrotasks();
      expect(resets, 1);
      expect(h.resumeRetries, 1);
      sub.cancel();
    });
  });
}
