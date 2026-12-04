import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

/// A check box with its label; the whole row is clickable. Drawn here (not macos_ui's
/// MacosCheckbox) so the checked state is plain in light and dark mode and the box keeps its size
/// in any row.
class TickBox extends StatelessWidget {
  const TickBox({super.key, required this.value, required this.onChanged, this.label, this.semanticLabel});

  final bool value;
  final ValueChanged<bool>? onChanged;
  final Widget? label;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final dark = theme.brightness.isDark;
    final enabled = onChanged != null;
    final accent = (dark ? const Color(0xFFF3ECE2) : const Color(0xFF141A28)).withValues(alpha: enabled ? 1 : 0.4); // ink / paper, like primary buttons
    final box = Container(
      width: 16,
      height: 16,
      decoration: BoxDecoration(
        color: value ? accent : (dark ? const Color(0x1FFFFFFF) : const Color(0xFFFFFFFF)),
        border: value ? null : Border.all(color: dark ? const Color(0x73FFFFFF) : const Color(0x59000000)),
        borderRadius: BorderRadius.circular(4),
      ),
      child: value ? MacosIcon(CupertinoIcons.checkmark_alt, size: 13, color: dark ? const Color(0xFF141A28) : CupertinoColors.white) : null,
    );
    return Semantics(
      checked: value,
      enabled: enabled,
      label: semanticLabel,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? () => onChanged!(!value) : null,
          child: Opacity(
            opacity: enabled ? 1 : 0.55,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              box,
              if (label != null) ...[const SizedBox(width: 8), Flexible(child: label!)],
            ]),
          ),
        ),
      ),
    );
  }
}
