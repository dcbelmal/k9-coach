// Ekran „Obroża GPS” (0.29.0): przełącznik trybu trackera i karty trackerów.
//
// 1 tracker · Bluetooth – jedna karta trackera psa.
// 2 trackery · LoRa – karta trackera przy telefonie, wskaźnik radia LoRa
// i karta trackera psa. Styl: czarne tło, ciemne karty, pomarańczowe akcenty,
// zielone statusy aktywne, czerwone ostrzeżenia.
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../collar/collar_link.dart';
import '../dogs/dog_profiles.dart';
import '../l10n/l10n.dart';
import '../theme.dart';
import '../widgets/common.dart';

Color levelColor(IndicatorLevel l) => switch (l) {
      IndicatorLevel.ok => K9.green,
      IndicatorLevel.warn => K9.yellow,
      IndicatorLevel.bad => K9.red,
      IndicatorLevel.na => K9.muted,
    };

String _age(double? s) {
  if (s == null) return tr('brak pozycji');
  final v = s < 0 ? 0 : s.round();
  if (v < 60) return tr('{0} s temu', [v]);
  if (v < 3600) return tr('{0} min temu', [v ~/ 60]);
  return tr('{0} godz. temu', [v ~/ 3600]);
}

String _battery(int? b) => b == null ? tr('Bateria: brak danych') : (b > 100 ? tr('Zasilanie z kabla') : tr('Bateria {0}%', [b]));

/// Przełącznik „Tryb trackera”: 1 tracker · Bluetooth / 2 trackery · LoRa.
class TrackerSetupToggle extends StatelessWidget {
  final TrackerSetup value;
  final ValueChanged<TrackerSetup> onChanged;

  /// Trwa trening – przełącznik wyszarzony (źródło pozycji psa się nie zmienia).
  final bool locked;
  const TrackerSetupToggle({super.key, required this.value, required this.onChanged, this.locked = false});

  @override
  Widget build(BuildContext context) {
    Widget seg(TrackerSetup s) {
      final on = s == value;
      return Expanded(
        child: Semantics(
          button: true,
          selected: on,
          child: InkWell(
            key: ValueKey('setup-${s.name}'),
            borderRadius: BorderRadius.circular(14),
            onTap: () => onChanged(s),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 6),
              decoration: BoxDecoration(
                color: on ? (locked ? K9.orange.withValues(alpha: 0.45) : K9.orange) : Colors.transparent,
                borderRadius: BorderRadius.circular(14),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(s.label,
                    maxLines: 1,
                    style: TextStyle(
                        color: on ? Colors.black : K9.text, fontWeight: on ? FontWeight.w700 : FontWeight.w500, fontSize: 14.5)),
              ),
            ),
          ),
        ),
      );
    }

    return K9Card(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(tr('Tryb trackera'), style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(17),
            border: Border.all(color: K9.text.withValues(alpha: 0.85), width: 1.2),
          ),
          child: Row(children: [seg(TrackerSetup.bluetooth), seg(TrackerSetup.lora)]),
        ),
        if (locked) ...[
          const SizedBox(height: 8),
          Text(tr('Trwa trening – tryb zmienisz po jego zakończeniu.'), style: const TextStyle(color: K9.muted, fontSize: 12)),
        ],
      ]),
    );
  }
}

/// Ikona obroży z zawieszką (jak na grafikach referencyjnych).
class CollarGlyph extends StatelessWidget {
  final double size;
  const CollarGlyph({super.key, this.size = 64});

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: const Color(0xFF16351F), borderRadius: BorderRadius.circular(size * 0.28)),
        child: CustomPaint(painter: _CollarPainter()),
      );
}

class _CollarPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final p = Paint()
      ..color = K9.text
      ..style = PaintingStyle.stroke
      ..strokeWidth = w * 0.045
      ..strokeCap = StrokeCap.round;
    final c = Offset(w / 2, w * 0.44);
    canvas.drawOval(Rect.fromCenter(center: c, width: w * 0.56, height: w * 0.26), p);
    canvas.drawOval(Rect.fromCenter(center: c.translate(0, w * 0.06), width: w * 0.56, height: w * 0.26), p);
    canvas.drawLine(Offset(w / 2, w * 0.63), Offset(w / 2, w * 0.68), p);
    canvas.drawCircle(Offset(w / 2, w * 0.74), w * 0.065, p);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _BadgeIcon extends StatelessWidget {
  final IconData icon;
  const _BadgeIcon(this.icon);
  @override
  Widget build(BuildContext context) => Container(
        width: 46,
        height: 46,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(13),
          border: Border.all(color: K9.text.withValues(alpha: 0.9), width: 1.3),
        ),
        child: Icon(icon, color: K9.text, size: 24),
      );
}

/// Linia statusu z kolorową kropką.
class StatusDotLine extends StatelessWidget {
  final StatusLine line;
  const StatusDotLine(this.line, {super.key});
  @override
  Widget build(BuildContext context) {
    final color = levelColor(line.level);
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Container(width: 9, height: 9, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
      ),
      const SizedBox(width: 8),
      Expanded(
        child: Text(line.text,
            style: TextStyle(
                color: line.level == IndicatorLevel.na ? K9.muted : color, fontSize: 14, fontWeight: FontWeight.w600)),
      ),
    ]);
  }
}

class _TrackerCard extends StatelessWidget {
  final String title, device;
  final List<StatusLine> statuses;
  final List<String> details;
  final IconData badge;
  final Widget? footer;
  const _TrackerCard(
      {super.key,
      required this.title,
      required this.device,
      required this.statuses,
      required this.details,
      required this.badge,
      this.footer});

  @override
  Widget build(BuildContext context) => K9Card(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const CollarGlyph(),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 17.5)),
                const SizedBox(height: 2),
                Text(device, style: const TextStyle(color: K9.muted, fontSize: 14.5)),
                const SizedBox(height: 6),
                for (final s in statuses) Padding(padding: const EdgeInsets.only(bottom: 3), child: StatusDotLine(s)),
                for (final d in details)
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Text(d, style: const TextStyle(color: K9.muted, fontSize: 13.5)),
                  ),
              ]),
            ),
            const SizedBox(width: 8),
            _BadgeIcon(badge),
          ]),
          ?footer,
        ]),
      );
}

/// Graficzny wskaźnik komunikacji radiowej między kartami (tryb LoRa).
class LoraLinkIndicator extends StatelessWidget {
  final StatusLine status;
  const LoraLinkIndicator(this.status, {super.key});

  @override
  Widget build(BuildContext context) {
    final color = switch (status.level) {
      IndicatorLevel.ok => K9.orange,
      IndicatorLevel.warn => K9.yellow,
      IndicatorLevel.bad => K9.red,
      IndicatorLevel.na => K9.faint,
    };
    Widget waves(double angle) => Transform.rotate(angle: angle, child: Icon(Icons.wifi_rounded, color: color, size: 26));
    final line = Expanded(child: Container(height: 1.2, margin: const EdgeInsets.symmetric(horizontal: 10), color: color.withValues(alpha: 0.6)));
    return Semantics(
      label: status.text,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 40),
        child: Row(children: [
          line,
          waves(-math.pi / 2),
          const SizedBox(width: 6),
          Text(tr('LoRa'), style: TextStyle(color: status.level == IndicatorLevel.na ? K9.muted : K9.text, fontSize: 17)),
          const SizedBox(width: 6),
          waves(math.pi / 2),
          line,
        ]),
      ),
    );
  }
}

/// Karty trackerów zależne od wybranego trybu.
class TrackerCards extends StatelessWidget {
  final CollarLink c;
  final DateTime now;

  /// Dodatkowe przyciski pod kartą trackera psa (np. przypisanie trackera).
  final VoidCallback? onAssignConnected;
  const TrackerCards(this.c, {super.key, required this.now, this.onAssignConnected});

  String get _dogName {
    final n = DogProfiles.instance.peek(CollarLink.activeDog())?.name;
    return (n == null || n.isEmpty) ? tr('psa') : n;
  }

  String _signal(CollarNode? n) {
    if (n == null || (n.rssi == null && n.snr == null)) return tr('Sygnał LoRa: niedostępny');
    final q = LoraSignal.of(n.rssi, n.snr);
    final parts = [
      if (n.rssi != null) 'RSSI ${n.rssi} dBm',
      if (n.snr != null) 'SNR ${n.snr!.toStringAsFixed(1).replaceAll('.', ',')} dB',
      if (q != null) q.label,
    ];
    return '${tr('Sygnał LoRa')}: ${parts.join(' · ')}';
  }

  @override
  Widget build(BuildContext context) {
    final me = c.myNode == null ? null : c.nodes[c.myNode];
    final connectedName = c.deviceName ?? me?.name ?? tr('SenseCAP T1000-E');
    final gps = TrackerStatus.gps(c, now: now);
    final posAge = _age(TrackerStatus.lastPositionAgeSec(c, now: now));
    if (c.setup == TrackerSetup.bluetooth) {
      final mismatch = c.dogNode != c.myNode && c.myNode != null;
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _TrackerCard(
          key: const ValueKey('card-bt-dog'),
          title: tr('Tracker {0}', [_dogName]),
          device: connectedName,
          badge: Icons.bluetooth_rounded,
          statuses: [TrackerStatus.bluetooth(c, now: now), if (!mismatch) gps],
          details: [
            if (mismatch)
              tr('Ten tracker nie jest przypisany do psa {0}.', [_dogName])
            else
              '${_battery(TrackerStatus.dogBattery(c))} · ${tr('ostatnia pozycja {0}', [posAge])}',
          ],
          footer: mismatch && onAssignConnected != null
              ? Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: FilledButton.tonal(onPressed: onAssignConnected, child: Text(tr('Przypisz ten tracker do psa {0}', [_dogName]))),
                )
              : null,
        ),
      ]);
    }
    final dn = c.dogNode;
    final dog = dn == null || dn == c.myNode ? null : c.nodes[dn];
    final lora = TrackerStatus.lora(c, now: now);
    final rb = TrackerStatus.receiverBattery(c);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _TrackerCard(
        key: const ValueKey('card-lora-receiver'),
        title: tr('Tracker przy telefonie'),
        device: me?.name ?? connectedName,
        badge: Icons.bluetooth_rounded,
        statuses: [TrackerStatus.bluetooth(c, now: now)],
        details: [_battery(rb)],
      ),
      LoraLinkIndicator(lora),
      _TrackerCard(
        key: const ValueKey('card-lora-dog'),
        title: tr('Tracker {0}', [_dogName]),
        device: dog?.name ?? tr('nie wybrano – wybierz z listy poniżej'),
        badge: Icons.settings_input_antenna_rounded,
        statuses: [lora, if (dog != null) gps],
        details: dog == null
            ? const []
            : [
                '${_battery(dog.battery)} · ${tr('ostatnia pozycja {0}', [posAge])}',
                _signal(dog),
              ],
      ),
    ]);
  }
}
