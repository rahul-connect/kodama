import 'package:flutter/widgets.dart' show GlobalKey, NavigatorState, ValueKey;
import 'package:go_router/go_router.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../core/prefs/app_prefs.dart';
import '../features/about/about_screen.dart';
import '../features/queue/presentation/queue_screen.dart';
import '../features/review/presentation/review_screen.dart';
import '../features/settings/presentation/settings_screen.dart';
import '../features/setup/presentation/setup_wizard.dart';
import 'shell.dart';

part 'router.g.dart';

/// M8c: dialogs that are not started from a widget (the quit question from the menu bar / Cmd-Q).
final rootNavigatorKey = GlobalKey<NavigatorState>();

/// First launch opens the setup wizard; it is re-runnable from Settings (`/setup`).
@Riverpod(keepAlive: true)
GoRouter router(Ref ref) => GoRouter(
      navigatorKey: rootNavigatorKey,
      initialLocation: ref.read(prefsProvider).setupDone ? '/library' : '/setup',
      routes: [
        // `/setup?step=2`: "Finish setup" opens the first missing step (v1.0.3)
        GoRoute(
          path: '/setup',
          pageBuilder: (c, s) => NoTransitionPage(
            key: s.pageKey,
            child: SetupWizard(initialStep: int.tryParse(s.uri.queryParameters['step'] ?? '') ?? 0),
          ),
        ),
        ShellRoute(
          builder: (context, state, child) => AppShell(location: state.uri.path, child: child),
          routes: [
            GoRoute(path: '/library', pageBuilder: (c, s) => const NoTransitionPage(child: QueueScreen())),
            GoRoute(path: '/settings', pageBuilder: (c, s) => const NoTransitionPage(child: SettingsScreen())),
            GoRoute(
                path: '/settings/storage',
                pageBuilder: (c, s) => const NoTransitionPage(child: SettingsScreen(initialTab: 2))),
            GoRoute(path: '/settings/about', pageBuilder: (c, s) => const NoTransitionPage(child: AboutScreen())),
            GoRoute(
                path: '/settings/about/acknowledgements',
                pageBuilder: (c, s) => const NoTransitionPage(child: AcknowledgementsScreen())),
            GoRoute(
              path: '/review/:id',
              pageBuilder: (c, s) => NoTransitionPage(
                key: ValueKey('review-${s.pathParameters['id']}'),
                child: ReviewScreen(jobId: s.pathParameters['id']!),
              ),
            ),
          ],
        ),
      ],
    );
