import 'core/ui/brand.dart';
import 'core/ui/safe_start.dart';
import 'dart:async';
import 'dart:io' show exit, stderr, stdout;
import 'dart:ui';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app/router.dart';
import 'core/engine/engine_providers.dart';
import 'core/platform/background.dart';
import 'core/prefs/app_prefs.dart';
import 'core/engine/runtime.dart';
import 'core/uninstall.dart';
import 'core/prefs/file_prefs.dart';
import 'features/settings/data/keys_store.dart';
import 'features/settings/application/key_handover.dart';
import 'features/shell/background_controller.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (args.contains('--uninstall')) {
    // Windows uninstaller (tool/windows/kodama.iss): the same removal as Settings → Uninstall, without a window.
    await useHomePrefs();
    final prefs = await SharedPreferences.getInstance();
    await Uninstaller(keys: KeysStore(), prefs: prefs).run({'app_data', 'keys', 'models'});
    exit(0);
  }
  if (args.contains('--install-tools')) {
    // CI (app/tool/check_tools_install.sh): the first-run tools install of a release build, headless, with the same
    // code the setup wizard runs. Exit 0 only when the runtime is ready (Python, engine, ffmpeg + ffprobe).
    final rt = RuntimePaths.bundled();
    if (rt == null) {
      stderr.writeln('Not a release build (no bundled engine).');
      exit(2);
    }
    try {
      await for (final s in RuntimeInstaller(rt).install()) {
        stdout.writeln('step ${s.step}: ${s.label}${s.detail.isEmpty ? '' : ' · ${s.detail}'}');
      }
    } on InstallError catch (e) {
      stderr.writeln('${e.message}\n${e.action}\n${e.details}');
      exit(1);
    }
    stdout.writeln(rt.ready ? 'ready' : 'not ready: ${rt.problems().join(' ')}');
    exit(rt.ready ? 0 : 1);
  }
  await const MacosWindowUtilsConfig().apply();
  MediaKit.ensureInitialized(); // the review player (mpv)
  await useHomePrefs(); // $KODAMA_HOME: settings in <KODAMA_HOME>/app_settings.json, never the real ones
  final prefs = await SharedPreferences.getInstance();
  // v1.0.7: a bad appearance can never lock the user out (Light fallback + the error shown)
  final guard = StartupGuard(prefs)..begin();
  ErrorWidget.builder = StartupGuard.errorBox;
  final container = ProviderContainer(overrides: [
    sharedPrefsProvider.overrideWithValue(prefs),
    startupGuardProvider.overrideWithValue(guard),
  ]);
  guard.onFallback = () => container.read(prefsProvider.notifier).setAppearance('light');
  unawaited(container.read(engineSupervisorProvider).start());
  container.listen(keyHandoverProvider, (_, _) {}); // keys go to every engine that comes up
  container.read(backgroundControllerProvider); // M8c: menu bar / tray, keep running when the window closes
  runApp(UncontrolledProviderScope(container: container, child: const KodamaApp()));
}

class KodamaApp extends ConsumerStatefulWidget {
  const KodamaApp({super.key});

  @override
  ConsumerState<KodamaApp> createState() => _KodamaAppState();
}

class _KodamaAppState extends ConsumerState<KodamaApp> {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    // Quit (Cmd-Q, or closing the window when nothing is dubbing): while dubbing, ask first (M8c: keep running
    // in the background, or pause and quit); then stop the engine. Remote GPU runs go on and are re-attached.
    _lifecycle = AppLifecycleListener(onExitRequested: () async {
      if (!await ref.read(backgroundControllerProvider).confirmQuit()) return AppExitResponse.cancel;
      ref.read(startupGuardProvider)?.confirm(); // a quit right after opening is not a failed start
      await ref.read(engineSupervisorProvider).stop();
      return AppExitResponse.exit;
    });
    BrandBrightness.onChange = (dark) => ref.read(backgroundHostProvider).setDarkSurfaces(dark);
    // Appearance for the native parts too (window frame, alerts, menu-bar menu); System = macOS decides
    ref.listenManual(prefsProvider.select((p) => p.appearance),
        (_, a) => ref.read(backgroundHostProvider).setAppearance(a), fireImmediately: true);
    // "About Kodama" in the app menu (AppDelegate.showAbout) opens the in-app About page.
    _menu.setMethodCallHandler((call) async {
      if (call.method == 'about') ref.read(routerProvider).go('/settings/about');
    });
  }

  static const _menu = MethodChannel('kodama/menu');

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MacosApp.router(
        title: 'Kodama',
        theme: Brand.light(),
        darkTheme: Brand.dark(),
        // Settings → General → Appearance; System follows macOS live
        themeMode: switch (ref.watch(prefsProvider.select((p) => p.appearance))) {
          'light' => ThemeMode.light,
          'dark' => ThemeMode.dark,
          _ => ThemeMode.system,
        },
        builder: (context, child) => StartupProblemBanner(
          guard: ref.watch(startupGuardProvider),
          child: BrandBrightness(child: child ?? const SizedBox()),
        ),
        debugShowCheckedModeBanner: false,
        routerConfig: ref.watch(routerProvider),
      );
}
