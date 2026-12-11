import 'dart:io';
import 'package:kodama/core/ui/app_alert.dart';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:path/path.dart' as p;

import '../platform/words.dart';
import '../prefs/app_prefs.dart';

/// M7d: every system or Google prompt is announced by a short Kodama screen first (what will be asked, why, what
/// is stored where), and asked at most once per install. `docs/PERMISSIONS.md` lists every flow.
enum Perm { keychain, folders, colabSignIn, notifications }

class PermText {
  const PermText(this.title, this.body, this.button, this.icon);

  final String title;
  final String body;
  final String button;
  final IconData icon;

  static PermText of(Perm p) => switch (p) {
    Perm.keychain => PermText(
      'Your keys stay in the ${PlatformWords.keyStore}',
      Platform.isWindows
          ? 'Your API keys are saved in Windows Credential Manager, the same secure place Windows keeps your '
                'passwords. Nothing is sent anywhere except to the provider each key belongs to. Windows does not '
                'ask anything.'
          : 'Your API keys are saved in your Mac\'s Keychain, the same secure place your passwords live. macOS '
                'asks for your login password once to allow this: choose "Always Allow" so it does not ask again. '
                'Nothing is sent anywhere except to the provider each key belongs to.',
      'Continue',
      CupertinoIcons.lock_shield,
    ),
    Perm.folders => const PermText(
      'macOS will ask about this folder once',
      'Your Desktop, Documents and Downloads folders, and external drives, are protected by macOS. When Kodama '
          'first reads a video there, macOS asks whether Kodama may open files in that folder: choose "Allow". '
          'Kodama only reads the videos you add and writes the dub to your output folder. Nothing is uploaded '
          'except what your own GPU account needs to make the voices.',
      'Continue',
      CupertinoIcons.folder,
    ),
    Perm.colabSignIn => const PermText(
      'Sign in to Google Colab',
      'Kodama opens Google\'s sign-in page in your browser. Sign in, allow access to Colab, and paste the code '
          'Google shows back here. This happens once: the sign-in is kept by the Colab tool on this computer '
          '(in the Keychain on a Mac). Kodama never sees your Google password; it only starts and stops GPU '
          'sessions on your Colab account.',
      'Open the sign-in page',
      CupertinoIcons.person_crop_circle,
    ),
    Perm.notifications => const PermText(
      'Kodama can tell you when a dub is ready',
      'Long videos can take hours, and when a free daily limit runs out Kodama continues by itself after it '
          'resets. A notification says when a dub is finished or continues. macOS asks once whether Kodama may '
          'show notifications; if you say no, nothing else changes.',
      'Continue',
      CupertinoIcons.bell,
    ),
  };
}

/// Which explanations were shown (and accepted) on this install.
final permissionsProvider = NotifierProvider<Permissions, Set<String>>(Permissions.new);

class Permissions extends Notifier<Set<String>> {
  static const _key = 'perm_explained';

  @override
  Set<String> build() => {...?ref.watch(sharedPrefsProvider).getStringList(_key)};

  bool explained(Perm p) => state.contains(p.name);

  Future<void> markExplained(Perm p) async {
    state = {...state, p.name};
    await ref.read(sharedPrefsProvider).setStringList(_key, state.toList());
  }
}

/// Shows the Kodama screen for [perm] the first time only. True when the user went on (now or before); false for
/// "Not now" (nothing is asked; the next time the user does that thing, the screen comes again).
Future<bool> explainOnce(BuildContext context, WidgetRef ref, Perm perm) async {
  if (ref.read(permissionsProvider.notifier).explained(perm)) return true;
  final t = PermText.of(perm);
  final ok = await showMacosAlertDialog<bool>(
    context: context,
    builder: (ctx) => AppAlertDialog(
      appIcon: MacosIcon(t.icon, size: 48),
      title: Text(t.title, key: Key('explain-${perm.name}')),
      message: Text(t.body),
      primaryButton: PushButton(
        key: Key('explain-${perm.name}-ok'),
        controlSize: ControlSize.large,
        onPressed: () => Navigator.of(ctx).pop(true),
        child: Text(t.button),
      ),
      secondaryButton: PushButton(
        key: Key('explain-${perm.name}-later'),
        controlSize: ControlSize.large,
        secondary: true,
        onPressed: () => Navigator.of(ctx).pop(false),
        child: const Text('Not now'),
      ),
    ),
  );
  if (ok == true) await ref.read(permissionsProvider.notifier).markExplained(perm);
  return ok == true;
}

/// Folders macOS protects (TCC): reading a video there makes macOS ask once.
bool isProtectedPath(String path, {String? home}) {
  if (!Platform.isMacOS && home == null) return false;
  final h = home ?? Platform.environment['HOME'] ?? '';
  if (path.startsWith('/Volumes/')) return true;
  return ['Desktop', 'Documents', 'Downloads'].any((d) => p.isWithin(p.join(h, d), path));
}

// ------------------------------------------------------------------ Keychain gate
/// Whether Kodama may read the Keychain now.
/// - `open`: yes.
/// - `explain`: an ad-hoc signed build changed since the keys were saved, so macOS will ask once more; Kodama says
///   so first and reads only after the user presses Continue.
/// - `denied`: macOS refused (Deny / Cancel). Nothing reads again until the user presses Try again.
/// - `checking`: how this build is signed is not known yet (a fraction of a second at start): nothing reads yet.
enum KeychainGate { open, explain, denied, checking }

/// How this build is signed and which build it is (replaceable in tests).
class BuildIdentity {
  const BuildIdentity({required this.adHoc, required this.build});

  /// Signed ad hoc (a new signature every build: macOS asks again for Keychain items of the old one).
  final bool adHoc;

  /// Changes with every build of the app.
  final String build;

  static Future<BuildIdentity> read() async {
    final exe = Platform.resolvedExecutable;
    var build = '';
    try {
      build = File(exe).statSync().modified.toIso8601String();
    } catch (_) {}
    if (!Platform.isMacOS) return BuildIdentity(adHoc: false, build: build);
    final bundle = p.normalize(p.join(p.dirname(exe), '..', '..'));
    try {
      final r = await Process.run('codesign', ['-dv', '--verbose=2', bundle]);
      final out = '${r.stdout}${r.stderr}';
      return BuildIdentity(adHoc: out.contains('Signature=adhoc') || out.contains('not signed'), build: build);
    } catch (_) {
      return BuildIdentity(adHoc: false, build: build);
    }
  }
}

final buildIdentityProvider = FutureProvider<BuildIdentity>((ref) => BuildIdentity.read());

final keychainGateProvider = NotifierProvider<KeychainGateCtl, KeychainGate>(KeychainGateCtl.new);

class KeychainGateCtl extends Notifier<KeychainGate> {
  static const _saved = 'keys_saved', _build = 'keychain_build';
  bool _denied = false;
  bool cancelled = false;

  @override
  KeychainGate build() {
    if (_denied) return KeychainGate.denied;
    final sp = ref.watch(sharedPrefsProvider);
    final id = ref.watch(buildIdentityProvider).value;
    if (id == null) return KeychainGate.checking;
    final saved = sp.getBool(_saved) ?? false;
    final last = sp.getString(_build);
    if (saved && id.adHoc && last != null && last != id.build) return KeychainGate.explain;
    if (last != id.build) sp.setString(_build, id.build);
    return KeychainGate.open;
  }

  /// The user read the note and pressed Continue (macOS may now ask once).
  Future<void> proceed() async {
    final id = ref.read(buildIdentityProvider).value;
    if (id != null) await ref.read(sharedPrefsProvider).setString(_build, id.build);
    _denied = false;
    state = KeychainGate.open;
  }

  void deny({required bool cancelled}) {
    _denied = true;
    this.cancelled = cancelled;
    state = KeychainGate.denied;
  }

  /// A key was written: the Keychain has items of this build.
  Future<void> saved() async {
    final sp = ref.read(sharedPrefsProvider);
    await sp.setBool(_saved, true);
    final id = ref.read(buildIdentityProvider).value;
    if (id != null) await sp.setString(_build, id.build);
  }
}
