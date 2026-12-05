import 'ui_prefs.dart';
import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/services.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:material_ui/material_ui.dart';

import 'breeding/breeding_store.dart';
import 'dogs/dog_profiles.dart';
import 'files/file_store.dart';
import 'guides/guide_store.dart';
import 'modules/billing.dart';
import 'gallery/gallery_store.dart';
import 'gps/online_services.dart';
import 'heat/heat_store.dart';
import 'modules/module_store.dart';
import 'notifications.dart';
import 'gps/recorder.dart';
import 'screens/gps_screen.dart' show openGpsWith;
import 'nutrition/nutrition_store.dart';
import 'screens/onboarding.dart';
import 'screens/recovery.dart';
import 'screens/shell.dart';
import 'screens/splash.dart';
import 'storage/safe_prefs.dart';
import 'store.dart';
import 'theme.dart';
import 'widgets/common.dart';
import 'l10n/l10n.dart';
import 'collar/dog_alerts.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      systemNavigationBarColor: K9.bg,
    ),
  );
  await L10n.instance.load();
  await initializeDateFormatting();
  await FileStore.init();
  await Notifications.instance.init();
  // Błąd zapisu zgłoszony poza formularzem: komunikat zamiast cichej awarii.
  PlatformDispatcher.instance.onError = (e, _) {
    if (!isStorageError(e)) return false;
    appMessenger.currentState
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(storageErrorMessage(e))));
    return true;
  };
  await OnlineConsent.instance.load();
  await UiPrefs.instance.load();
  await DogProfiles.instance.load();
  await AppStore.instance.load();
  await NutritionStore.instance.load();
  await ModuleStore.instance.load();
  await HeatStore.instance.load();
  await GalleryStore.instance.load();
  await BreedingStore.instance.load();
  await GuideStore.instance.load();
  // 0.29.0: karta aktywnego treningu – dotknięcie otwiera trening, przyciski Pauza / Wznów.
  Notifications.onOpenTraining = () {
    final nav = appNavigator.currentState;
    if (nav != null && TrackRecorder.instance.state != RecState.idle) unawaited(openGpsWith(nav));
  };
  Notifications.onTrainingAction = (a) {
    if (a == Notifications.actionPause) TrackRecorder.instance.pause();
    if (a == Notifications.actionResume) TrackRecorder.instance.resume();
  };
  runApp(const K9CoachApp());
  // Pliki po starszych wersjach bez właściciela (raz na uruchomienie, w tle).
  unawaited(DogProfiles.instance.sweepOrphanFiles().catchError((Object e) {
    logError('Sprzątanie plików', e);
    return 0;
  }));
  unawaited(DogAlerts.instance.load()); // alarmy Valkor Track (bez sieci)
  Billing.instance.init(); // w tle – nie blokuje startu aplikacji
}

/// Nawigator aplikacji (otwarcie treningu z powiadomienia).
final appNavigator = GlobalKey<NavigatorState>();

class K9CoachApp extends StatelessWidget {
  const K9CoachApp({super.key});

  @override
  Widget build(BuildContext context) {
    // Zmiana języka przebudowuje całą aplikację.
    return ListenableBuilder(
      listenable: L10n.instance,
      builder: (context, _) => MaterialApp(
        key: ValueKey(L10n.instance.code),
        title: 'Valkor Coach',
        scaffoldMessengerKey: appMessenger,
        navigatorKey: appNavigator,
        debugShowCheckedModeBanner: false,
        theme: K9.theme(),
        darkTheme: K9.theme(),
        themeMode: ThemeMode.dark,
        locale: Locale(L10n.instance.code),
        supportedLocales: [for (final l in appLanguages) Locale(l.code)],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: _Boot(skipSplash: _started),
        // Android 15+ rysuje aplikację pod systemowym paskiem nawigacji –
        // odsuwamy całą treść (także arkusze i przyciski na dole ekranu).
        builder: (context, child) => ColoredBox(
          color: K9.bg,
          child: SafeArea(top: false, left: false, right: false, child: child ?? const SizedBox.shrink()),
        ),
      ),
    );
  }
}

/// Pokazuje ekran startowy z logo przez chwilę, potem aplikację.
bool _started = false;

class _Boot extends StatefulWidget {
  const _Boot({this.skipSplash = false});
  final bool skipSplash;

  @override
  State<_Boot> createState() => _BootState();
}

class _BootState extends State<_Boot> {
  late bool _splash = !widget.skipSplash;

  @override
  void initState() {
    super.initState();
    _started = true;
    if (!_splash) return;
    Future.delayed(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _splash = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([AppStore.instance, DogProfiles.instance]),
      builder: (context, _) => AnimatedSwitcher(
        duration: const Duration(milliseconds: 400),
        child: _splash
            ? const SplashScreen(key: ValueKey('splash'))
            : AppStore.instance.locked
            ? const RecoveryScreen(key: ValueKey('recovery'), standalone: true)
            : AppStore.instance.dog == null
            ? const OnboardingScreen(key: ValueKey('onb'))
            : Shell(key: ValueKey('shell-${DogProfiles.instance.activeId}')),
      ),
    );
  }
}
