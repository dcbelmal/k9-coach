import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../collar/collar_link.dart';
import '../collar/dfu_package.dart';
import '../collar/firmware_updater.dart';
import '../l10n/l10n.dart';
import '../theme.dart';
import '../widgets/common.dart';

void openFirmwareUpdate(BuildContext context) =>
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => const FirmwareUpdateScreen()));

/// Aktualizacja firmware obroży przez Bluetooth (bez komputera i kabla).
class FirmwareUpdateScreen extends StatefulWidget {
  const FirmwareUpdateScreen({super.key});
  @override
  State<FirmwareUpdateScreen> createState() => _FirmwareUpdateScreenState();
}

class _FirmwareUpdateScreenState extends State<FirmwareUpdateScreen> {
  final u = FirmwareUpdater.instance;
  final c = CollarLink.instance;
  String? fileName, fileError;
  bool loading = false, accepted = false;
  Timer? _tick;
  String? crash;

  @override
  void initState() {
    super.initState();
    u.addListener(_changed);
    c.addListener(_changed);
    // Bateria i historia zmieniają się bez zdarzeń w tym ekranie.
    _tick = Timer.periodic(const Duration(seconds: 3), (_) => _changed());
    FirmwareUpdater.lastCrash().then((t) {
      if (mounted && t != null) setState(() => crash = t);
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    u.removeListener(_changed);
    c.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _pick() async {
    setState(() {
      loading = true;
      fileError = null;
    });
    try {
      final f = await FilePicker.pickFile(type: FileType.custom, allowedExtensions: const ['zip']);
      if (f == null) return;
      final bytes = await f.readAsBytes();
      final p = DfuPackage.parse(bytes);
      fileName = f.name;
      accepted = false;
      u.selectPackage(p);
    } on DfuPackageException catch (e) {
      fileError = e.message;
      u.selectPackage(null);
    } catch (e) {
      fileError = tr('Nie udało się odczytać pliku: {0}', ['$e']);
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  DfuPreflight _preflight() {
    final r = FirmwareUpdater.readCollar();
    return DfuPreflight.check(
      connected: r.connected,
      valkorChannel: r.valkor,
      batteryPct: r.battery,
      charging: r.charging,
      historyUnsent: r.historyUnsent,
      package: u.package,
      currentFirmware: r.firmware,
      isAndroid: !kIsWeb && defaultTargetPlatform == TargetPlatform.android,
    );
  }

  Future<void> _start(DfuPreflight pf) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Wgrać {0}?', [u.package!.label])),
        content: Text(tr(
            'Obroża przełączy się w tryb aktualizacji i skasuje obecny firmware. Przesyłanie trwa kilka minut.\n\n'
            'Nie oddalaj telefonu od obroży, nie wyłączaj Bluetooth i nie zamykaj aplikacji, dopóki nie zobaczysz „Gotowe”.\n\n'
            'Jeśli przesyłanie przerwie się w połowie, obroża nie będzie działać do czasu ponownej aktualizacji '
            '(przez Bluetooth albo przez USB).')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Anuluj'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Aktualizuj'))),
        ],
      ),
    );
    if (ok == true) await u.start();
  }

  Future<void> _retryBootloader() async {
    setState(() => loading = true);
    final addr = await u.findBootloader();
    if (!mounted) return;
    setState(() => loading = false);
    if (addr == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(tr('Nie widzę obroży w trybie aktualizacji (AdaDFU / T1KE_DFU). Naprawa przez USB – patrz niżej.'))));
      return;
    }
    await u.start(targetAddress: addr);
  }

  @override
  Widget build(BuildContext context) {
    final pf = _preflight();
    final r = FirmwareUpdater.readCollar();
    final p = u.package;
    final running = u.running;
    return PopScope(
      canPop: !running,
      child: Scaffold(
        appBar: AppBar(title: Text(tr('Aktualizacja firmware'))),
        body: ListView(
          padding: EdgeInsets.fromLTRB(16, 0, 16, 32 + MediaQuery.viewPaddingOf(context).bottom),
          children: [
            if (crash != null) ...[_crashCard(), gap12],
            K9Card(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(tr('Obroża'), style: const TextStyle(color: K9.muted, fontSize: 12.5)),
                const SizedBox(height: 4),
                Text(c.deviceName ?? tr('brak zapamiętanej obroży'),
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                Text(
                  [
                    r.connected ? tr('połączona') : tr('niepołączona'),
                    if (r.firmware != null) 'Valkor Track ${r.firmware}',
                    if (r.charging) tr('ładuje się') else if (r.battery != null) tr('bateria {0}%', [r.battery!]),
                  ].join(' · '),
                  style: const TextStyle(color: K9.muted, fontSize: 13),
                ),
              ]),
            ),
            gap12,
            SectionTitle(tr('Plik aktualizacji'), icon: Icons.system_update_alt_rounded),
            OutlinedButton.icon(
              onPressed: running || loading ? null : _pick,
              icon: const Icon(Icons.folder_open_rounded),
              label: Text(p == null ? tr('Wybierz plik .zip') : tr('Wybierz inny plik')),
            ),
            const SizedBox(height: 6),
            Text(
              tr('Plik z końcówką „-bluetooth-DFU.zip” albo „.zip” z kompilacji Valkor Track. Plik .uf2 wgrywa się tylko przez USB.'),
              style: const TextStyle(color: K9.muted, fontSize: 12.5),
            ),
            if (fileError != null) ...[
              const SizedBox(height: 8),
              Text(fileError!, style: const TextStyle(color: K9.red, fontSize: 13)),
            ],
            if (p != null) ...[
              const SizedBox(height: 8),
              K9Card(
                color: K9.cardHi,
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(p.label, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 4),
                  Text('${fileName ?? ''}\n${(p.size / 1024).toStringAsFixed(0)} kB · CRC ${p.crc16.toRadixString(16)}'
                      '\nSHA-256 ${p.sha256.substring(0, 16)}…',
                      style: const TextStyle(color: K9.muted, fontSize: 12)),
                  const SizedBox(height: 4),
                  Row(children: [
                    const Icon(Icons.verified_rounded, color: K9.green, size: 16),
                    const SizedBox(width: 6),
                    Expanded(
                        child: Text(tr('Paczka sprawdzona: tylko aplikacja, dla T1000-E, suma kontrolna OK.'),
                            style: const TextStyle(fontSize: 12.5))),
                  ]),
                ]),
              ),
            ],
            gap12,
            if (u.stage == DfuStage.idle) ..._readyPart(pf),
            if (u.stage != DfuStage.idle) _progressPart(),
            gap12,
            _helpCard(),
          ],
        ),
      ),
    );
  }

  List<Widget> _readyPart(DfuPreflight pf) => [
        for (final b in pf.blockers) _line(Icons.block_rounded, K9.red, b),
        for (final w in pf.warnings) _line(Icons.warning_amber_rounded, K9.yellow, w),
        if (pf.warnings.isNotEmpty && pf.canStart)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: accepted,
            onChanged: (v) => setState(() => accepted = v ?? false),
            title: Text(tr('Rozumiem, chcę kontynuować'), style: const TextStyle(fontSize: 14)),
          ),
        const SizedBox(height: 8),
        FilledButton.icon(
          onPressed: pf.canStart && (pf.warnings.isEmpty || accepted) ? () => _start(pf) : null,
          icon: const Icon(Icons.system_update_rounded),
          label: Text(tr('Aktualizuj przez Bluetooth')),
        ),
      ];

  Widget _line(IconData i, Color col, String t) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(i, color: col, size: 18),
          const SizedBox(width: 8),
          Expanded(child: Text(t, style: const TextStyle(fontSize: 13.5))),
        ]),
      );

  String _stageText(DfuStage s) => switch (s) {
        DfuStage.idle => '',
        DfuStage.preparing => tr('Przygotowanie…'),
        DfuStage.connecting => tr('Łączę z obrożą…'),
        DfuStage.enteringDfu => tr('Obroża przechodzi w tryb aktualizacji…'),
        DfuStage.uploading => tr('Przesyłanie firmware: {0}%', [u.percent]),
        DfuStage.validating => tr('Sprawdzanie…'),
        DfuStage.reconnecting => tr('Gotowe w obroży, łączę ponownie…'),
        DfuStage.done => tr('Gotowe'),
        DfuStage.failed => tr('Aktualizacja nie powiodła się'),
        DfuStage.aborted => tr('Aktualizacja przerwana'),
      };

  Widget _progressPart() {
    final s = u.stage;
    final bad = s == DfuStage.failed || s == DfuStage.aborted;
    return K9Card(
      color: K9.cardHi,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Icon(
            s == DfuStage.done
                ? Icons.check_circle_rounded
                : bad
                    ? Icons.error_rounded
                    : Icons.system_update_rounded,
            color: s == DfuStage.done
                ? K9.green
                : bad
                    ? K9.red
                    : K9.orange,
          ),
          const SizedBox(width: 10),
          Expanded(child: Text(_stageText(s), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700))),
        ]),
        if (u.running) ...[
          const SizedBox(height: 12),
          LinearProgressIndicator(value: s == DfuStage.uploading ? u.percent / 100 : null),
          const SizedBox(height: 8),
          Text(
            s == DfuStage.uploading
                ? tr('{0} kB/s · nie oddalaj telefonu od obroży', [u.speedKbs.toStringAsFixed(1)])
                : tr('Nie oddalaj telefonu od obroży.'),
            style: const TextStyle(color: K9.muted, fontSize: 12.5),
          ),
        ],
        if (s == DfuStage.done) ...[
          const SizedBox(height: 8),
          Text(
            u.firmwareAfter != null
                ? tr('Obroża działa z firmware {0}.', [u.firmwareAfter!])
                : tr('Firmware wgrany. Jeśli obroża nie połączy się sama w ciągu minuty, stuknij „Połącz” na ekranie obroży.'),
            style: const TextStyle(fontSize: 13.5),
          ),
        ],
        if (bad) ...[
          const SizedBox(height: 8),
          if (u.error != null) Text(u.error!, style: const TextStyle(fontSize: 13)),
          const SizedBox(height: 8),
          Text(
            u.eraseStarted
                ? tr('Przesyłanie zaczęło się, więc stary firmware jest już skasowany. Obroża czeka w trybie aktualizacji – spróbuj jeszcze raz.')
                : tr('Przesyłanie się nie zaczęło – obroża ma nadal stary firmware. Możesz spróbować jeszcze raz.'),
            style: const TextStyle(fontSize: 13),
          ),
          const SizedBox(height: 10),
          FilledButton(
            onPressed: loading ? null : () => u.eraseStarted ? _retryBootloader() : u.start(),
            child: Text(tr('Spróbuj ponownie')),
          ),
          if (!u.eraseStarted)
            TextButton(
              onPressed: () async {
                u.selectPackage(u.package);
                final id = c.deviceId;
                if (id != null) await c.connect(id, name: c.deviceName);
              },
              child: Text(tr('Wróć do obroży')),
            ),
        ],
      ]),
    );
  }

  Widget _crashCard() => K9Card(
        color: K9.cardHi,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Icon(Icons.bug_report_rounded, color: K9.yellow),
            const SizedBox(width: 8),
            Expanded(
                child: Text(tr('Aplikacja zamknęła się ostatnio nieoczekiwanie'),
                    style: const TextStyle(fontWeight: FontWeight.w700))),
          ]),
          const SizedBox(height: 6),
          Text(crash!.split('\n').skip(1).take(4).join('\n'),
              style: const TextStyle(color: K9.muted, fontSize: 11.5)),
          const SizedBox(height: 6),
          Wrap(spacing: 8, children: [
            FilledButton.tonal(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: crash!));
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text(tr('Skopiowano – wklej to w rozmowie z Claude.'))));
              },
              child: Text(tr('Kopiuj szczegóły')),
            ),
            TextButton(
              onPressed: () async {
                await FirmwareUpdater.clearLastCrash();
                if (mounted) setState(() => crash = null);
              },
              child: Text(tr('Ukryj')),
            ),
          ]),
        ]),
      );

  Widget _helpCard() => K9Card(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(tr('Zanim zaczniesz'), style: const TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          Text(
            tr('• Pobierz historię z obroży – pozycje zapisane w obroży zginą.\n'
                '• Najlepiej połóż obrożę na ładowarce.\n'
                '• Telefon trzymaj blisko obroży (do 1 m). Nie blokuj ekranu i nie wychodź z aplikacji, dopóki nie zobaczysz „Gotowe”.\n'
                '• Gdy coś pójdzie nie tak, obroża czeka w trybie aktualizacji (AdaDFU / T1KE_DFU) i można spróbować ponownie. '
                'Gdy nie jest widoczna, naprawa jest przez USB: plik .uf2 przez przejściówkę OTG albo komputer.'),
            style: const TextStyle(color: K9.muted, fontSize: 12.5, height: 1.4),
          ),
        ]),
      );
}
