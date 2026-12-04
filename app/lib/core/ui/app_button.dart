import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:macos_ui/macos_ui.dart';

import 'brand.dart';

/// The app's push button. Secondary buttons are macos_ui's own; primary buttons are ink with white text
/// (in dark mode the light paper variant with ink text), not the accent: a red button reads as "delete"
/// and would clash with "Failed". macos_ui colours primary buttons only from its fixed accent list, hence this.
/// Same parameters as [PushButton], so call sites only change the name.
class AppButton extends StatefulWidget {
  const AppButton({super.key, required this.controlSize, required this.child, this.onPressed, this.secondary = false});

  final ControlSize controlSize;
  final Widget child;
  final VoidCallback? onPressed;
  final bool secondary;

  bool get enabled => onPressed != null;

  /// Fill and text colour of a primary button.
  static (Color, Color) primaryColors(bool dark) =>
      dark ? (Brand.paper, Brand.ink) : (Brand.ink, CupertinoColors.white);

  @override
  State<AppButton> createState() => _AppButtonState();
}

class _AppButtonState extends State<AppButton> {
  bool _down = false;
  bool _hover = false;
  bool _focus = false;

  @override
  Widget build(BuildContext context) {
    if (widget.secondary) {
      return PushButton(
        controlSize: widget.controlSize,
        secondary: true,
        onPressed: widget.onPressed,
        child: widget.child,
      );
    }
    final theme = MacosTheme.of(context);
    final (fill, text) = AppButton.primaryColors(theme.brightness.isDark);
    final enabled = widget.enabled;
    final size = widget.controlSize;
    final bg = !enabled
        ? fill.withValues(alpha: 0.35)
        : _down
        ? Color.lerp(fill, text, 0.18)!
        : _hover
        ? Color.lerp(fill, text, 0.08)!
        : fill;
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
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: enabled ? () => setState(() => _down = false) : null,
          onTapUp: enabled ? (_) => setState(() => _down = false) : null,
          onTap: widget.onPressed,
          child: ConstrainedBox(
            constraints: size.constraints,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: bg,
                borderRadius: size.borderRadius,
                // the focus ring is the accent (vermilion)
                border: _focus ? Border.all(color: Brand.vermilion, width: 2) : null,
              ),
              child: Padding(
                padding: size.padding,
                child: Align(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: DefaultTextStyle(
                    style: size.textStyle(
                      theme.typography.body.copyWith(color: enabled ? text : text.withValues(alpha: 0.6)),
                    ),
                    child: widget.child,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
