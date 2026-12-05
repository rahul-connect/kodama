import 'package:aidub_studio/core/api/models.dart';
import 'package:aidub_studio/features/settings/presentation/settings_screen.dart';
import 'package:aidub_studio/features/setup/presentation/setup_wizard.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, settle, text;

/// The wizard inside a tiny router, so "Start dubbing" can go to /library.
Future<void> pumpWizard(WidgetTester tester, List<Override> overrides) async {
  await tester.binding.setSurfaceSize(const Size(1100, 1500));
  final router = GoRouter(initialLocation: '/setup', routes: [
    GoRoute(path: '/setup', builder: (c, s) => const SetupWizard()),
    GoRoute(path: '/library', builder: (c, s) => const Text('LIBRARY')),
  ]);
  await tester.pumpWidget(ProviderScope(
    retry: (_, _) => null,
    overrides: overrides,
    child: MacosApp.router(routerConfig: router, debugShowCheckedModeBanner: false),
  ));
  await settle(tester);
}

Future<void> next(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('next')));
  await settle(tester);
}

void main() {
  testWidgets('wizard: scan → plan → keys + Colab sign-in → check → library', (tester) async {
    final api = FakeEngineApi([]);
    final desktop = FakeDesktop();
    final keys = FakeKeysStore();
    final scope = await fakeScope(api: api, desktop: desktop, keys: keys);
    await pumpWizard(tester, scope);
    expect(find.text('Any language → English for now'), findsOneWidget);

    // 1. scan
    expect(text(tester, 'scan-Mac'), 'Apple silicon (Apple M1), macOS 15.6.1');
    expect(text(tester, 'scan-Memory'), '8 GB');
    expect(text(tester, 'scan-Free disk space'), '40 GB');
    expect(text(tester, 'scan-Graphics'), startsWith('This Mac has 8 GB of memory')); // M7d: the engine's check
    expect(text(tester, 'scan-Video tools'), 'ffmpeg 7.0 found');
    await next(tester);

    // 2. plan: Colab suggested and chosen by default; an 8 GB Mac is not offered "This computer", with one line why
    expect(find.text('Suggested for this Mac'), findsOneWidget);
    expect(find.byKey(const Key('suggested-colab')), findsOneWidget);
    expect(find.text('0.4 of 100 compute units used this month'), findsOneWidget);
    expect(find.byKey(const Key('plan-local')), findsNothing);
    expect(find.byKey(const Key('local-not-offered')), findsOneWidget);
    expect(find.textContaining('This Mac has 8 GB of memory'), findsWidgets);
    expect(text(tester, 'gpu-order-line'), 'Order: 1. Google Colab · 2. Kaggle · 3. Manual');
    expect(find.byKey(const Key('colab-signin')), findsNothing); // still on step 2
    await next(tester);

    // 3. keys + sign-in
    expect(find.byKey(const Key('key-gemini')), findsOneWidget);
    expect(find.text('Kaggle API token (optional)'), findsOneWidget); // Kaggle is the first fallback
    await tester.enterText(find.byKey(const Key('key-gemini')), 'AIza-secret');
    await tester.tap(find.byKey(const Key('colab-signin')));
    await settle(tester);
    // M7d: a Kodama screen says what the sign-in is before the browser opens (once)
    expect(find.byKey(const Key('explain-colabSignIn')), findsOneWidget);
    expect(desktop.calls, isEmpty);
    await tester.tap(find.byKey(const Key('explain-colabSignIn-ok')));
    await settle(tester);
    expect(desktop.calls, ['url https://accounts.google.com/o/x']);
    await tester.enterText(find.byKey(const Key('colab-code')), 'good');
    await tester.tap(find.byKey(const Key('colab-code-ok')));
    await settle(tester);
    expect(api.signins, ['begin', 'good']);
    expect(find.byKey(const Key('colab-signed-in')), findsOneWidget);
    await next(tester);
    // M7d: before the first key goes into the Keychain, Kodama says where and why (once)
    expect(find.byKey(const Key('explain-keychain')), findsOneWidget);
    await tester.tap(find.byKey(const Key('explain-keychain-ok')));
    await settle(tester);

    // the key went to the Keychain and to the engine, never into prefs
    expect(keys.values['gemini'], 'AIza-secret');
    expect(api.keysSeen['gemini'], 'AIza-secret');

    // 4. check: Gemini + the chosen GPU
    expect(api.calls, containsAll(['test gemini', 'test colab']));
    expect(find.text('gemini works.'), findsOneWidget); // an OK result: grey check + words
    await tester.tap(find.byKey(const Key('finish')));
    await settle(tester);
    expect(find.text('LIBRARY'), findsOneWidget);
  });

  testWidgets('wizard: Kaggle plan asks for the token; a failed check shows what to do', (tester) async {
    final api = FakeEngineApi([])
      ..tests['kaggle'] = const ProviderTest(
          id: 'kaggle', ok: false, code: 'gpu_account', message: 'Kaggle needs a phone-verified account.',
          action: 'Verify your phone at kaggle.com → Settings.');
    await pumpWizard(tester, await fakeScope(api: api));
    await next(tester);
    await tester.tap(find.byKey(const Key('plan-kaggle')));
    await settle(tester);
    await next(tester);
    expect(find.byKey(const Key('key-kaggle')), findsOneWidget);
    expect(find.byKey(const Key('colab-signin')), findsNothing);
    await next(tester);
    expect(find.textContaining('Kaggle needs a phone-verified account.'), findsOneWidget);
    expect(find.textContaining('Verify your phone'), findsOneWidget);
  });

  testWidgets('settings: tabs; key badges, test, GPU order 1st/2nd, storage cleanup, development fields', (tester) async {
    final api = FakeEngineApi([]);
    final keys = FakeKeysStore()..values['gemini'] = 'k';
    api.keysSeen.addAll({'gemini': 'k', 'groq': null, 'kaggle': null});
    final scope = await fakeScope(api: api, keys: keys);
    await tester.binding.setSurfaceSize(const Size(1100, 3200)); // the whole settings list is built
    await tester.pumpWidget(ProviderScope(
      retry: (_, _) => null,
      overrides: scope,
      child: const MacosApp(home: SettingsView(), debugShowCheckedModeBanner: false),
    ));
    await settle(tester);

    // General first: output + quality + review; no keys here
    expect(find.byKey(const Key('settings-output')), findsOneWidget);
    expect(find.byKey(const Key('quality')), findsOneWidget);
    expect(find.byKey(const Key('key-gemini')), findsNothing);
    await tester.tap(find.byKey(const Key('tab-ai')));
    await settle(tester);

    // badges: compact, not wrapped text
    expect(find.descendant(of: find.byKey(const Key('badge-gemini')), matching: find.text('Missing')), findsNothing);
    await tester.tap(find.byKey(const Key('test-gemini')));
    await settle(tester);
    expect(find.byKey(const Key('result-gemini')), findsOneWidget);

    // GPU order: Colab 1st, Kaggle 2nd; move Kaggle up
    expect(find.descendant(of: find.byKey(const Key('gpu-role-colab')), matching: find.text('1st')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('gpu-role-kaggle')), matching: find.text('2nd')), findsOneWidget);
    expect(find.byKey(const Key('save-keys')), findsNothing); // keys save after a working Test
    await tester.tap(find.byKey(const Key('gpu-up-kaggle')));
    await settle(tester);
    final first = tester.getTopLeft(find.byKey(const Key('gpu-row-kaggle'))).dy;
    expect(first, lessThan(tester.getTopLeft(find.byKey(const Key('gpu-row-colab'))).dy));

    // developer settings only on the Advanced tab (a development build); no command names in plain text
    expect(find.text('Engine folder'), findsNothing);
    expect(find.textContaining('colab sessions'), findsNothing);
    await tester.tap(find.byKey(const Key('advanced')));
    await settle(tester);
    expect(find.text('Engine folder'), findsOneWidget);
    expect(find.byKey(const Key('engine-dot')), findsOneWidget);

    // storage: pick, confirm, clean
    await tester.tap(find.byKey(const Key('tab-storage')));
    await settle(tester);
    expect(find.text('76 MB'), findsOneWidget);
    expect(find.byKey(const Key('clean-dub_cache')), findsNothing); // never cleanable
    await tester.tap(find.byKey(const Key('clean-gpu_downloads')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('cleanup')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('confirm-cleanup')));
    await settle(tester);
    expect(api.cleaned, ['gpu_downloads']);
    expect(text(tester, 'cleaned'), 'Freed 76 MB.');
  });

  testWidgets('settings: Colab shows who is signed in + Sign out; Manual shows a note, not a quota', (tester) async {
    final api = FakeEngineApi([])..colabAccount = 'me@example.com';
    final scope = await fakeScope(api: api, keys: FakeKeysStore());
    await tester.binding.setSurfaceSize(const Size(1100, 3200));
    await tester.pumpWidget(ProviderScope(
      retry: (_, _) => null,
      overrides: scope,
      child: const MacosApp(home: SettingsView(initialTab: 1), debugShowCheckedModeBanner: false),
    ));
    await settle(tester);
    expect(find.descendant(of: find.byKey(const Key('colab-signed-in')), matching: find.text('Signed in as me@example.com')), findsOneWidget);
    expect(find.byKey(const Key('colab-signin')), findsNothing);
    expect(find.textContaining('compute units'), findsOneWidget); // Colab's quota, once
    expect(find.textContaining('not tracked here'), findsOneWidget); // Manual: a plain note

    await tester.tap(find.byKey(const Key('colab-signout')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('confirm-colab-signout')));
    await settle(tester);
    expect(api.signins, ['signout']);
    expect(find.byKey(const Key('colab-signed-in')), findsNothing);
    expect(find.byKey(const Key('colab-signin')), findsOneWidget);
  });
}
