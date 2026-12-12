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

  // ------------------------------------------------------------------ design tokens
  // Every colour that differs between light and dark comes from here. The light values are exactly what the app
  // used before the dark theme (the system colours' light variants); dark values are tuned for ink (WCAG AA on cards).
  /// Set by [BrandBrightness] (the app's builder) from the theme in use: System follows macOS, or the user's choice.
  static bool isDark = false;

  static Color _t(Color light, Color dark) => isDark ? dark : light;

  /// Surfaces (dark): window background, the sidebar a little darker, cards a little lighter, borders lighter again.
  static const darkCanvas = ink;
  static const darkSidebar = Color(0xFF0E1320);
  static const darkCard = inkRaised;
  static const darkBorder = Color(0xFF2F3850);
  static const darkText = paper;
  static const darkSecondary = Color(0xFFA9B0BF);

  /// Grey text and icons for normal states (secondary text).
  static Color get grey => _t(const Color(0xFF8E8E93), darkSecondary);

  /// Thin borders and dividers.
  static Color get border => _t(const Color(0x1F000000), darkBorder);

  /// Text fields: macos_ui's own look in light; on dark a field a little darker than the window with a light border,
  /// and a placeholder that can be read (macos_ui's is 25 % white).
  static BoxDecoration get field => isDark
      ? BoxDecoration(color: darkSidebar, border: Border.all(color: darkBorder), borderRadius: BorderRadius.circular(7))
      : kDefaultRoundedBorderDecoration;
  static TextStyle get placeholder => TextStyle(
      fontWeight: FontWeight.w400, color: isDark ? const Color(0xFF8C93A3) : CupertinoColors.placeholderText);

  // macos_ui's own accent (popup highlights, dialog buttons, switches) is graphite: neutral, never red.
  static MacosThemeData light() =>
      MacosThemeData.light(accentColor: AccentColor.graphite).copyWith(primaryColor: vermilion);

  /// v1.0.8: what macos_ui paints behind the window's content while a menu, popup or dialog is open (it turns the
  /// see-through window background off then). The macOS dark window grey, so nothing behind a menu changes colour;
  /// it was navy, and the whole window turned navy until the menu closed. Cards and selection stay navy.
  static const darkWindow = Color(0xFF282828);

  static MacosThemeData dark() {
    final base = MacosThemeData.dark(accentColor: AccentColor.graphite);
    return base.copyWith(
      primaryColor: vermilion,
      canvasColor: darkWindow,
      dividerColor: darkBorder,
      typography: MacosTypography(color: darkText),
      iconTheme: base.iconTheme.copyWith(color: darkSecondary),
      tooltipTheme: base.tooltipTheme.copyWith(
          decoration: BoxDecoration(color: darkCard, borderRadius: BorderRadius.circular(4),
              border: Border.all(color: darkBorder)),
          textStyle: const TextStyle(fontSize: 11, color: darkText)),
    );
  }

  /// The selected sidebar item: a subtle vermilion tint (opaque, so macos_ui picks dark text on light, light on dark).
  static const sidebarTint = CupertinoDynamicColor.withBrightness(color: Color(0xFFF6DDD7), darkColor: Color(0xFF4A2A26));

  /// Neutral text for normal states (signed in, saved, works).
  static const okText = CupertinoColors.secondaryLabel;

  /// Neutral "this item" emphasis (current line, selected card): ink in light, paper in dark.
  static Color strong(BuildContext context) => MacosTheme.of(context).brightness.isDark ? paper : ink;

  /// Warnings: orange with an icon.
  static Color get warning => _t(const Color(0xFFFF9500), const Color(0xFFFFB45C));

  /// Warning TEXT: a darker orange in light so it passes WCAG AA (≥ 4.5) on the window and card greys; badges,
  /// icons and marks keep [warning].
  static Color get warningText => _t(const Color(0xFF9E5200), const Color(0xFFFFB45C));

  /// Colour rules: blue = working (Dubbing, Waiting), grey = done / nothing to report, green = only the engine's
  /// running dot, orange = warning, red = error / failed, vermilion = brand only (mark, selection, progress bar).
  static Color get engineGreen => _t(const Color(0xFF34C759), const Color(0xFF6AD997));
  static Color get working => _t(const Color(0xFF007AFF), const Color(0xFF82BCFF));

  /// A card's background (job tiles, line rows).
  static Color card(BuildContext context) =>
      MacosTheme.of(context).brightness.isDark ? darkCard : const Color(0xFFF7F4EF);

  /// Errors: red, always with [errorIcon] and words.
  static Color get error => _t(const Color(0xFFFF3B30), const Color(0xFFFF8D85));
  static const errorIcon = CupertinoIcons.exclamationmark_triangle_fill;
}

/// Puts the theme's brightness where everything below reads it: [Brand.isDark] (tokens), `MediaQuery`'s platform
/// brightness and the Cupertino theme (so system colours resolve to the app's choice, not only macOS's). When the
/// brightness changes (Settings → Appearance, or macOS with System) every widget below is rebuilt, also those that
/// read a token without depending on the theme.
class BrandBrightness extends StatefulWidget {
  const BrandBrightness({super.key, required this.child});

  final Widget child;

  /// Called after each brightness change (main.dart hands it to the native window).
  static void Function(bool dark)? onChange;

  @override
  State<BrandBrightness> createState() => _BrandBrightnessState();
}

class _BrandBrightnessState extends State<BrandBrightness> {
  Brightness? _last;

  static void _rebuild(Element e) {
    e.markNeedsBuild();
    e.visitChildren(_rebuild);
  }

  @override
  Widget build(BuildContext context) {
    final b = MacosTheme.of(context).brightness;
    Brand.isDark = b.isDark;
    if (_last != null && _last != b) (context as Element).visitChildren(_rebuild);
    if (_last != b) {
      final dark = b.isDark;
      WidgetsBinding.instance.addPostFrameCallback((_) => BrandBrightness.onChange?.call(dark));
    }
    _last = b;
    return MediaQuery(
      data: MediaQuery.of(context).copyWith(platformBrightness: b),
      child: CupertinoTheme(data: CupertinoThemeData(brightness: b), child: widget.child),
    );
  }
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
        Padding(
          padding: const EdgeInsets.only(top: 1, right: 6),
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
      SizedBox.square(
          dimension: size,
          // on dark: the echo of the master icon (vermilion on ink); small sizes get the stronger echo of the small icon
          child: CustomPaint(painter: _MarkPainter(Brand.isDark && size <= 32 ? const Color(0x99E5482D) : Brand.echo)));
}

class _MarkPainter extends CustomPainter {
  _MarkPainter(this.echo);

  final Color echo;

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
        stroke(echo));
  }

  @override
  bool shouldRepaint(covariant _MarkPainter oldDelegate) => oldDelegate.echo != echo;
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
      Flexible(child: Text(text, style: s.copyWith(color: Brand.warningText))),
    ]);
  }
}
