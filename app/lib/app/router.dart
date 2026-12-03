import 'package:go_router/go_router.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../core/prefs/app_prefs.dart';
import '../features/queue/presentation/queue_screen.dart';
import '../features/settings/presentation/settings_screen.dart';
import '../features/setup/presentation/setup_wizard.dart';
import 'shell.dart';

part 'router.g.dart';

/// First launch opens the setup wizard; it is re-runnable from Settings (`/setup`).
@Riverpod(keepAlive: true)
GoRouter router(Ref ref) => GoRouter(
      initialLocation: ref.read(prefsProvider).setupDone ? '/library' : '/setup',
      routes: [
        GoRoute(path: '/setup', pageBuilder: (c, s) => const NoTransitionPage(child: SetupWizard())),
        ShellRoute(
          builder: (context, state, child) => AppShell(location: state.uri.path, child: child),
          routes: [
            GoRoute(path: '/library', pageBuilder: (c, s) => const NoTransitionPage(child: QueueScreen())),
            GoRoute(path: '/settings', pageBuilder: (c, s) => const NoTransitionPage(child: SettingsScreen())),
          ],
        ),
      ],
    );
