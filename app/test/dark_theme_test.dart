import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:kodama/core/prefs/app_prefs.dart';
import 'package:kodama/core/ui/brand.dart';
import 'package:kodama/features/settings/presentation/settings_screen.dart';
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'm7d_test.dart' show pumpAt;
import 'queue_screen_test.dart' show fakeScope, settle;

double _lum(Color c) {
  double ch(double v) => v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
}

double contrast(Color a, Color b) {
  final (x, y) = (_lum(a), _lum(b));
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

/// The dark theme is built from tokens (Brand): text and status colours pass WCAG AA (4.5 : 1) on every dark surface;
/// the light theme keeps exactly the colours it had; Settings → General → Appearance switches at once and is remembered.
void main() {
  tearDown(() => Brand.isDark = false);

  test('dark: text, secondary text and the status tints pass WCAG AA on the canvas, the sidebar and cards', () {
    Brand.isDark = true;
    final fg = {
      'text': Brand.darkText, 'secondary': Brand.grey, 'warning': Brand.warning, 'error': Brand.error,
      'working': Brand.working, 'green': Brand.engineGreen, 'placeholder': Brand.placeholder.color!,
    };
    for (final bg in [Brand.darkWindow, Brand.darkCanvas, Brand.darkSidebar, Brand.darkCard]) {
      for (final e in fg.entries) {
        expect(contrast(e.value, bg), greaterThanOrEqualTo(4.5), reason: '${e.key} on $bg');
      }
    }
    // primary buttons invert: navy text on paper
    expect(contrast(Brand.ink, Brand.paper), greaterThanOrEqualTo(4.5));
    // borders are visible on cards (lighter than the card), not text
    expect(_lum(Brand.darkBorder), greaterThan(_lum(Brand.darkCard)));
    expect(_lum(Brand.darkSidebar), lessThan(_lum(Brand.darkCanvas)));
    expect(_lum(Brand.darkCard), greaterThan(_lum(Brand.darkCanvas)));
  });

  test('light keeps the system colours it always had', () {
    Brand.isDark = false;
    expect(Brand.warning.toARGB32(), CupertinoColors.systemOrange.color.toARGB32());
    expect(Brand.error.toARGB32(), CupertinoColors.systemRed.color.toARGB32());
    expect(Brand.working.toARGB32(), CupertinoColors.systemBlue.color.toARGB32());
    expect(Brand.engineGreen.toARGB32(), CupertinoColors.systemGreen.color.toARGB32());
    expect(Brand.grey.toARGB32(), CupertinoColors.systemGrey.color.toARGB32());
    expect(Brand.light().canvasColor, MacosThemeData.light(accentColor: AccentColor.graphite).canvasColor);
  });

  testWidgets('Settings → General: Appearance System / Light / Dark, remembered', (tester) async {
    final scope = await fakeScope(api: demoApi());
    await pumpAt(tester, const SettingsView(), scope);
    expect(find.byKey(const Key('appearance')), findsOneWidget);
    for (final l in ['System', 'Light', 'Dark']) {
      expect(find.text(l), findsOneWidget);
    }
    await tester.tap(find.byKey(const Key('appearance-dark')));
    await settle(tester);
    final c = ProviderScope.containerOf(tester.element(find.byType(SettingsView)));
    expect(c.read(prefsProvider).appearance, 'dark');
    expect(c.read(sharedPrefsProvider).getString('appearance'), 'dark'); // remembered
    await tester.tap(find.byKey(const Key('appearance-system')));
    await settle(tester);
    expect(c.read(prefsProvider).appearance, 'system');
  });

  testWidgets('switching Appearance applies at once, also to widgets that only read a token', (tester) async {
    final scope = await fakeScope(api: demoApi());
    final told = <bool>[];
    BrandBrightness.onChange = told.add;
    addTearDown(() => BrandBrightness.onChange = null);
    await tester.pumpWidget(ProviderScope(
      overrides: scope,
      child: Consumer(
        builder: (context, ref, _) => MacosApp(
          theme: Brand.light(),
          darkTheme: Brand.dark(),
          themeMode: switch (ref.watch(prefsProvider.select((p) => p.appearance))) {
            'dark' => ThemeMode.dark,
            'light' => ThemeMode.light,
            _ => ThemeMode.system,
          },
          builder: (context, child) => BrandBrightness(child: child!),
          home: const _TokenOnly(),
        ),
      ),
    ));
    await tester.pump();
    Color shown() => tester.widget<Text>(find.byKey(const Key('token'))).style!.color!;
    expect(shown().toARGB32(), CupertinoColors.systemOrange.color.toARGB32());
    final c = ProviderScope.containerOf(tester.element(find.byType(_TokenOnly)));
    await c.read(prefsProvider.notifier).setAppearance('dark');
    await tester.pump();
    await tester.pump();
    expect(shown(), isNot(CupertinoColors.systemOrange.color));
    expect(Brand.isDark, isTrue);
    expect(told.last, isTrue);
    await c.read(prefsProvider.notifier).setAppearance('light');
    await tester.pump();
    await tester.pump();
    expect(shown().toARGB32(), CupertinoColors.systemOrange.color.toARGB32());
  });
}

/// Reads a token and nothing else (no theme dependency): it must still follow a live switch.
class _TokenOnly extends StatelessWidget {
  const _TokenOnly();

  @override
  Widget build(BuildContext context) => Text('x', key: const Key('token'), style: TextStyle(color: Brand.warning));
}
