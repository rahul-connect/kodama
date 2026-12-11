import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/prefs/app_prefs.dart';
import '../../../core/ui/brand.dart';

/// Settings → General → Appearance: System (default) / Light / Dark as one segmented control with icons.
/// Applies at once (`main.dart` themeMode), is remembered (pref `appearance`), System follows macOS live.
class AppearancePicker extends ConsumerWidget {
  const AppearancePicker({super.key});

  static const options = [
    ('system', 'System', CupertinoIcons.circle_lefthalf_fill),
    ('light', 'Light', CupertinoIcons.sun_max),
    ('dark', 'Dark', CupertinoIcons.moon),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final value = ref.watch(prefsProvider.select((p) => p.appearance));
    final theme = MacosTheme.of(context);
    final dark = theme.brightness.isDark;
    final strong = Brand.strong(context);
    return Container(
      key: const Key('appearance'),
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: strong.withValues(alpha: dark ? 0.08 : 0.05),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: Brand.border),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        for (final (id, label, icon) in options)
          Semantics(
            button: true,
            selected: id == value,
            label: label,
            child: GestureDetector(
              key: Key('appearance-$id'),
              behavior: HitTestBehavior.opaque,
              onTap: () => ref.read(prefsProvider.notifier).setAppearance(id),
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 120),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                  decoration: BoxDecoration(
                    color: id == value ? (dark ? Brand.darkBorder : const Color(0xFFFFFFFF)) : null,
                    borderRadius: BorderRadius.circular(5),
                    boxShadow: id == value && !dark
                        ? const [BoxShadow(color: Color(0x1F000000), blurRadius: 2, offset: Offset(0, 1))]
                        : null,
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    MacosIcon(icon, size: 14, color: id == value ? strong : Brand.grey),
                    const SizedBox(width: 6),
                    Text(label,
                        style: theme.typography.body.copyWith(
                            color: id == value ? strong : Brand.grey,
                            fontWeight: id == value ? FontWeight.w600 : FontWeight.w400)),
                  ]),
                ),
              ),
            ),
          ),
      ]),
    );
  }
}
