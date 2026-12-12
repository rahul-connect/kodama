import 'package:flutter/cupertino.dart';
import 'package:kodama/core/ui/app_alert.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/core/ui/app_button.dart';
import 'package:kodama/core/platform/words.dart';

import '../../../core/ui/brand.dart';
import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/permissions/permissions.dart';
import '../../../core/platform/desktop.dart';
import '../application/key_handover.dart';
import '../data/keys_store.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../setup/application/setup_gaps.dart' show colabSignInProvider;
import '../../setup/presentation/setup_wizard.dart' show systemInfoProvider;

/// Keychain / .env / Missing, as a small coloured badge.
class KeyBadge extends ConsumerWidget {
  const KeyBadge(this.name, {super.key});

  final String name;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sources = ref.watch(keyHandoverProvider);
    final src = sources.value?[name];
    final (label, color) = switch (src) {
      'app' => (PlatformWords.keyStore, Brand.grey),
      'env' => ('.env', Brand.grey),
      _ when sources.value == null => ('…', Brand.grey),
      _ => ('Missing', Brand.warning),
    };
    return Badge(label, color, key: Key('badge-$name'));
  }
}

class Badge extends StatelessWidget {
  const Badge(this.label, this.color, {super.key});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(color: color.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(9)),
        child: Text(label, style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600)),
      );
}

/// A "Test" button for one provider and its last result (a grey check, or ⚠ + what to do).
class TestButton extends ConsumerStatefulWidget {
  const TestButton(this.providerId, {super.key, this.beforeTest, this.afterTest});

  final String providerId;

  /// E.g. hand a typed key to the engine first.
  final Future<void> Function()? beforeTest;

  /// With the result: e.g. save the typed key once it works.
  final Future<void> Function(bool ok)? afterTest;

  @override
  ConsumerState<TestButton> createState() => _TestButtonState();
}

class _TestButtonState extends ConsumerState<TestButton> {
  bool _busy = false;

  Future<void> _run() async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    setState(() => _busy = true);
    await widget.beforeTest?.call();
    var ok = false;
    try {
      final r = await api.testProvider(widget.providerId);
      ok = r.ok;
      ref.read(testResultsProvider.notifier).put(r);
    } on ApiError catch (e) {
      ref.read(testResultsProvider.notifier).put(ProviderTest(id: widget.providerId, ok: false, message: e.message, action: e.action));
    }
    try {
      await widget.afterTest?.call(ok);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AppButton(
        key: Key('test-${widget.providerId}'),
        controlSize: ControlSize.regular,
        secondary: true,
        onPressed: _busy || ref.watch(engineApiProvider) == null ? null : _run,
        child: Text(_busy ? 'Testing…' : 'Test'),
      );
}

/// The last test result per provider, shared by the wizard and Settings.
final testResultsProvider = NotifierProvider<TestResults, Map<String, ProviderTest>>(TestResults.new);

class TestResults extends Notifier<Map<String, ProviderTest>> {
  @override
  Map<String, ProviderTest> build() => const {};

  void put(ProviderTest r) => state = {...state, r.id: r};
  void drop(String id) => state = {...state}..remove(id);
}

class TestResultLine extends ConsumerWidget {
  const TestResultLine(this.providerId, {super.key});

  final String providerId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final r = ref.watch(testResultsProvider)[providerId];
    if (r == null) return const SizedBox.shrink();
    return Padding(
      key: Key('result-$providerId'),
      padding: const EdgeInsets.only(top: 4),
      child: r.ok
          ? OkLine(r.message)
          : ErrorLine('${r.message}${(r.action ?? '').isEmpty ? '' : '  ${r.action}'}'),
    );
  }
}

/// One key: label, hidden field, badge, remove (when stored in the Keychain), Test, result. A pasted key is
/// tried first (handed to the engine in memory only) and saved in the Keychain only when its Test works; a key that
/// fails is not kept (the engine gets the stored one back). [onSaved] runs after a pasted key was saved. Wide: one line. Narrow: the label above, the field, then badge and buttons
/// below it, so nothing overlaps at the minimum window size.
class KeyRow extends ConsumerWidget {
  const KeyRow({
    super.key,
    required this.name,
    required this.controller,
    this.hint,
    this.optional = false,
    this.onRemove,
    this.onSaved,
  });

  final Future<void> Function()? onSaved;

  final String name;
  final TextEditingController controller;
  final String? hint;
  final bool optional;

  /// Shown as a trash button while the key is stored in the Keychain.
  final VoidCallback? onRemove;

  static const labelWidth = 160.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = MacosTheme.of(context).typography;
    final src = ref.watch(keyHandoverProvider).value?[name];
    final label = Text('${KeysStore.labels[name]!}${optional ? ' (optional)' : ''}', style: t.body);
    final field = MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, 
      key: Key('key-$name'),
      controller: controller,
      obscureText: true,
      placeholder: src == 'app' ? '•••••••• stored; paste to replace' : (hint ?? 'paste the key'),
    );
    final tail = Row(mainAxisSize: MainAxisSize.min, children: [
      KeyBadge(name),
      const SizedBox(width: 8),
      if (onRemove != null && src == 'app') ...[
        IconBtn(
          key: Key('remove-key-$name'),
          tooltip: 'Remove this key from the ${PlatformWords.keyStore}',
          controlSize: ControlSize.small,
          icon: CupertinoIcons.trash,
          onPressed: onRemove,
        ),
        const SizedBox(width: 4),
      ],
      TestButton(
        name,
        beforeTest: () async {
          final v = controller.text.trim();
          if (v.isNotEmpty) await ref.read(engineApiProvider)?.putKeys({name: v}); // try it before saving
        },
        afterTest: (ok) async {
          if (controller.text.trim().isEmpty) return;
          if (ok && context.mounted && await saveKeys(ref, {name: controller}, context: context)) {
            await onSaved?.call();
          } else {
            ref.invalidate(keyHandoverProvider); // the engine gets the stored key (or none) back
          }
        },
      ),
    ]);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: LayoutBuilder(builder: (context, c) {
        final wide = c.maxWidth >= 640;
        return Column(key: Key('keyrow-$name'), crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (wide)
            Row(children: [
              SizedBox(width: labelWidth, child: label),
              Flexible(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 360), child: field)),
              const SizedBox(width: 10),
              tail,
            ])
          else ...[
            label,
            const SizedBox(height: 4),
            field,
            const SizedBox(height: 6),
            tail,
          ],
          Padding(padding: EdgeInsets.only(left: wide ? labelWidth : 0), child: TestResultLine(name)),
        ]);
      }),
    );
  }
}

/// Write the typed keys (non-empty fields only) to the Keychain and hand them to the engine again.
/// M7d: the first time, a short Kodama screen says where keys are kept before macOS is involved (pass [context]).
/// Returns false when nothing was saved ("Not now", or the Keychain refused).
Future<bool> saveKeys(WidgetRef ref, Map<String, TextEditingController> fields, {BuildContext? context}) async {
  if (fields.values.every((c) => c.text.trim().isEmpty)) return true;
  if (context != null && !await explainOnce(context, ref, Perm.keychain)) return false;
  final store = ref.read(keysStoreProvider);
  var changed = false;
  var kaggle = false;
  try {
    for (final e in fields.entries) {
      final v = e.value.text.trim();
      if (v.isEmpty) continue;
      await store.write(e.key, v);
      e.value.clear();
      changed = true;
      kaggle |= e.key == 'kaggle';
    }
  } on KeychainDenied catch (e) {
    ref.read(keychainGateProvider.notifier).deny(cancelled: e.cancelled);
    return false;
  }
  if (changed) await ref.read(keychainGateProvider.notifier).saved();
  if (changed) {
    ref.invalidate(keyHandoverProvider);
    await ref.read(keyHandoverProvider.future);
    ref.invalidate(systemInfoProvider); // the Kaggle row reads "connected" from the engine's scan
  }
  // v1.0.3: a Kaggle token ticks Kaggle (after the ones already in use)
  final order = ref.read(prefsProvider).gpuOrder;
  if (kaggle && !order.contains('kaggle')) await ref.read(prefsProvider.notifier).setGpuOrder([...order, 'kaggle']);
  return true;
}

/// Sign in to Colab: the engine opens Google's page, the user pastes back the code.
class ColabSignInPanel extends ConsumerStatefulWidget {
  const ColabSignInPanel({super.key});

  @override
  ConsumerState<ColabSignInPanel> createState() => _ColabSignInPanelState();
}

class _ColabSignInPanelState extends ConsumerState<ColabSignInPanel> {
  final _code = TextEditingController();
  SignInState? _s;
  bool _busy = false;
  bool _checking = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  /// Who is signed in now (the engine asks the Colab tool).
  Future<void> _load() async {
    final api = ref.read(engineApiProvider);
    try {
      final s = await api?.colabSignInState();
      if (mounted && _s == null && s != null) setState(() => _s = s);
    } on ApiError {
      // unknown: the sign-in button stays
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _go({String? code}) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    if (code == null && !await explainOnce(context, ref, Perm.colabSignIn)) return;
    setState(() => _busy = true);
    try {
      final s = await api.colabSignIn(code: code);
      if (s.state == 'needs_code' && s.url != null && code == null) await ref.read(desktopProvider).openUrl(s.url!);
      if (s.state == 'signed_in') {
        ref.read(testResultsProvider.notifier).put(ProviderTest(id: 'colab', ok: true, message: 'Signed in to Colab.'));
      }
      setState(() => _s = s);
      ref.invalidate(colabSignInProvider);
    } on ApiError catch (e) {
      setState(() => _s = SignInState('failed', message: e.message, action: e.action));
    } finally {
      _code.clear();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _signOut() async {
    final ok = await showMacosAlertDialog<bool>(
      context: context,
      builder: (ctx) => AppAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.person_crop_circle_badge_xmark, size: 48),
        title: const Text('Sign out of Colab?'),
        message: const Text('Jobs can no longer run on your Colab until you sign in again. '
            'A dub that is running on Colab now goes on.'),
        primaryButton: PushButton(
          key: const Key('confirm-colab-signout'),
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Sign out'),
        ),
        secondaryButton: PushButton(
          controlSize: ControlSize.large,
          secondary: true,
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Cancel'),
        ),
      ),
    );
    if (ok != true || !mounted) return;
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    setState(() => _busy = true);
    try {
      await api.colabSignOut();
      ref.read(testResultsProvider.notifier).drop('colab');
      setState(() => _s = const SignInState('signed_out'));
      ref.invalidate(colabSignInProvider);
    } on ApiError catch (e) {
      setState(() => _s = SignInState('failed', message: e.message, action: e.action));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final s = _s;
    final signedIn = s?.state == 'signed_in';
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
        SizedBox(width: KeyRow.labelWidth - 8, child: Text('Colab', style: t.body)),
        if (signedIn) ...[
          OkLine(s!.account == null ? 'Signed in' : 'Signed in as ${s.account}',
              key: const Key('colab-signed-in'), style: t.body),
          AppButton(
            key: const Key('colab-signout'),
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: _busy ? null : _signOut,
            child: const Text('Sign out'),
          ),
        ] else if (_checking && s == null)
          Text('Checking…', style: t.body.copyWith(color: MacosColors.secondaryLabelColor))
        else
          AppButton(
            key: const Key('colab-signin'),
            controlSize: ControlSize.regular,
            onPressed: _busy ? null : () => _go(),
            child: Text(_busy && s?.state != 'needs_code' ? 'Opening…' : 'Sign in to Colab'),
          ),
        const TestButton('colab'),
      ]),
      if (s?.state == 'needs_code' && !signedIn) ...[
        const SizedBox(height: 8),
        Text('Sign in with your Google account in the browser, allow access, then paste the code Google shows:',
            style: t.caption1),
        const SizedBox(height: 6),
        Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
          SizedBox(width: 300, child: MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, key: const Key('colab-code'), controller: _code, placeholder: 'code')),
          AppButton(
            key: const Key('colab-code-ok'),
            controlSize: ControlSize.regular,
            onPressed: _busy ? null : () => _go(code: _code.text),
            child: const Text('Finish sign-in'),
          ),
        ]),
      ],
      if (s?.state == 'failed')
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: ErrorLine('${s!.message ?? ''}  ${s.action ?? ''}'),
        ),
      const TestResultLine('colab'),
    ]);
  }
}
