// v1.0.7: the whole app in Dark (the real KodamaApp: theme, BrandBrightness, router) draws every screen with no
// exception: Library, the add-videos list, Watch & review with an open line + the Fix menu + the Fixes tab, every
// Settings tab, the setup wizard and a dialog. Plus the startup safety net (Light fallback + the error shown).
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kodama/app/router.dart';
import 'package:kodama/core/prefs/app_prefs.dart';
import 'package:kodama/core/ui/brand.dart';
import 'package:kodama/core/ui/safe_start.dart';
import 'package:kodama/features/review/data/dub_player.dart';
import 'package:kodama/main.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, settle;
import 'review_helpers.dart';
import 'review_screen_test.dart' show clips;

Future<ProviderContainer> pumpApp(WidgetTester tester, FakeEngineApi api,
    {Map<String, Object> prefs = const {'setup_done': true, 'appearance': 'dark'}, FakeDesktop? desktop,
    StartupGuard? guard}) async {
  await tester.binding.setSurfaceSize(const Size(1280, 820));
  final scope = await fakeScope(api: api, prefs: prefs, desktop: desktop);
  await tester.pumpWidget(ProviderScope(retry: (_, _) => null, overrides: [
    ...scope,
    playerFactoryProvider.overrideWithValue(FakePlayer.new),
    clipPlayerProvider.overrideWithValue(clips),
    if (guard != null) startupGuardProvider.overrideWithValue(guard),
  ], child: const KodamaApp()));
  await settle(tester);
  return ProviderScope.containerOf(tester.element(find.byType(KodamaApp)));
}

/// Unmounts the app (its providers and their timers go with it).
Future<void> close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 6));
}

Future<void> go(WidgetTester tester, ProviderContainer c, String to) async {
  c.read(routerProvider).go(to);
  await settle(tester);
  await tester.pump(const Duration(milliseconds: 300));
  await settle(tester);
}

void dark(WidgetTester tester, String where) {
  final e = tester.takeException();
  expect(e, isNull, reason: '$where: ${e is FlutterError ? e.toStringDeep() : e}');
  expect(Brand.isDark, isTrue, reason: where);
  expect(find.byKey(const Key('build-error')), findsNothing, reason: where);
}

void main() {
  tearDown(() => Brand.isDark = false);

  testWidgets('Dark: every screen draws with no exception', (tester) async {
    final api = demoApi()..sources['/v/a.mkv'] = sourceJson(canSubtitle: true);
    final c = await pumpApp(tester, api, desktop: FakeDesktop(picked: ['/v/a.mkv']));
    expect(find.byType(MacosWindow), findsOneWidget);
    dark(tester, 'Library');

    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 500));
    await settle(tester);
    expect(find.byKey(const Key('include-0')), findsOneWidget);
    dark(tester, 'add-videos list');

    await go(tester, c, '/review/j_done');
    await openLine(tester, 2);
    await tester.tap(find.byKey(const Key('fix-2')));
    await settle(tester);
    expect(find.byKey(const Key('fixmenu-2-wrong_voice')), findsOneWidget);
    dark(tester, 'Watch & review: an open line and the Fix menu');
    await tester.tap(find.byKey(const Key('fixmenu-2-keep_original')));
    await settle(tester);
    await tab(tester, 'fixes');
    expect(find.byKey(const Key('fixrow-2')), findsOneWidget);
    dark(tester, 'Fixes tab');

    await go(tester, c, '/settings');
    for (final k in ['tab-general', 'tab-ai', 'tab-storage', 'advanced']) {
      await tester.tap(find.byKey(Key(k)));
      await settle(tester);
      dark(tester, 'Settings $k');
    }
    // a dialog: Settings → Advanced → Uninstall Kodama…
    final un = find.byKey(const Key('uninstall'));
    await tester.ensureVisible(un);
    await tester.pump();
    await tester.tap(un);
    await settle(tester);
    expect(find.byKey(const Key('uninstall-cancel')), findsOneWidget);
    dark(tester, 'the uninstall dialog');
    await tester.tap(find.byKey(const Key('uninstall-cancel')));
    await settle(tester);

    await go(tester, c, '/settings/about');
    dark(tester, 'About');
    await go(tester, c, '/setup');
    dark(tester, 'setup wizard');
    await close(tester);
  });

  testWidgets('a build error while starting in Dark: Light at once, the error shown, Dismiss', (tester) async {
    SharedPreferences.setMockInitialValues({'appearance': 'dark'});
    final sp = await SharedPreferences.getInstance();
    final guard = StartupGuard(sp);
    final saved = FlutterError.onError;
    guard.begin();
    expect(sp.getString(StartupGuard.pending), 'dark');
    final c = await pumpApp(tester, demoApi(), guard: guard);
    guard.onFallback = () => c.read(prefsProvider.notifier).setAppearance('light');
    guard.fail('Null check operator used on a null value');
    FlutterError.onError = saved;
    await settle(tester);
    expect(find.byKey(const Key('startup-problem')), findsOneWidget);
    expect(find.textContaining('switched to the Light appearance'), findsOneWidget);
    expect(find.textContaining('Null check operator'), findsOneWidget);
    expect(c.read(prefsProvider).appearance, 'light');
    expect(Brand.isDark, isFalse);
    await tester.tap(find.byKey(const Key('startup-problem-dismiss')));
    await settle(tester);
    expect(find.byKey(const Key('startup-problem')), findsNothing);
    await close(tester);
  });

  test('a Dark start that never confirmed: the next start uses Light and says why; a good start confirms', () async {
    SharedPreferences.setMockInitialValues({'appearance': 'dark'});
    final sp = await SharedPreferences.getInstance();
    final saved = FlutterError.onError;
    StartupGuard(sp).begin(); // crashed before confirming
    final next = StartupGuard(sp)..begin();
    FlutterError.onError = saved;
    expect(sp.getString('appearance'), 'light');
    expect(next.problem.value, contains('did not start correctly last time with the Dark appearance'));
    expect(sp.getString(StartupGuard.pending), isNull);
    // a Dark start that ran fine is confirmed and stays Dark
    await sp.setString('appearance', 'dark');
    final ok = StartupGuard(sp)..begin();
    FlutterError.onError = saved;
    ok.confirm();
    final after = StartupGuard(sp)..begin();
    FlutterError.onError = saved;
    expect(sp.getString('appearance'), 'dark');
    expect(after.problem.value, isNull);
  });

  testWidgets('a widget that fails to build shows its error on a light box, never a blank area', (tester) async {
    final d = FlutterErrorDetails(exception: StateError('boom'));
    await tester.pumpWidget(StartupGuard.errorBox(d));
    expect(find.textContaining('could not draw this part'), findsOneWidget);
    expect(find.textContaining('boom'), findsOneWidget);
  });
}
