// Automatyczna diagnostyka spaceru (0.27.4).
//
// Przy zapisie treningu z trackerem aplikacja sama zapisuje w telefonie plik
// CSV z diagnostyką – bez włączania trybu testowego. Plik da się później
// wyeksportować z historii spacerów (szczegóły treningu).
//
// Dane zostają w telefonie. Nic nie jest wysyłane (Valkor Analytics Center
// nie istnieje jeszcze po stronie serwera); sekcja „valkor_analytics” opisuje
// tylko schemat, żeby te pliki dało się kiedyś przyjąć bez zmian.
// Identyfikator trackera jest anonimowy (skrót numeru węzła), bez nazwy,
// adresu Bluetooth i pozycji domu.
import '../app_version.dart';
import '../collar/app_state.dart';
import '../collar/collar_link.dart';
import '../gps/dog_stats.dart';
import '../gps/phone_location.dart';
import '../gps/recorder.dart';
import '../gps/tile_health.dart';
import '../gps/track.dart';

class WalkDiagnostics {
  static const schema = 1;

  /// Anonimowy identyfikator trackera (FNV-1a 32 bit z numeru węzła).
  static String anonId(int? node) {
    if (node == null) return '';
    var h = 0x811c9dc5;
    for (final c in 'valkor:$node'.codeUnits) {
      h ^= c;
      h = (h * 0x01000193) & 0xFFFFFFFF;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  /// Nagłówek spaceru + pełna diagnostyka połączenia z trackerem.
  static String build({
    required Track track,
    required DateTime startedAt,
    required DateTime endedAt,
    required double movingSec,
    CollarLink? link,
  }) {
    final c = link ?? CollarLink.instance;
    final v = c.valkor;
    final st = DogStats.of(track);
    final b = TrackRecorder.instance.dogTrack;
    String n(num? x, [int f = 1]) => x == null ? '' : x.toStringAsFixed(f);
    String kmh(double? ms) => ms == null ? '' : (ms * 3.6).toStringAsFixed(1);
    final header = <String>[
      'valkor_analytics;schemat;$schema',
      'valkor_analytics;wysylka;brak (dane tylko w telefonie)',
      'aplikacja;wersja;$appVersion',
      'aplikacja;kompilacja;$appBuildId',
      'spacer;start_utc;${startedAt.toUtc().toIso8601String()}',
      'spacer;koniec_utc;${endedAt.toUtc().toIso8601String()}',
      'spacer;czas_ruchu_s;${movingSec.round()}',
      'spacer;liczniki_polaczenia_od;${v == null ? '' : v.detectedAt.toUtc().toIso8601String()}',
      'spacer;aplikacja_w_tle_s;${AppState.instance.backgroundSec().round()}',
      'tracker;id_anonimowe;${anonId(c.myNode)}',
      'tracker;firmware;${v?.firmware ?? ''}',
      'tracker;kompilacja;${v?.buildInfo == null ? '' : '${v!.buildInfo!.buildId} ${v.buildInfo!.commit}'}',
      'tracker;protokol;${v?.buildInfo?.protocol ?? ''}',
      'pies;dystans_m;${n(st.dogMeters, 0)}',
      'przewodnik;dystans_m;${n(st.handlerMeters, 0)}',
      'pies;predkosc_max_odcinek_3s_kmh;${kmh(st.maxSpeedMs)}',
      'pies;predkosc_max_gnss_chwilowa_kmh;${kmh(st.maxGnssSpeedMs)}',
      'pies;predkosc_srednia_kmh;${kmh(st.avgSpeedMs)}',
      'pies;pokrycie_trasy_proc;${(st.coverage * 100).round()}',
      'pies;mediana_odstepu_punktow_s;${n(st.medianIntervalSec)}',
      'pies;czas_ruchu_s;${st.activeSec.round()}',
      'pies;czas_postoju_s;${st.restSec.round()}',
      'pies;odcinki_trasy;${track.dogSegments.where((s) => s.isNotEmpty).length}',
      'pies;pomiary_przyjete;${b.samples.length}',
      'pies;postoj_odrzucone_przesuniecia;${b.stillRejected}',
      'pies;niemozliwe_skoki;${b.jumps}',
      'pies;przebudowy_po_historii;${b.rebuilds}',
      'pies;statystyki_wiarygodne;${st.reliable ? 1 : 0}',
      'pies;statystyki_uwagi;${st.issues.map((e) => e.name).join(',')}',
      '',
    ];
    final extra = [
      ...PhoneLocation.instance.csvLines(),
      ...TileHealth.instance.csvLines(),
      ...?v?.csvLines(),
      ...c.recovery.csvLines(),
    ];
    return '${header.join('\n')}\n${c.diag.csv(extra: extra)}';
  }
}
