import 'dart:convert';
import 'dart:io';

import 'package:aidub_studio/app/shell.dart';
import 'package:aidub_studio/app/window.dart';
import 'package:aidub_studio/core/ui/app_button.dart';
import 'package:aidub_studio/core/ui/brand.dart';
import 'package:aidub_studio/features/about/about_screen.dart';
import 'package:aidub_studio/features/queue/presentation/queue_screen.dart';
import 'package:aidub_studio/features/settings/data/keys_store.dart';
import 'package:aidub_studio/features/settings/presentation/settings_screen.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, settle, text;
import 'setup_and_settings_test.dart' show pumpWizard;

/// A Keychain in memory (read / write / delete only).
class MemStorage implements FlutterSecureStorage {
  MemStorage([Map<String, String>? v]) : values = {...?v};
  final Map<String, String> values;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => values[key];

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => values.remove(key);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A Keychain where writing silently does nothing (e.g. access denied).
class _Counting extends MemStorage {
  _Counting(super.v);
  int reads = 0;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    reads++;
    return values[key];
  }
}

class _NoWrite extends MemStorage {
  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {}
}

Future<void> pumpThemed(
  WidgetTester tester,
  Widget child, {
  required Size size,
  bool dark = false,
  FakeEngineApi? api,
}) async {
  await tester.binding.setSurfaceSize(size);
  await tester.pumpWidget(
    ProviderScope(
      retry: (_, _) => null,
      overrides: await fakeScope(api: api ?? voicesApi()),
      child: MacosApp(
        theme: Brand.light(),
        darkTheme: Brand.dark(),
        themeMode: dark ? ThemeMode.dark : ThemeMode.light,
        home: MacosWindow(child: child),
        debugShowCheckedModeBanner: false,
      ),
    ),
  );
  await settle(tester);
}

void main() {
  test('the About version is the pubspec version', () {
    final v = RegExp(r'^version:\s*([\d.]+)', multiLine: true).firstMatch(File('pubspec.yaml').readAsStringSync())!;
    expect(appVersion, v.group(1));
  });

  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';
    testWidgets('About ($mode, 1000×680): mark, name, descriptor, version, tagline, why, your data, links, author', (
      tester,
    ) async {
      await pumpThemed(tester, const AboutView(), size: AppWindow.minSize, dark: dark);
      expect(find.byKey(const Key('about-mark')), findsOneWidget);
      expect(find.text('Kodama'), findsOneWidget);
      expect(text(tester, 'about-descriptor'), 'Emotion-aware video dubbing');
      expect(text(tester, 'about-version'), 'Version $appVersion');
      expect(text(tester, 'about-tagline'), 'Different language. Same emotion.');
      expect(find.byKey(const Key('about-what')), findsOneWidget);
      expect(find.text('Why Kodama'), findsOneWidget);
      expect(find.text('Made with'), findsNothing); // the credits are behind Acknowledgements
      expect(find.textContaining('IndexTTS2 · bilibili'), findsNothing);
      await tester.drag(find.byType(ListView), const Offset(0, -2000));
      await settle(tester);
      expect(find.text('Your data'), findsOneWidget);
      expect(find.textContaining('No account, no Kodama server, no tracking'), findsOneWidget);
      expect(find.text('Responsible use'), findsOneWidget);
      expect(find.textContaining("Don't publish or share dubbed copies."), findsOneWidget);
      for (final l in ['Website', 'GitHub', 'Report a problem', 'Licence']) {
        expect(find.byKey(Key('link-$l')), findsOneWidget);
      }
      expect(text(tester, 'about-author'), 'Made by Rahul Agarwal');
      await tester.tap(find.byKey(const Key('link-Report a problem')));
      expect(tester.takeException(), isNull);
    });

    testWidgets('Acknowledgements ($mode, 1000×680): every credit with its licence', (tester) async {
      await pumpThemed(tester, const AcknowledgementsView(), size: AppWindow.minSize, dark: dark);
      expect(find.textContaining('IndexTTS2 · bilibili'), findsOneWidget);
      await tester.drag(find.byType(ListView), const Offset(0, -2000));
      await settle(tester);
      expect(find.textContaining('Licence: GPL-3.0.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Library cards ($mode, 1000×680): Failed with an icon, Cancelled in grey, both removable', (
      tester,
    ) async {
      final api = FakeEngineApi([
        jobJson(
          'j_f',
          'failed',
          error: {
            'code': 'no_internet',
            'message': 'There is no internet connection.',
            'action': 'Check your Wi-Fi, then press Try again.',
          },
        ),
        jobJson('j_c', 'failed', error: {'code': 'cancelled', 'message': 'You cancelled this job.', 'action': ''}),
      ]);
      await pumpThemed(tester, const QueueView(), size: AppWindow.minSize, dark: dark, api: api);
      expect(tester.takeException(), isNull); // nothing overflows at the minimum size
      await tester.binding.setSurfaceSize(Size(AppWindow.minSize.width, 1600)); // same width, all cards in view
      await settle(tester);
      expect(find.text('Failed'), findsOneWidget);
      expect(find.text('Cancelled'), findsOneWidget);
      expect(find.text('What to do: Check your Wi-Fi, then press Try again.'), findsOneWidget);
      expect(find.byKey(const Key('log-j_f')), findsOneWidget);
      expect(find.byKey(const Key('log-j_c')), findsNothing);
      expect(find.byKey(const Key('remove-j_f')), findsOneWidget);
      expect(find.byKey(const Key('remove-j_c')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('setup wizard first screen (1000×680): mark + Kodama + tagline', (tester) async {
    await pumpWizard(tester, await fakeScope(api: FakeEngineApi([])));
    await tester.binding.setSurfaceSize(AppWindow.minSize);
    await settle(tester);
    expect(find.byKey(const Key('brand-mark')), findsOneWidget);
    expect(text(tester, 'brand-name'), 'Kodama');
    expect(text(tester, 'brand-tagline'), 'Different language. Same emotion.');
    await tester.tap(find.byKey(const Key('next')));
    await settle(tester);
    expect(find.text('Set up Kodama'), findsOneWidget);
    expect(find.byKey(const Key('brand-mark')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the sidebar has Library and Settings only (voices work in the background)', (tester) async {
    await tester.binding.setSurfaceSize(AppWindow.minSize);
    await tester.pumpWidget(
      ProviderScope(
        overrides: await fakeScope(api: FakeEngineApi([])),
        child: const MacosApp(
          home: AppShell(location: '/library', child: SizedBox()),
          debugShowCheckedModeBanner: false,
        ),
      ),
    );
    await settle(tester);
    expect(find.text('Library'), findsOneWidget);
    expect(find.text('Settings'), findsOneWidget);
    expect(find.text('Voices'), findsNothing);
    // a quiet header: the mark + "Kodama" above Library
    expect(find.descendant(of: find.byKey(const Key('sidebar-header')), matching: find.byType(KodamaMark)), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('sidebar-header')), matching: find.text('Kodama')), findsOneWidget);
    expect(tester.getTopLeft(find.byKey(const Key('sidebar-header'))).dy, lessThan(tester.getTopLeft(find.text('Library')).dy));
    // vermilion only on the selected item's icon
    final icons = tester.widgetList<MacosIcon>(find.descendant(of: find.byType(SidebarItems), matching: find.byType(MacosIcon)));
    expect(icons.map((i) => i.color).toList(), [Brand.vermilion, CupertinoColors.systemGrey]);
  });

  for (final dark in [false, true]) {
    testWidgets('primary buttons are ${dark ? 'paper' : 'ink'}, never the accent (${dark ? 'dark' : 'light'})', (tester) async {
      await pumpThemed(
        tester,
        Center(child: AppButton(key: const Key('b'), controlSize: ControlSize.large, onPressed: () {}, child: const Text('Dub'))),
        size: AppWindow.minSize,
        dark: dark,
      );
      final box = tester.widget<DecoratedBox>(find.descendant(of: find.byKey(const Key('b')), matching: find.byType(DecoratedBox)).first);
      expect((box.decoration as BoxDecoration).color, dark ? Brand.paper : Brand.ink);
      final style = tester.widget<DefaultTextStyle>(find.ancestor(of: find.text('Dub'), matching: find.byType(DefaultTextStyle)).first).style;
      expect(style.color, dark ? Brand.ink : CupertinoColors.white);
    });
  }

  testWidgets('Settings → Advanced: saved character voices with their size; Clear after confirming', (tester) async {
    final api = voicesApi();
    await tester.binding.setSurfaceSize(const Size(1100, 2400));
    await tester.pumpWidget(
      ProviderScope(
        retry: (_, _) => null,
        overrides: await fakeScope(api: api),
        child: const MacosApp(home: SettingsView(), debugShowCheckedModeBanner: false),
      ),
    );
    await settle(tester);
    await tester.ensureVisible(find.byKey(const Key('advanced')));
    await tester.tap(find.byKey(const Key('advanced')));
    await settle(tester);
    expect(text(tester, 'saved-voices'), 'Saved character voices: 7 MB');
    await tester.ensureVisible(find.byKey(const Key('clear-voices')));
    await tester.tap(find.byKey(const Key('clear-voices')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('confirm-clear-voices')));
    await settle(tester);
    expect(api.calls, contains('delete series s_hajime-no-ippo'));
    expect(api.calls, isNot(contains('delete series s_naruto'))); // nothing saved there
  });

  test('keys saved before the rename move to the Kodama Keychain items once', () async {
    final now = MemStorage(), old = MemStorage({'key.gemini': 'g-old', 'key.kaggle': 'k-old'});
    final store = KeysStore(now, old);
    expect(await store.readAll(), {
      'gemini': 'g-old', 'groq': null, 'openai': null, 'anthropic': null, 'openrouter': null, 'custom': null,
      'kaggle': 'k-old',
    });
    expect(old.values, isEmpty);
    await store.write('gemini', 'g-new');
    final stale = MemStorage({'key.gemini': 'stale'});
    expect((await KeysStore(now, stale).readAll())['gemini'], 'g-new'); // new wins
    expect(stale.values, isEmpty); // the old item goes once the new one reads back
  });

  test('M8b: all keys live in ONE Keychain item (macOS asks once); the three old items move into it', () async {
    final now = _Counting({'key.gemini': 'g', 'key.groq': 'q', 'key.kaggle': 'k'});
    final store = KeysStore(now, MemStorage());
    final got = await store.readAll();
    expect([got['gemini'], got['groq'], got['kaggle']], ['g', 'q', 'k']);
    expect(now.values.keys, ['keys']); // the per-key items are gone once the combined one reads back
    expect(jsonDecode(now.values['keys']!), {'gemini': 'g', 'groq': 'q', 'kaggle': 'k'});
    final reads = now.reads;
    await store.readAll();
    await store.write('openai', 'o');
    expect(now.reads, reads); // read once per run, then kept in memory: no further Keychain prompts
    expect((await KeysStore(now, MemStorage()).readAll())['openai'], 'o');
    await store.write('groq', null);
    expect(jsonDecode(now.values['keys']!), {'gemini': 'g', 'kaggle': 'k', 'openai': 'o'});
    await store.deleteAll();
    expect(now.values, isEmpty);
  });

  test('an old Keychain item stays when the new one cannot be read back', () async {
    final now = _NoWrite(), old = MemStorage({'key.groq': 'q-old'});
    await KeysStore(now, old).readAll();
    expect(old.values, {'key.groq': 'q-old'});
  });
}
