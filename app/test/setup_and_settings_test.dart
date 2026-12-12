import 'package:kodama/core/api/models.dart';
import 'package:kodama/features/settings/presentation/settings_screen.dart';
import 'package:kodama/features/setup/presentation/setup_wizard.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';

import 'package:kodama/core/ui/tick_box.dart';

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

    // 2. how to dub (v1.0.3): ticks in order like Settings; only Colab ticked; "This computer" listed but greyed out
    // with the reason; no usage numbers before the account is connected
    expect(text(tester, 'gpu-order-intro'), contains('Kodama uses these in order. If one can\'t run, it tries the next.'));
    expect(tester.widget<TickBox>(find.byKey(const Key('gpu-on-colab'))).value, isTrue);
    expect(tester.widget<TickBox>(find.byKey(const Key('gpu-on-kaggle'))).value, isFalse);
    expect(tester.widget<TickBox>(find.byKey(const Key('gpu-on-manual'))).value, isFalse);
    expect(find.text('Colab in your browser (manual)'), findsOneWidget);
    expect(find.byKey(const Key('gpu-row-local')), findsOneWidget);
    expect(tester.widget<TickBox>(find.byKey(const Key('gpu-on-local'))).onChanged, isNull);
    expect(text(tester, 'gpu-local-reason'), startsWith('This Mac has 8 GB of memory'));
    expect(find.textContaining('Kodama used'), findsNothing);
    expect(find.byKey(const Key('colab-plan')), findsOneWidget);
    expect(find.byKey(const Key('colab-signin')), findsNothing); // still on step 2
    await next(tester);

    // 3. keys + sign-in
    expect(find.byKey(const Key('key-gemini')), findsOneWidget);
    expect(find.text('Kaggle API token (optional)'), findsOneWidget); // always offered: a token ticks Kaggle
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

  testWidgets('wizard: Kaggle ticked asks for the token; a failed check shows what to do', (tester) async {
    final api = FakeEngineApi([])
      ..tests['kaggle'] = const ProviderTest(
          id: 'kaggle', ok: false, code: 'gpu_account', message: 'Kaggle needs a phone-verified account.',
          action: 'Verify your phone at kaggle.com → Settings.');
    await pumpWizard(tester, await fakeScope(api: api));
    await next(tester);
    await tester.tap(find.byKey(const Key('gpu-on-colab'))); // off
    await settle(tester);
    await tester.tap(find.byKey(const Key('gpu-on-kaggle'))); // on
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

  testWidgets('settings: Colab shows who is signed in + Sign out and what Kodama used; Manual no quota', (tester) async {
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
    // v1.0.3: connected → what Kodama used; Manual has its description, no quota
    expect(find.descendant(of: find.byKey(const Key('gpu-status-colab')),
        matching: find.text('Kodama used ~0.4 of 100 units this month')), findsOneWidget);
    expect(find.textContaining('You open Kodama\'s notebook in Colab yourself'), findsOneWidget);
    expect(find.byKey(const Key('gpu-status-manual')), findsNothing);

    await tester.tap(find.byKey(const Key('colab-signout')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('confirm-colab-signout')));
    await settle(tester);
    expect(api.signins, ['signout']);
    expect(find.byKey(const Key('colab-signed-in')), findsNothing);
    expect(find.byKey(const Key('colab-signin')), findsOneWidget);
  });
}
