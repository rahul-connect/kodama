import 'dart:async';
import 'dart:ui';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app/router.dart';
import 'core/engine/engine_providers.dart';
import 'core/prefs/app_prefs.dart';
import 'features/settings/application/key_handover.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await const MacosWindowUtilsConfig().apply();
  MediaKit.ensureInitialized(); // the review player (mpv)
  final prefs = await SharedPreferences.getInstance();
  final container = ProviderContainer(overrides: [sharedPrefsProvider.overrideWithValue(prefs)]);
  unawaited(container.read(engineSupervisorProvider).start());
  container.listen(keyHandoverProvider, (_, _) {}); // keys go to every engine that comes up
  runApp(UncontrolledProviderScope(container: container, child: const DubStudioApp()));
}

class DubStudioApp extends ConsumerStatefulWidget {
  const DubStudioApp({super.key});

  @override
  ConsumerState<DubStudioApp> createState() => _DubStudioAppState();
}

class _DubStudioAppState extends ConsumerState<DubStudioApp> {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    // Quit (Cmd-Q or closing the window): stop the engine first. Remote GPU runs go on.
    _lifecycle = AppLifecycleListener(onExitRequested: () async {
      await ref.read(engineSupervisorProvider).stop();
      return AppExitResponse.exit;
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MacosApp.router(
        title: 'AI Dub Studio',
        theme: MacosThemeData.light(),
        darkTheme: MacosThemeData.dark(),
        themeMode: ThemeMode.system,
        debugShowCheckedModeBanner: false,
        routerConfig: ref.watch(routerProvider),
      );
}
