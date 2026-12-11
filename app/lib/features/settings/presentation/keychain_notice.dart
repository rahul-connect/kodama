import 'dart:io';
import 'package:kodama/core/ui/brand.dart';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/permissions/permissions.dart';
import '../../../core/platform/words.dart';
import '../../../core/ui/app_button.dart';
import '../application/key_handover.dart';
import '../data/keys_store.dart';

/// M7d: a calm note while Kodama may not read its keys yet.
/// - After an update of an ad-hoc signed build: says macOS will ask once more, reads only after Continue.
/// - After a refusal: what does not work now, Try again, and the steps for when macOS does not ask again.
class KeychainNotice extends ConsumerWidget {
  const KeychainNotice({super.key, this.inLibrary = false});

  /// In the library: a short version with a link to Settings.
  final bool inLibrary;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final gate = ref.watch(keychainGateProvider);
    if (gate == KeychainGate.open || gate == KeychainGate.checking) return const SizedBox.shrink();
    final t = MacosTheme.of(context).typography;
    final ctl = ref.read(keychainGateProvider.notifier);
    final store = PlatformWords.keyStore;
    final (title, body) = gate == KeychainGate.explain
        ? (
            'Kodama was updated',
            'To use your saved keys, macOS asks once for your login password. Choose "Always Allow" so it does not ask '
                'again.',
          )
        : (
            'Kodama cannot use your saved keys',
            'Access to the $store was not allowed, so dubbing runs without your keys until you allow it. Nothing is '
                'lost: the keys are still in the $store.',
          );
    return Container(
      key: Key('keychain-${gate.name}'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Brand.grey.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              MacosIcon(CupertinoIcons.lock_shield, size: 16, color: Brand.grey),
              const SizedBox(width: 8),
              Expanded(child: Text(title, style: t.headline)),
            ],
          ),
          const SizedBox(height: 4),
          Text(body, style: t.body),
          if (gate == KeychainGate.denied && !inLibrary && Platform.isMacOS) ...[
            const SizedBox(height: 6),
            Text(
              'If macOS does not ask again: open Keychain Access (in Applications → Utilities), search for "Kodama", '
              'double-click each item, choose Access Control and add Kodama. Or remove the keys there and enter them '
              'again here.',
              key: const Key('keychain-steps'),
              style: t.caption1,
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              AppButton(
                key: Key(gate == KeychainGate.explain ? 'keychain-continue' : 'keychain-retry'),
                controlSize: ControlSize.regular,
                onPressed: () {
                  ref.read(keysStoreProvider).retry();
                  ctl.proceed();
                  ref.invalidate(keyHandoverProvider);
                },
                child: Text(gate == KeychainGate.explain ? 'Continue' : 'Try again'),
              ),
              if (inLibrary)
                AppButton(
                  controlSize: ControlSize.regular,
                  secondary: true,
                  onPressed: () => context.go('/settings'),
                  child: const Text('Settings'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
