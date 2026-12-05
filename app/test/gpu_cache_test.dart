import 'package:aidub_studio/app/window.dart';
import 'package:aidub_studio/core/api/models.dart';
import 'package:aidub_studio/core/ui/tick_box.dart';
import 'package:aidub_studio/features/settings/presentation/settings_screen.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, settle, text;

const colabNo = EnvCache(
    available: false,
    status: 'unavailable',
    message: "Not available yet: keeping a copy on Google Drive needs Kodama's own Google sign-in (planned for version 2).");

/// M7c: Settings → "Speed up GPU setup": off by default, Kaggle on / off, the space used and Delete, problems in
/// plain words, Colab "Not available yet" with its reason; at the minimum window size, light and dark.
void main() {
  Future<void> pump(WidgetTester tester, FakeEngineApi api, {Size size = const Size(1100, 3400), bool dark = false}) async {
    await tester.binding.setSurfaceSize(size);
    await tester.pumpWidget(ProviderScope(
      retry: (_, _) => null,
      overrides: await fakeScope(api: api),
      child: MacosApp(
        theme: MacosThemeData.light(),
        darkTheme: MacosThemeData.dark(),
        themeMode: dark ? ThemeMode.dark : ThemeMode.light,
        home: const SettingsView(initialTab: 1),
        debugShowCheckedModeBanner: false,
      ),
    ));
    await settle(tester);
  }

  TickBox box(WidgetTester tester, String p) => tester.widget<TickBox>(find.byKey(Key('gpu-cache-$p-toggle')));

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.ensureVisible(find.byKey(Key(key)));
    await tester.tap(find.byKey(Key(key)));
    await settle(tester);
  }

  testWidgets('off by default; Colab not available yet, with its reason', (tester) async {
    final api = FakeEngineApi([]);
    await pump(tester, api);
    expect(find.text('Speed up GPU setup'), findsOneWidget);
    expect(box(tester, 'kaggle').value, isFalse);
    expect(box(tester, 'colab').value, isFalse);
    expect(box(tester, 'colab').onChanged, isNull); // cannot be turned on
    expect(text(tester, 'gpu-cache-colab-note'), startsWith('Not available yet:'));
    await tap(tester, 'gpu-cache-colab-toggle');
    expect(api.calls.where((c) => c.startsWith('env cache colab')), isEmpty);
  });

  testWidgets('Kaggle turns on and off', (tester) async {
    final api = FakeEngineApi([]);
    await pump(tester, api);
    await tap(tester, 'gpu-cache-kaggle-toggle');
    expect(api.calls, contains('env cache kaggle true'));
    expect(box(tester, 'kaggle').value, isTrue);
    expect(text(tester, 'gpu-cache-kaggle-note'), 'On. The next Kaggle run stores the copy.');
    await tap(tester, 'gpu-cache-kaggle-toggle');
    expect(api.calls, contains('env cache kaggle false'));
    expect(box(tester, 'kaggle').value, isFalse);
  });

  testWidgets('the space used and Delete (after a confirmation); off keeps the copy', (tester) async {
    final api = FakeEngineApi([])
      ..gpu = const GpuSettings(envCache: {'kaggle': EnvCache(status: 'on', bytes: 2900000000), 'colab': colabNo});
    await pump(tester, api);
    expect(text(tester, 'gpu-cache-kaggle-note'), 'Uses 2.9 GB in one of your private Kaggle notebooks.');
    await tap(tester, 'gpu-cache-kaggle-toggle');
    expect(box(tester, 'kaggle').value, isFalse);
    expect(find.byKey(const Key('gpu-cache-kaggle-delete')), findsOneWidget);
    await tap(tester, 'gpu-cache-kaggle-delete');
    expect(find.text('Delete the stored GPU setup?'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm-delete-gpu-cache')));
    await settle(tester);
    expect(api.calls, contains('env cache kaggle delete'));
    expect(find.byKey(const Key('gpu-cache-kaggle-delete')), findsNothing);
  });

  testWidgets('a problem note at the minimum window size, light and dark, no overflow', (tester) async {
    for (final dark in [false, true]) {
      final api = FakeEngineApi([])
        ..gpu = const GpuSettings(envCache: {
          'kaggle': EnvCache(status: 'on', message: 'The last run could not store the copy; the next run tries again.'),
          'colab': colabNo,
        });
      await pump(tester, api, size: Size(AppWindow.minSize.width, 3400), dark: dark);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('gpu-cache-kaggle-problem')), findsOneWidget);
      expect(find.byKey(const Key('gpu-cache-colab-problem')), findsNothing); // "not available" is a note, not a problem
    }
  });
}
