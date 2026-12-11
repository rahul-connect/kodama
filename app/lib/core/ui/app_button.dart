import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:macos_ui/macos_ui.dart';

import 'brand.dart';
import 'near_tooltip.dart';

/// One button system for the whole app (docs/brand/BRAND.md):
/// - **primary** ([AppButton]): ink filled, white text (paper with ink text in dark mode). Never the accent:
///   a red button reads as "delete" and would clash with "Failed".
/// - **secondary** ([AppButton] with `secondary: true`): subtle, bordered, no fill until hovered.
/// - **tertiary** ([TextBtn]: text only; [IconBtn]: an icon with a tooltip).
/// All share the heights below, the hover and pressed states and the vermilion focus ring.
class Btn {
  static double height(ControlSize s) => switch (s) {
        ControlSize.mini => 20,
        ControlSize.small => 24,
        ControlSize.regular => 28,
        ControlSize.large => 32,
      };

  static double padX(ControlSize s) => s == ControlSize.small || s == ControlSize.mini ? 8 : 12;
  static double iconSize(ControlSize s) => s == ControlSize.small || s == ControlSize.mini ? 13 : 15;
  static const radius = BorderRadius.all(Radius.circular(6));
}

/// The app's push button (primary unless [secondary]). Same parameters as macos_ui's PushButton plus an [icon].
class AppButton extends StatelessWidget {
  const AppButton({
    super.key,
    required this.controlSize,
    required this.child,
    this.onPressed,
    this.secondary = false,
    this.icon,
  });

  final ControlSize controlSize;
  final Widget child;
  final VoidCallback? onPressed;
  final bool secondary;

  /// A leading icon (e.g. a pencil for Fix, a play triangle for ▶ Dub).
  final IconData? icon;

  bool get enabled => onPressed != null;

  /// Fill and text colour of a primary button.
  static (Color, Color) primaryColors(bool dark) =>
      dark ? (Brand.paper, Brand.ink) : (Brand.ink, CupertinoColors.white);

  @override
  Widget build(BuildContext context) {
    final dark = MacosTheme.of(context).brightness.isDark;
    final (fill, onFill) = primaryColors(dark);
    final strong = Brand.strong(context);
    return _Pressable(
      onPressed: onPressed,
      builder: (hover, down, focus) {
        final enabled = onPressed != null;
        final Color bg;
        final Color fg;
        Border? border;
        if (secondary) {
          bg = !enabled
              ? const Color(0x00000000)
              : strong.withValues(alpha: down ? 0.12 : hover ? 0.06 : 0.0);
          fg = enabled ? strong : strong.withValues(alpha: 0.4);
          border = Border.all(color: strong.withValues(alpha: enabled ? (dark ? 0.42 : 0.22) : 0.1)); // light borders on dark
        } else {
          bg = !enabled
              ? fill.withValues(alpha: 0.35)
              : down
              ? Color.lerp(fill, onFill, 0.18)!
              : hover
              ? Color.lerp(fill, onFill, 0.08)!
              : fill;
          fg = enabled ? onFill : onFill.withValues(alpha: 0.6);
        }
        if (focus) border = Border.all(color: Brand.vermilion, width: 2);
        return _Body(size: controlSize, bg: bg, fg: fg, border: border, icon: icon, child: child);
      },
    );
  }
}

/// Tertiary: text only (a link-like action, e.g. "Details", "Show log").
class TextBtn extends StatelessWidget {
  const TextBtn({super.key, required this.label, this.onPressed, this.icon, this.controlSize = ControlSize.small});

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final ControlSize controlSize;

  @override
  Widget build(BuildContext context) {
    final strong = Brand.strong(context);
    return _Pressable(
      onPressed: onPressed,
      builder: (hover, down, focus) => _Body(
        size: controlSize,
        bg: strong.withValues(alpha: onPressed == null ? 0 : down ? 0.1 : hover ? 0.05 : 0),
        fg: onPressed == null ? strong.withValues(alpha: 0.4) : strong.withValues(alpha: hover ? 1 : 0.8),
        border: focus ? Border.all(color: Brand.vermilion, width: 2) : null,
        icon: icon,
        tight: true,
        child: Text(label),
      ),
    );
  }
}

/// Tertiary: an icon only, always with a tooltip (which is also its accessibility label).
class IconBtn extends StatelessWidget {
  const IconBtn({
    super.key,
    required this.icon,
    required this.tooltip,
    this.onPressed,
    this.controlSize = ControlSize.regular,
    this.selected = false,
    this.color,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final ControlSize controlSize;

  /// On (e.g. the side panel is shown): a light fill.
  final bool selected;

  /// The icon's colour (default: the text colour); e.g. white over the video.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final strong = color ?? Brand.strong(context);
    final h = Btn.height(controlSize);
    return NearTooltip(
      message: tooltip,
      child: Semantics(
        label: tooltip,
        child: _Pressable(
          onPressed: onPressed,
          builder: (hover, down, focus) => Container(
            width: h,
            height: h,
            decoration: BoxDecoration(
              color: strong.withValues(alpha: onPressed == null ? 0 : down ? 0.16 : selected ? 0.12 : hover ? 0.07 : 0),
              borderRadius: Btn.radius,
              border: focus ? Border.all(color: Brand.vermilion, width: 2) : null,
            ),
            alignment: Alignment.center,
            child: Icon(icon, size: Btn.iconSize(controlSize) + 2,
                color: onPressed == null ? strong.withValues(alpha: 0.35) : strong),
          ),
        ),
      ),
    );
  }
}

/// A compact menu button: an icon and the current choice; the choices open in a menu
/// (audio track with a speaker icon, subtitles with a captions icon, chapters, filters).
class MenuPick<T> extends StatelessWidget {
  const MenuPick({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.items,
    required this.onChanged,
    this.value,
    this.label,
    this.color,
    this.maxLabel = 22,
  });

  /// Longer labels are shortened with "…" (the menu itself shows the whole choice).
  final int maxLabel;

  final IconData icon;
  final String tooltip;
  final Map<T, String> items;
  final T? value;
  final ValueChanged<T> onChanged;

  /// Shown next to the icon (default: the current choice).
  final String? label;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final strong = color ?? Brand.strong(context);
    final text = label ?? items[value] ?? '';
    return NearTooltip(
      message: tooltip,
      child: MacosPulldownButton(
        icon: icon,
        title: null,
        items: [
          for (final e in items.entries)
            MacosPulldownMenuItem(
              key: ValueKey('menu-item-${e.key}'),
              title: Text('${e.key == value ? '✓  ' : '    '}${_short(e.value, 40)}'),
              onTap: () => onChanged(e.key),
            ),
        ],
      ).withLabel(_short(text, maxLabel), strong, context),
    );
  }
}

extension on MacosPulldownButton {
  /// macos_ui's pulldown shows only the icon; the current choice goes next to it.
  Widget withLabel(String text, Color color, BuildContext context) {
    if (text.isEmpty) return this;
    final t = MacosTheme.of(context).typography;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      this,
      const SizedBox(width: 2),
      Flexible(child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.caption1.copyWith(color: color))),
    ]);
  }
}

String _short(String s, int n) => s.length <= n ? s : '${s.substring(0, n - 1)}…';

/// Hover / pressed / keyboard focus for every button kind; Enter and Space activate.
class _Pressable extends StatefulWidget {
  const _Pressable({required this.onPressed, required this.builder});

  final VoidCallback? onPressed;
  final Widget Function(bool hover, bool down, bool focus) builder;

  @override
  State<_Pressable> createState() => _PressableState();
}

class _PressableState extends State<_Pressable> {
  bool _down = false, _hover = false, _focus = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    return Semantics(
      button: true,
      enabled: enabled,
      child: FocusableActionDetector(
        enabled: enabled,
        mouseCursor: SystemMouseCursors.basic,
        onShowFocusHighlight: (v) => setState(() => _focus = v),
        onShowHoverHighlight: (v) => setState(() => _hover = v),
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onPressed?.call())},
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: enabled ? () => setState(() => _down = false) : null,
          onTapUp: enabled ? (_) => setState(() => _down = false) : null,
          onTap: widget.onPressed,
          child: widget.builder(_hover && enabled, _down, _focus),
        ),
      ),
    );
  }
}

class _Body extends StatelessWidget {
  const _Body({
    required this.size,
    required this.bg,
    required this.fg,
    required this.child,
    this.border,
    this.icon,
    this.tight = false,
  });

  final ControlSize size;
  final Color bg, fg;
  final Border? border;
  final IconData? icon;
  final Widget child;
  final bool tight;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final style = (size == ControlSize.small || size == ControlSize.mini ? t.caption1 : t.body)
        .copyWith(color: fg, fontWeight: FontWeight.w500, height: 1.1);
    return Container(
      height: Btn.height(size),
      padding: EdgeInsets.symmetric(horizontal: tight ? 6 : Btn.padX(size)),
      decoration: BoxDecoration(color: bg, borderRadius: Btn.radius, border: border),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (icon != null) ...[Icon(icon, size: Btn.iconSize(size), color: fg), const SizedBox(width: 5)],
        Flexible(child: DefaultTextStyle(style: style, maxLines: 1, overflow: TextOverflow.ellipsis, child: child)),
      ]),
    );
  }
}
