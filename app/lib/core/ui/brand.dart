import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

/// Kodama's brand (docs/brand/BRAND.md): ink and vermilion.
/// - Primary buttons are ink ([AppButton] in app_button.dart), not vermilion: red reads as "delete".
/// - Vermilion only as an accent: the mark, the selected sidebar item (icon + a subtle tint), progress bars,
///   focus rings and the drop zone while dragging.
/// - Normal / OK states are neutral: grey text with a small check ([OkLine]), neutral badges.
/// - Colour only for problems: [warning] orange, [error] red, always with an icon and words.
abstract final class Brand {
  static const name = 'Kodama';
  static const descriptor = 'Emotion-aware video dubbing';
  static const tagline = 'Different language. Same emotion.';

  static const ink = Color(0xFF141A28);
  static const vermilion = Color(0xFFE5482D);
  static const echo = Color(0x73E5482D); // vermilion at 45 %
  static const paper = Color(0xFFF3ECE2);
  static const inkRaised = Color(0xFF1E2537); // cards on ink

  // macos_ui's own accent (popup highlights, dialog buttons, switches) is graphite: neutral, never red.
  static MacosThemeData light() =>
      MacosThemeData.light(accentColor: AccentColor.graphite).copyWith(primaryColor: vermilion);

  static MacosThemeData dark() =>
      MacosThemeData.dark(accentColor: AccentColor.graphite).copyWith(primaryColor: vermilion, canvasColor: ink);

  /// The selected sidebar item: a subtle vermilion tint (opaque, so macos_ui picks dark text on light, light on dark).
  static const sidebarTint = CupertinoDynamicColor.withBrightness(color: Color(0xFFF6DDD7), darkColor: Color(0xFF4A2A26));

  /// Neutral text for normal states (signed in, saved, works).
  static const okText = CupertinoColors.secondaryLabel;

  /// Neutral "this item" emphasis (current line, selected card): ink in light, paper in dark.
  static Color strong(BuildContext context) => MacosTheme.of(context).brightness.isDark ? paper : ink;

  /// Warnings: orange with an icon.
  static const warning = CupertinoColors.systemOrange;

  /// Colour rules: blue = working (Dubbing, Waiting), grey = done / nothing to report, green = only the engine's
  /// running dot, orange = warning, red = error / failed, vermilion = brand only (mark, selection, progress bar).
  static const engineGreen = CupertinoColors.systemGreen;
  static const working = CupertinoColors.systemBlue;

  /// A card's background (job tiles, line rows).
  static Color card(BuildContext context) =>
      MacosTheme.of(context).brightness.isDark ? inkRaised : const Color(0xFFF7F4EF);

  /// Errors: the system red, always with [errorIcon] and words.
  static const error = CupertinoColors.systemRed;
  static const errorIcon = CupertinoIcons.exclamationmark_triangle_fill;
}

/// One error line: ⚠ icon + text (not colour alone).
class ErrorLine extends StatelessWidget {
  const ErrorLine(this.text, {super.key, this.style});

  final String text;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final s = style ?? MacosTheme.of(context).typography.caption1;
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.only(top: 1, right: 4),
        child: MacosIcon(Brand.errorIcon, color: Brand.error, size: (s.fontSize ?? 12) - 1),
      ),
      Expanded(child: Text(text, style: s.copyWith(color: Brand.error))),
    ]);
  }
}

/// A boxed error: ⚠ + "what happened" (bold) + "What to do: …".
class ErrorPanel extends StatelessWidget {
  const ErrorPanel({super.key, required this.message, this.action = '', this.children = const []});

  final String message;
  final String action;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: Brand.error.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Brand.error.withValues(alpha: 0.35)),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Padding(
          padding: EdgeInsets.only(top: 1, right: 6),
          child: MacosIcon(Brand.errorIcon, color: Brand.error, size: 14),
        ),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (children.isEmpty) Text(message, style: t.body.copyWith(fontWeight: FontWeight.w600)),
            ...children,
            if (action.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text('What to do: $action', style: t.body),
            ],
          ]),
        ),
      ]),
    );
  }
}

/// The mark (two arcs: the voice and its echo), drawn so it is crisp at any size. Same geometry as
/// docs/brand/kodama-mark.svg (viewBox 96 96 320 320).
class KodamaMark extends StatelessWidget {
  const KodamaMark({super.key, this.size = 64});

  final double size;

  @override
  Widget build(BuildContext context) =>
      SizedBox.square(dimension: size, child: CustomPaint(painter: _MarkPainter()));
}

class _MarkPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final k = size.width / 320;
    Offset p(double x, double y) => Offset((x - 96) * k, (y - 96) * k);
    Paint stroke(Color c) => Paint()
      ..color = c
      ..style = PaintingStyle.stroke
      ..strokeWidth = 40 * k
      ..strokeCap = StrokeCap.round;
    canvas.drawPath(
        Path()
          ..moveTo(p(128, 384).dx, p(128, 384).dy)
          ..quadraticBezierTo(p(128, 128).dx, p(128, 128).dy, p(384, 128).dx, p(384, 128).dy),
        stroke(Brand.vermilion));
    canvas.drawPath(
        Path()
          ..moveTo(p(199, 378).dx, p(199, 378).dy)
          ..quadraticBezierTo(p(351, 351).dx, p(351, 351).dy, p(378, 199).dx, p(378, 199).dy),
        stroke(Brand.echo));
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// A normal / OK state: a small grey check + grey text (colour is kept for problems).
class OkLine extends StatelessWidget {
  const OkLine(this.text, {super.key, this.style});

  final String text;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final s = style ?? MacosTheme.of(context).typography.caption1;
    final c = CupertinoDynamicColor.resolve(Brand.okText, context);
    return Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.only(top: 1, right: 4),
        child: MacosIcon(CupertinoIcons.checkmark_alt, color: c, size: (s.fontSize ?? 12) + 1),
      ),
      Flexible(child: Text(text, style: s.copyWith(color: c))),
    ]);
  }
}

/// A warning: ⚠ in orange + the text (problems get colour, always with an icon).
class WarningLine extends StatelessWidget {
  const WarningLine(this.text, {super.key, this.style});

  final String text;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final s = style ?? MacosTheme.of(context).typography.caption1;
    return Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.only(top: 1, right: 4),
        child: MacosIcon(Brand.errorIcon, color: Brand.warning, size: (s.fontSize ?? 12) - 1),
      ),
      Flexible(child: Text(text, style: s.copyWith(color: Brand.warning))),
    ]);
  }
}
