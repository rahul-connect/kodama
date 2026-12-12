import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/prefs/app_prefs.dart';
import '../../../core/ui/app_button.dart';
import '../../../core/ui/brand.dart';
import '../application/setup_gaps.dart';

/// v1.0.3: after "Skip for now", the Library says what still stops dubbing and reopens the wizard at that step.
/// Gone as soon as setup is complete (in the wizard or in Settings).
class FinishSetupBanner extends ConsumerWidget {
  const FinishSetupBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final gaps = ref.watch(setupGapsProvider);
    if (gaps == null || gaps.complete || !ref.watch(prefsProvider).setupDone) return const SizedBox.shrink();
    final t = MacosTheme.of(context).typography;
    return Container(
      key: const Key('finish-setup'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: Brand.warning.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(8)),
      child: Row(
        children: [
          MacosIcon(CupertinoIcons.exclamationmark_triangle_fill, color: Brand.warning, size: 16),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Finish setup to start dubbing: ${gaps.missing}.',
              key: const Key('finish-setup-text'),
              style: t.body,
            ),
          ),
          const SizedBox(width: 10),
          AppButton(
            key: const Key('finish-setup-go'),
            controlSize: ControlSize.regular,
            onPressed: () => context.go('/setup?step=${gaps.firstStep}'),
            child: const Text('Finish setup'),
          ),
        ],
      ),
    );
  }
}
