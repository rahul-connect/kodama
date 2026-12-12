// v1.0.3 setup wizard clarity: usage only once connected (Colab plan), "How to dub" ticks in order, the manual and
// "This computer" rows, and the Library's "Finish setup" banner after "Skip for now".
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:kodama/app/window.dart';
import 'package:kodama/core/api/models.dart';
import 'package:kodama/core/ui/app_button.dart';
import 'package:kodama/features/queue/presentation/queue_screen.dart';
import 'package:kodama/features/settings/presentation/settings_screen.dart';
import 'package:kodama/features/setup/presentation/setup_wizard.dart';
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'm7d_test.dart' show pumpAt, scrollTo, warn;
import 'queue_screen_test.dart' show fakeScope, settle;
import 'review_helpers.dart' show pickMenu;

/// The Library inside a router, so "Finish setup" can open the wizard at a step.
Future<void> pumpLibrary(WidgetTester tester, List<Override> scope) async {
  await tester.binding.setSurfaceSize(AppWindow.minSize);
  final router = GoRouter(initialLocation: '/library', routes: [
    GoRoute(path: '/library', builder: (c, s) => const MacosWindow(child: QueueView())),
    GoRoute(
      path: '/setup',
      builder: (c, s) => Text('SETUP step ${s.uri.queryParameters['step']}', textDirection: TextDirection.ltr),
    ),
  ]);
  await tester.pumpWidget(ProviderScope(
    retry: (_, _) => null,
    overrides: scope,
    child: MacosApp.router(routerConfig: router, debugShowCheckedModeBanner: false),
  ));
  await settle(tester);
}

Map<String, dynamic> withKaggle(Map<String, dynamic> sys) => {
  ...sys,
  'providers': {
    'gpu': [
      for (final p in (sys['providers'] as Map)['gpu'] as List)
        (p as Map)['id'] == 'kaggle'
            ? {'id': 'kaggle', 'status': 'ready', 'usage': {'used': 3.2, 'unit': 'hours', 'per': 'week', 'limit': 30}}
            : p,
    ],
  },
};

void main() {
  test('usage text: Kodama\'s own use; a monthly total only with a limit (Colab Free has none)', () {
    expect(const GpuUsage(used: 1.42, unit: 'compute units', per: 'month').text, 'Kodama used ~1.4 units this month');
    expect(const GpuUsage(used: 1.42, unit: 'compute units', per: 'month', limit: 500).text,
        'Kodama used ~1.4 of 500 units this month');
    expect(const GpuUsage(used: 3.2, unit: 'hours', per: 'week', limit: 30).text, 'Kodama used ~3.2 of 30 hours this week');
  });

  testWidgets('Settings: no numbers before an account is connected; Kaggle connected shows its hours; the Colab plan',
      (tester) async {
    final api = FakeEngineApi([]); // Colab signed out, no Kaggle token
    await pumpAt(tester, const SettingsView(initialTab: 1), await fakeScope(api: api), size: const Size(1000, 4000));
    expect(find.textContaining('Kodama used'), findsNothing);
    await scrollTo(tester, 'colab-plan-pro_plus');
    await tester.tap(find.byKey(const Key('colab-plan-pro_plus')));
    await settle(tester);
    expect(api.calls, contains('colab plan pro_plus'));
    expect(api.gpu.colabPlan, 'pro_plus');

    final connected = FakeEngineApi([])
      ..colabAccount = 'me@example.com'
      ..sys = SystemInfo.fromJson(withKaggle(capableSystem('mps')));
    await pumpAt(tester, const SettingsView(initialTab: 1), await fakeScope(api: connected),
        size: const Size(1000, 4000));
    expect(find.text('Kodama used ~3.2 of 30 hours this week'), findsOneWidget);
    expect(find.text('Kodama used ~0.4 of 100 units this month'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('wizard: a Kaggle token ticks Kaggle in "How to dub"', (tester) async {
    final api = FakeEngineApi([]);
    final scope = await fakeScope(api: api);
    await tester.binding.setSurfaceSize(AppWindow.minSize);
    final router = GoRouter(initialLocation: '/setup', routes: [
      GoRoute(path: '/setup', builder: (c, s) => const SetupWizard()),
      GoRoute(path: '/library', builder: (c, s) => const Text('LIBRARY', textDirection: TextDirection.ltr)),
    ]);
    await tester.pumpWidget(ProviderScope(
      retry: (_, _) => null,
      overrides: scope,
      child: MacosApp.router(routerConfig: router, debugShowCheckedModeBanner: false),
    ));
    await settle(tester);
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byKey(const Key('next')));
      await settle(tester);
    }
    await tester.enterText(find.byKey(const Key('key-kaggle')), '{"username":"x","key":"y"}');
    await tester.tap(find.byKey(const Key('next')));
    await settle(tester);
    if (find.byKey(const Key('explain-keychain-ok')).evaluate().isNotEmpty) {
      await tester.tap(find.byKey(const Key('explain-keychain-ok')));
      await settle(tester);
    }
    await tester.tap(find.byKey(const Key('back')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('back')));
    await settle(tester);
    expect(find.descendant(of: find.byKey(const Key('gpu-row-kaggle')), matching: find.text('2nd')), findsOneWidget);
  });

  testWidgets('after Skip for now: the banner says what is missing and opens the wizard at that step', (tester) async {
    final api = FakeEngineApi([])..llmConfigured = {};
    await pumpLibrary(tester, await fakeScope(api: api, prefs: {'setup_done': true, 'gpu_order': ['colab']}));
    expect(find.text('Finish setup to start dubbing: a language model key and a GPU account.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('finish-setup-go')));
    await settle(tester);
    expect(find.text('SETUP step 2'), findsOneWidget);
  });

  testWidgets('nothing ticked: Finish setup opens "How to dub"; a complete setup shows no banner', (tester) async {
    await pumpLibrary(
        tester, await fakeScope(api: FakeEngineApi([]), prefs: {'setup_done': true, 'gpu_order': <String>[]}));
    expect(find.text('Finish setup to start dubbing: a GPU account.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('finish-setup-go')));
    await settle(tester);
    expect(find.text('SETUP step 1'), findsOneWidget);

    final done = FakeEngineApi([])..colabAccount = 'me@example.com';
    await pumpLibrary(tester, await fakeScope(api: done, prefs: {'setup_done': true, 'gpu_order': ['colab']}));
    expect(find.byKey(const Key('finish-setup')), findsNothing);
  });

  testWidgets('a key but no GPU account: Dub stays visible but off with the reason; subtitles only works', (tester) async {
    final api = FakeEngineApi([]); // Gemini key, Colab signed out
    api.sources['/Users/me/Videos/ep1.mkv'] = sourceJson(canSubtitle: true);
    await pumpAt(
      tester,
      const QueueView(),
      await fakeScope(
        api: api,
        desktop: FakeDesktop(picked: ['/Users/me/Videos/ep1.mkv']),
        prefs: {'setup_done': true, 'gpu_order': ['colab']},
      ),
    );
    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    expect(warn(tester, 'setup-blocker'),
        'Finish setup to dub: a GPU account is missing. "Only English subtitles" works already.');
    expect(tester.widget<AppButton>(find.byKey(const Key('dub'))).onPressed, isNull);
    await pickMenu(tester, 'mode-0', 'subs');
    expect(find.byKey(const Key('setup-blocker')), findsNothing);
    await tester.tap(find.byKey(const Key('dub')));
    await settle(tester);
    expect(api.calls, contains('create'));
  });
}
