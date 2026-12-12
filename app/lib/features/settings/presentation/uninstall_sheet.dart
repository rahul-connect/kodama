import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart' show bytesText;
import '../../../core/engine/engine_providers.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../../core/ui/app_button.dart';
import '../../../core/ui/brand.dart';
import '../../../core/ui/tick_box.dart';
import '../../../core/uninstall.dart';
import '../data/keys_store.dart';

/// What removes Kodama (replaced in tests, so they never measure or touch the real folders).
final uninstallerProvider = Provider.autoDispose<Uninstaller>(
  (ref) => Uninstaller(
    keys: ref.read(keysStoreProvider),
    prefs: ref.read(sharedPrefsProvider),
    api: ref.read(engineApiProvider),
  ),
);

/// v1.0.1: what moves Kodama.app to the Trash once the app has quit (replaced in tests).
final selfRemoverProvider = Provider<SelfRemover>((ref) => SelfRemover());

/// How the app quits after an uninstall (replaced in tests).
final quitAppProvider = Provider<void Function()>(
  (ref) =>
      () => exit(0),
);

/// Settings → Advanced → "Uninstall Kodama…": lists what goes (with sizes), the user agrees, it is removed, the app
/// quits. Dubbed videos stay.
Future<void> showUninstall(BuildContext context, WidgetRef ref) => showMacosSheet<void>(
  context: context,
  builder: (ctx) => const MacosSheet(child: UninstallSheet()),
);

class UninstallSheet extends ConsumerStatefulWidget {
  const UninstallSheet({super.key});

  @override
  ConsumerState<UninstallSheet> createState() => _UninstallSheetState();
}

class _UninstallSheetState extends ConsumerState<UninstallSheet> {
  List<UninstallItem>? _items;
  final Set<String> _chosen = {};
  bool _busy = false;
  List<String>? _failed;

  Uninstaller get _u => ref.read(uninstallerProvider);

  @override
  void initState() {
    super.initState();
    _u.plan().then((items) {
      if (mounted) {
        setState(() {
          _items = items;
          _chosen.addAll(items.map((i) => i.id));
        });
      }
    });
  }

  Future<void> _go() async {
    setState(() => _busy = true);
    final failed = await _u.run(_chosen, stopEngine: () => ref.read(engineSupervisorProvider).stop());
    if (!mounted) return;
    if (failed.isEmpty) {
      // the helper moves Kodama.app to the Trash once this process has ended, then says it is uninstalled
      await ref.read(selfRemoverProvider).afterQuit(outputDir: ref.read(prefsProvider).outputDir);
      ref.read(quitAppProvider)();
      return;
    }
    setState(() {
      _busy = false;
      _failed = failed;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final items = _items;
    final mac = Platform.isMacOS;
    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Uninstall Kodama', style: t.title2),
          const SizedBox(height: 6),
          Text(
            'This removes everything Kodama added to this computer and your GPU accounts, then quits'
            '${mac ? ' and moves Kodama itself to the Trash' : ''}. Your dubbed videos stay in '
            '${ref.watch(prefsProvider).outputDir}.',
            style: t.body,
          ),
          const SizedBox(height: 12),
          if (items == null)
            const Row(children: [ProgressCircle(radius: 8), SizedBox(width: 10), Text('Measuring…')])
          else
            Expanded(
              child: ListView(
                children: [
                  for (final i in items)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          TickBox(
                            key: Key('uninstall-${i.id}'),
                            value: _chosen.contains(i.id),
                            onChanged: i.optional
                                ? (v) => setState(() => v ? _chosen.add(i.id) : _chosen.remove(i.id))
                                : null,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  i.label + (i.bytes != null && i.bytes! > 0 ? ' · ${bytesText(i.bytes!)}' : ''),
                                  style: t.body,
                                ),
                                if (i.note != null) Text(i.note!, style: t.caption1),
                                if (i.path != null)
                                  Text(i.path!, style: t.caption1.copyWith(color: Brand.grey)),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          if (_failed != null) ...[
            const ErrorLine('Some things could not be removed:'),
            for (final f in _failed!) Text('· $f', style: t.caption1),
            Text('Remove them by hand, or press Uninstall again.', style: t.caption1),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              const Spacer(),
              AppButton(
                key: const Key('uninstall-cancel'),
                controlSize: ControlSize.large,
                secondary: true,
                onPressed: _busy ? null : () => Navigator.of(context).pop(),
                child: const Text('Cancel'),
              ),
              const SizedBox(width: 8),
              AppButton(
                key: const Key('uninstall-go'),
                controlSize: ControlSize.large,
                onPressed: items == null || _busy ? null : _go,
                child: Text(_busy ? 'Removing…' : 'Uninstall and quit'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
