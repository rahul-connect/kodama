import 'dart:async';
import 'package:kodama/core/ui/app_alert.dart';

import 'choice_banner.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'dart:ui' show AppExitType;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../app/router.dart';
import '../../core/api/models.dart';
import '../../core/engine/engine_providers.dart';
import '../../core/platform/background.dart';
import '../../core/platform/notify.dart';
import '../queue/presentation/m7e_dialogs.dart' show showLlmChoice;
import '../queue/application/queue_controller.dart';
import '../queue/presentation/job_tile.dart' show timeLeft;

/// M8c: Kodama keeps working without its window. While a job works (or will go on by itself), closing the window
/// keeps Kodama in the menu bar / tray with each job's progress, Open Kodama, Pause all and Quit. Quitting while
/// dubbing asks: "Keep running in the background" or "Pause and quit" — nothing is lost either way.
class BackgroundController {
  BackgroundController(this.ref) {
    host.onAction(_onAction);
    ref.read(notificationsProvider).onClick(_onNotification);
    ref.listen<QueueState>(queueProvider, (_, q) {
      update(q);
      _askChoices(q);
    }, fireImmediately: true);
  }

  /// Jobs already asked about (one notification per question).
  final Set<String> _asked = {};

  /// Is Kodama's window in front? (Tests set it.)
  bool Function() inFront =
      () => WidgetsBinding.instance.lifecycleState == null || WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  /// A job needs the user's choice: in the window the banners ask; with the window closed or behind other apps a
  /// notification "Kodama needs your choice" (a click opens the choice) and one Dock bounce. Never forces the window
  /// to the front.
  void _askChoices(QueueState q) {
    final need = {for (final v in q.jobs) if (v.job.needsChoice) v.job.id: v.job};
    _asked.removeWhere((id) => !need.containsKey(id)); // answered: a later question asks again
    final fresh = [for (final j in need.values) if (_asked.add(j.id)) j];
    if (fresh.isEmpty || inFront()) return;
    // one question per batch: one notification for every video that started waiting now
    final n = ref.read(notificationsProvider);
    final j = fresh.first;
    final body = need.length > 1 ? '${batchChoiceText(need.values.toList())}.' : '${j.title}: ${j.llmChoice?.why ?? 'the best language model isn\'t available'}.';
    unawaited(n.show('Kodama needs your choice', body, action: 'choice:${j.id}'));
    unawaited(n.bounce());
  }

  /// The user clicked the notification (macOS brought the window back): open the choice.
  void _onNotification(String action) {
    if (!action.startsWith('choice:')) return;
    final id = action.substring(7);
    final j = ref.read(queueProvider).jobs.map((v) => v.job).where((j) => j.id == id).firstOrNull;
    final ctx = rootNavigatorKey.currentContext;
    if (j == null || !j.needsChoice || ctx == null || !ctx.mounted) return;
    unawaited(showLlmChoice(ctx, ref.read, j));
  }

  final Ref ref;
  BackgroundHost get host => ref.read(backgroundHostProvider);
  bool _asking = false;
  String _last = '';

  List<Job> get busyJobs => ref.read(queueProvider).jobs.map((v) => v.job).where((j) => j.keepsKodamaBusy).toList();

  /// One line per busy job for the menu: "Grand Blue · S01E01 — 42 % · about 10 min left".
  static String line(JobView v) {
    final j = v.job;
    final what = switch (j) {
      Job(activity: final a?) => a.text,
      _ when j.needsChoice => 'Needs your choice',
      Job(state: JobState.paused) when j.waitsForComputer => switch (j.resumeReason) {
          'internet' => 'Waiting for internet…',
          'disk' => j.diskNeedGb != null ? 'Paused: needs about ${j.diskNeedGb} GB more space' : 'Paused: disk almost full',
          _ => 'Paused: battery low',
        },
      Job(state: JobState.paused) => 'Waiting',
      _ when j.isWaiting => j.statusLabel,
      _ => [
          j.statusLabel,
          if (j.progressPercent != null) '${j.progressPercent} %',
          if ((v.live?.etaS ?? j.etaNow) case final eta? when j.running) 'about ${timeLeft(eta)} left',
        ].join(' · '),
    };
    return '${j.title} — $what';
  }

  void update(QueueState q) {
    final busy = q.jobs.where((v) => v.job.keepsKodamaBusy).toList();
    final working = busy.where((v) => v.job.state != JobState.paused).toList();
    final pct = working.map((v) => v.job.progressPercent).whereType<int>().firstOrNull;
    final lines = busy.take(6).map(line).toList();
    if (busy.length > 6) lines.add('and ${busy.length - 6} more');
    final title = pct == null ? '' : '$pct %';
    final key = '${busy.isNotEmpty}|$title|${lines.join('\n')}|${working.isNotEmpty}';
    if (key == _last) return;
    _last = key;
    unawaited(host.setKeepOnClose(busy.isNotEmpty));
    unawaited(host.setTray(visible: busy.isNotEmpty, title: title, lines: lines, canPause: working.isNotEmpty));
  }

  void _onAction(String action) {
    switch (action) {
      case 'open':
        unawaited(host.showWindow());
      case 'pauseAll':
        unawaited(pauseAll());
      case 'quit':
        unawaited(quitFromMenu());
    }
  }

  Future<void> pauseAll() async {
    try {
      await ref.read(engineApiProvider)?.pauseAll();
    } on ApiError {
      // the engine is down: nothing runs anyway
    }
    await ref.read(queueProvider.notifier).refresh();
  }

  /// The menu's Quit: the same question as Cmd-Q, then quit for real.
  Future<void> quitFromMenu() async {
    if (await confirmQuit()) {
      await ref.read(engineSupervisorProvider).stop();
      await ServicesBinding.instance.exitApplication(AppExitType.required);
    }
  }

  /// True when Kodama may quit now. While dubbing it asks; "Keep running in the background" hides the window
  /// instead, "Pause and quit" pauses every job first (remote GPU runs go on; Resume re-attaches and collects them).
  Future<bool> confirmQuit({BuildContext? context}) async {
    if (busyJobs.isEmpty) return true;
    if (_asking) return false;
    final ctx = context ?? rootNavigatorKey.currentContext;
    if (ctx == null) return true;
    _asking = true;
    try {
      await host.showWindow();
      if (!ctx.mounted) return false;
      final n = busyJobs.length;
      final choice = await showMacosAlertDialog<String>(
        context: ctx,
        builder: (c) => AppAlertDialog(
          appIcon: const MacosIcon(CupertinoIcons.waveform, size: 48),
          title: Text(n == 1 ? 'Kodama is dubbing 1 video' : 'Kodama is dubbing $n videos', key: const Key('quit-title')),
          message: Text(
              'Keep it running in the menu bar, or pause and quit. Nothing is lost; Resume continues where it stopped.',
              key: const Key('quit-text'),
              textAlign: TextAlign.center,
              style: MacosTheme.of(c).typography.body.copyWith(fontWeight: FontWeight.w400)),
          horizontalActions: false,
          primaryButton: PushButton(
            key: const Key('quit-keep'),
            controlSize: ControlSize.large,
            onPressed: () => Navigator.of(c).pop('keep'),
            child: const Text('Keep running in the background'),
          ),
          secondaryButton: PushButton(
            key: const Key('quit-pause'),
            controlSize: ControlSize.large,
            secondary: true,
            onPressed: () => Navigator.of(c).pop('pause'),
            child: const Text('Pause and quit'),
          ),
        ),
      );
      switch (choice) {
        case 'pause':
          await pauseAll();
          return true;
        case 'keep':
          await host.hideWindow();
          return false;
        default:
          return false;
      }
    } finally {
      _asking = false;
    }
  }
}

final backgroundControllerProvider = Provider<BackgroundController>((ref) => BackgroundController(ref));
