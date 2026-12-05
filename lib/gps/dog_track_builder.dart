// Trasa psa z pomiarów trackera: surowe pomiary → punkty trasy i dystans.
//
// Trzy osobne poziomy:
//  * surowe pomiary GNSS ([DogTrackBuilder.samples]) – każdy przyjęty pomiar,
//    także postój i historia odzyskana z pamięci trackera, w kolejności czasu
//    pomiaru;
//  * pozycje do wyświetlania – filtr adaptacyjny w CollarNode.smooth (mapa na
//    żywo), nie zmienia trasy;
//  * pozycje do dystansu ([segments]) – punkt trasy dopiero, gdy pies
//    przesunął się dalej niż dryf GPS od poprzedniego punktu.
//
// Odcinek kończy się przy przerwie w rzeczywistych pomiarach dłuższej niż
// [gapSec] (zależnie od trybu trackera, SPORT 5 s), na pauzie treningu i przy
// utracie wiarygodności pozycji. Dziur nie łączymy linią ani dystansem.
// Pomiar historyczny wstawiony w środek trasy przebudowuje trasę od nowa
// (kolejność wg czasu pomiaru, duplikaty pomijane).
import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import '../collar/fix_filter.dart' show FixFilter, FixSource;
import 'track.dart';

const _dist = Distance(roundResult: false);

/// Jeden pomiar psa w treningu.
class DogSample {
  /// Czas pomiaru (zegar telefonu po korekcie) i czas treningu (s ruchu);
  /// [t] null = pomiar w czasie pauzy.
  final DateTime at;
  final double? t;

  /// Numer odcinka ruchu treningu (zmienia się po każdej pauzie).
  final int span;
  final double lat, lng;
  final double? speedMs, accuracyM;
  final FixSource source;

  /// false = pozycja jeszcze niewiarygodna (stabilizacja) – przerywa odcinek.
  final bool trusted;

  /// Słaba jakość GNSS: większy promień dryfu, prędkość z odbiornika pomijana.
  final bool weak;

  /// Korekta pozycji GNSS: nowy odcinek, bez łączenia ze starym punktem.
  final bool correction;

  /// 0.27.6: flaga postoju z trackera (Valkor: prędkość < 0,3 m/s w 3 kolejnych
  /// pomiarach w promieniu 8 m od jego kotwicy); null = brak (Meshtastic).
  final bool? trackerStill;
  const DogSample(this.at, this.t, this.span, this.lat, this.lng,
      {this.speedMs,
      this.accuracyM,
      this.source = FixSource.valkor,
      this.trusted = true,
      this.weak = false,
      this.correction = false,
      this.trackerStill});
  LatLng get ll => LatLng(lat, lng);
}

/// Wynik dodania pomiaru.
enum SampleResult { appended, inserted, duplicate, ignored }

class DogTrackBuilder {
  /// Przerwa w pomiarach (s), po której zaczyna się nowy odcinek.
  double gapSec;
  DogTrackBuilder({this.gapSec = 90});

  /// 0.29.0: nominalny odstęp pomiarów (s) – 1 Hz (Valkor SPORT) albo ~5 s
  /// (LoRa). Progi liczone w pomiarach ([stillAfter], [stillConfirmWeak])
  /// dotyczą 1 Hz; przy rzadszych pomiarach przeliczamy je na ten sam czas
  /// (co najmniej 3 pomiary). Do 0.28.x postój przy LoRa włączał się dopiero
  /// po 10 pomiarach ≈ 50 s, a powolny ruch po postoju wymagał ≥ 25 s.
  double nominalIntervalSec = 1;

  int _scaled(int n1Hz) {
    final e = nominalIntervalSec;
    if (e <= 1.5) return n1Hz;
    return math.max(3, (n1Hz / e).ceil());
  }

  int get _stillAfterN => _scaled(stillAfter);
  int get _confirmWeakN => _scaled(stillConfirmWeak);

  final List<DogSample> samples = [];
  final Set<int> _times = {};

  /// Punkty trasy (do dystansu i zapisu) w odcinkach.
  List<List<TrackPoint>> segments = [];
  double meters = 0;

  /// Punkty pominięte jako niemożliwy skok względem poprzedniego punktu trasy.
  int jumps = 0;

  /// Pomiary historyczne wstawione w środek trasy (przebudowy).
  int rebuilds = 0;

  /// Odcinki rozpoczęte od nowa po korekcie / niemożliwym skoku.
  int corrections = 0;

  /// 0.27.4: przesunięcia pominięte w stanie postoju (dryf GNSS w miejscu,
  /// np. tracker leżący 2 h w samochodzie – w 0.27.3 dawało to ~90 m).
  int stillRejected = 0;

  /// 0.27.6: przesunięcia po przerwie w pomiarach (odzyskanie GNSS / Bluetooth).
  /// Dystans przez przerwę nie jest liczony; podejrzane = przesunięcie większe
  /// niż 2 × promień dryfu, a odbiornik po obu stronach przerwy nie podawał ruchu.
  int gapShifts = 0, gapShiftsSuspicious = 0;
  double gapShiftMaxM = 0;

  /// Przesunięcia w postoju odrzucone, bo prędkość z odbiornika (Doppler) nie
  /// tłumaczy tempa oddalania (np. dochodzenie pozycji po restarcie GNSS).
  int stillDopplerRejected = 0;

  /// Postój: tyle kolejnych pomiarów w miejscu włącza tryb postoju.
  static const stillAfter = 10;

  /// W trybie postoju przesunięcie musi się potwierdzić w tylu kolejnych
  /// pomiarach (albo odbiornik musi podać wyraźny ruch).
  static const stillConfirm = 3;

  /// Powolny ruch po postoju (bez prędkości ≥ 1 m/s z odbiornika): tyle
  /// kolejnych pomiarów poza promieniem dryfu (przy słabej jakości – 2 ×).
  static const stillConfirmWeak = 5;

  /// Powolny ruch, gdy odbiornik podaje < 0,3 m/s (próg postoju trackera):
  /// wymagane dłuższe okno i wyraźny, prosty kierunek oddalania.
  static const slowWindowSec = 20.0;

  /// Prędkość (m/s), od której odbiornik „widzi” ruch – jak próg postoju w firmware.
  static const dopplerMoving = 0.3;

  // Stan przyrostowy (ostatni pomiar i ostatni punkt trasy).
  DogSample? _prev;
  DogSample? _anchor;
  DogSample? _jumpCand; // pomiar po niemożliwym skoku – czeka na potwierdzenie
  DogSample? _lastTrusted; // ostatni wiarygodny pomiar (także przed przerwą)
  bool _break = true;
  int _still = 0; // kolejne pomiary w miejscu
  final List<DogSample> _moveCand = []; // przesunięcie w postoju – czeka na potwierdzenie

  /// Pies (tracker) w stanie postoju.
  bool get still => _still >= _stillAfterN;

  void clear() {
    samples.clear();
    _times.clear();
    segments = [];
    meters = 0;
    jumps = 0;
    rebuilds = 0;
    corrections = 0;
    stillRejected = 0;
    stillDopplerRejected = 0;
    gapShifts = gapShiftsSuspicious = 0;
    gapShiftMaxM = 0;
    _prev = null;
    _lastTrusted = null;
    _anchor = null;
    _jumpCand = null;
    _break = true;
    _still = 0;
    _moveCand.clear();
  }

  /// Dodaje pomiar. Nowszy od ostatniego – dopisanie na końcu; starszy
  /// (historia po ponownym połączeniu) – wstawienie w swoje miejsce
  /// i przebudowa trasy i dystansu.
  SampleResult add(DogSample s) {
    final key = s.at.millisecondsSinceEpoch;
    if (!_times.add(key)) return SampleResult.duplicate;
    if (samples.isEmpty || !s.at.isBefore(samples.last.at)) {
      samples.add(s);
      _step(s);
      return SampleResult.appended;
    }
    var i = samples.length;
    while (i > 0 && samples[i - 1].at.isAfter(s.at)) {
      i--;
    }
    samples.insert(i, s);
    rebuild();
    rebuilds++;
    return SampleResult.inserted;
  }

  /// Przelicza trasę i dystans od nowa ze wszystkich pomiarów.
  void rebuild() {
    segments = [];
    meters = 0;
    jumps = 0;
    corrections = 0;
    stillRejected = 0;
    stillDopplerRejected = 0;
    gapShifts = gapShiftsSuspicious = 0;
    gapShiftMaxM = 0;
    _prev = null;
    _lastTrusted = null;
    _anchor = null;
    _jumpCand = null;
    _break = true;
    _still = 0;
    _moveCand.clear();
    for (final s in samples) {
      _step(s);
    }
  }

  void _step(DogSample s) {
    final t = s.t;
    // Pauza albo pozycja niewiarygodna: bez punktu, a następny pomiar zaczyna nowy odcinek.
    if (t == null || !s.trusted) {
      _break = true;
      _prev = null;
      _jumpCand = null;
      return;
    }
    // Korekta pozycji GNSS: nigdy nie łączymy błędnej pozycji z poprawną.
    if (s.correction) {
      corrections++;
      _break = true;
    }
    final p = _prev;
    final gap = p != null && s.at.difference(p.at).inMilliseconds / 1000 > gapSec;
    if (_break || p == null || gap || p.span != s.span) {
      _noteGapShift(s);
      _newSegment(s, t);
      _lastTrusted = s;
      return;
    }
    _lastTrusted = s;
    _prev = s;
    final a = _anchor!;
    final d = _dist(a.ll, s.ll);
    final dt = s.at.difference(a.at).inMilliseconds / 1000;
    if (_impossible(d, dt)) {
      // Niemożliwy skok względem punktu trasy. Jeden pomiar – pomijamy (szum).
      // Drugi zgodny z pierwszym – to stary punkt był błędny (korekta GNSS):
      // nowy odcinek od potwierdzonej pozycji, bez dystansu za skok.
      final c = _jumpCand;
      if (c != null && !_impossible(_dist(c.ll, s.ll), s.at.difference(c.at).inMilliseconds / 1000)) {
        corrections++;
        _jumpCand = null;
        _newSegment(c, c.t!);
        _prev = s;
        _stepWithin(s, t);
        return;
      }
      jumps++; // niemożliwy skok – bez punktu i dystansu
      _jumpCand = s;
      return;
    }
    _jumpCand = null;
    _stepWithin(s, t);
  }

  static bool _impossible(double d, double dt) => (dt > 0 && d / dt > FixFilter.maxSpeedMs) || (dt <= 0 && d > 20);

  /// Przesunięcie przez przerwę w pomiarach – tylko diagnostyka (bez dystansu).
  void _noteGapShift(DogSample s) {
    final q = _lastTrusted;
    if (q == null || q.span != s.span) return;
    final d = _dist(q.ll, s.ll);
    gapShifts++;
    if (d > gapShiftMaxM) gapShiftMaxM = d;
    final r = math.max(FixFilter.minMoveM, math.max(q.accuracyM ?? 8, s.accuracyM ?? 8));
    bool slow(DogSample x) => !x.weak && x.speedMs != null && x.speedMs! < dopplerMoving;
    if (d > 2 * r && slow(q) && slow(s)) gapShiftsSuspicious++;
  }

  void _newSegment(DogSample s, double t) {
    if (segments.isEmpty || segments.last.isNotEmpty) segments.add([]);
    _break = false;
    // 0.27.6: przerwa w danych nie jest dowodem ruchu – postój trwa dalej
    // (H4: ~38 m po restarcie GNSS, gdy pozycja „dochodziła” do miejsca postoju).
    // Rzeczywisty ruch po przerwie potwierdza prędkość odbiornika albo seria pomiarów.
    final wasStill = still;
    _still = wasStill ? _stillAfterN : 0;
    _moveCand.clear();
    _jumpCand = null;
    _prev = s;
    segments.last.add(TrackPoint(s.lat, s.lng, t, s.speedMs));
    _anchor = s;
  }

  void _stepWithin(DogSample s, double t) {
    final a = _anchor!;
    final d = _dist(a.ll, s.ll);
    // Dryf GPS w miejscu (postój): pomiar świeży, ale bez punktu i dystansu.
    if (_isDrift(s, d)) {
      _still++;
      // Tracker sam potwierdza postój (3 pomiary < 0,3 m/s w promieniu 8 m).
      if (s.trackerStill == true && _still < _stillAfterN) _still = _stillAfterN;
      _moveCand.clear();
      return;
    }
    if (still && !_confirmMove(s, d)) return;
    _still = 0;
    if (_moveCand.isNotEmpty) {
      // Potwierdzone wyjście z postoju: punkty po kolei, dystans od kotwicy.
      for (final c in _moveCand) {
        if (!identical(c, s)) _addPoint(c, c.t!);
      }
      _moveCand.clear();
    }
    _addPoint(s, t);
  }

  void _addPoint(DogSample s, double t) {
    final a = _anchor!;
    final at = t < a.t! ? a.t! : t;
    segments.last.add(TrackPoint(s.lat, s.lng, at, s.speedMs));
    meters += _dist(a.ll, s.ll);
    _anchor = s;
  }

  /// Dryf: jak [FixFilter.isDrift]; dodatkowo przy słabej jakości (prędkość
  /// z odbiornika pomijana) flaga postoju z trackera poszerza promień dryfu ×2.
  bool _isDrift(DogSample s, double d) {
    if (FixFilter.isDrift(d, s.accuracyM, s.speedMs, weak: s.weak)) return true;
    if (s.trackerStill == true && (s.weak || s.speedMs == null)) {
      final r = math.max(FixFilter.minMoveM, s.accuracyM ?? 8) * (s.weak ? 2 : 1);
      return d < 2 * r;
    }
    return false;
  }

  /// Wyjście z postoju (0.27.6). Pojedyncze „przesunięcie” to zwykle wędrówka
  /// pozycji GNSS (odbicia, słabe niebo). Kandydaci to kolejne pomiary poza
  /// promieniem dryfu (pomiar w promieniu czyści listę). Ruch jest przyjęty,
  /// gdy:
  ///  * szybki: [stillConfirm] - 1 ostatnich kandydatów z prędkością odbiornika
  ///    ≥ 1 m/s przy dobrej jakości;
  ///  * powolny: co najmniej [stillConfirmWeak] kandydatów (słaba jakość: 2 ×)
  ///    w ≥ 4 s, odległość od miejsca postoju ≥ 2 × promień dryfu, oddalanie
  ///    ≥ 0,15 m/s i w miarę prostą drogą (wędrówka pozycji krąży w miejscu);
  ///  * gdy odbiornik podaje < 0,3 m/s (jak próg postoju trackera) – dodatkowo
  ///    okno ≥ [slowWindowSec] s i tempo oddalania zgodne z tą prędkością
  ///    (pozycja „dochodząca” po restarcie GNSS ma prędkość ~0, a przesuwa się
  ///    o kilka dm/s);
  ///  * flaga postoju trackera w większości kandydatów i oddalenie < 8 m
  ///    (promień postoju w firmware) – to nadal postój.
  /// Do 0.27.5 prędkość < 0,5 m/s odrzucała każdy kandydat – powolny ruch po
  /// postoju (wolne tropienie) nie był liczony wcale. Po potwierdzeniu wszystkie
  /// punkty kandydatów trafiają do trasy, więc dystans powolnego ruchu nie ginie.
  /// To NIE dotyczy braku danych: przerwa w pomiarach kończy odcinek
  /// (patrz [gapSec]).
  bool _confirmMove(DogSample s, double d) {
    _moveCand.add(s);
    if (_moveCand.length > 120) _moveCand.removeAt(0);
    final n = _moveCand.length;
    const fastN = stillConfirm - 1;
    if (n >= fastN && _moveCand.sublist(n - fastN).every((c) => !c.weak && (c.speedMs ?? 0) >= 1.0)) return true;

    final first = _moveCand.first;
    final span = s.at.difference(first.at).inMilliseconds / 1000;
    final weakAny = _moveCand.any((c) => c.weak);
    if (n < (weakAny ? 2 * _confirmWeakN : _confirmWeakN) || span < 4) return false;
    final r = math.max(FixFilter.minMoveM, s.accuracyM ?? 8) * (s.weak ? 2 : 1);
    if (d < 2 * r) return false;
    final a = _anchor!.ll;
    final progress = d - _dist(a, first.ll);
    if (progress < math.max(FixFilter.minMoveM, 0.15 * span)) return false;
    var path = 0.0;
    for (var i = 1; i < n; i++) {
      path += _dist(_moveCand[i - 1].ll, _moveCand[i].ll);
    }
    final straight = path <= 0 ? 1.0 : _dist(first.ll, s.ll) / path;
    if (straight < 0.5) return false;
    final flagged = _moveCand.where((c) => c.trackerStill == true).length;
    if (flagged * 2 > n && progress < 8) return false;
    final speeds = [for (final c in _moveCand) if (!c.weak && c.speedMs != null) c.speedMs!]..sort();
    if (speeds.length * 2 >= n) {
      final med = speeds[speeds.length ~/ 2];
      if (med < dopplerMoving) {
        if (span < slowWindowSec || straight < 0.6) return false;
        final rate = progress / span;
        // Prawdziwy powolny ruch: odbiornik mierzy prędkość zbliżoną do tempa oddalania.
        if (rate > 1.5 * med + 0.1) {
          // Pozycja przesuwa się szybciej, niż odbiornik mierzy ruch – dryf.
          stillDopplerRejected++;
          _reject();
          return false;
        }
      }
    }
    return true;
  }

  void _reject() {
    stillRejected += _moveCand.length;
    _moveCand.clear();
  }

  /// Odcinki z co najmniej jednym punktem (kopie – do zapisu szkicu).
  List<List<TrackPoint>> get nonEmpty => [for (final s in segments) if (s.isNotEmpty) [...s]];

  /// Liczba pomiarów wg źródła.
  int count(FixSource src) => samples.where((s) => s.source == src).length;
}
