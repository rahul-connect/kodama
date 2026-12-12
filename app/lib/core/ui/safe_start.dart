import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v1.0.7 safety net: a bad appearance setting can never lock the user out.
/// - A start with Dark (or System) is "unconfirmed" until the window has drawn and run for a few seconds without an
///   error. If the previous start never got there (the app crashed or was killed), this start uses Light.
/// - A build error while starting switches to Light at once and shows what went wrong ([problem]).
/// - Any widget that fails to build shows its error on a plain light box ([errorBox]), never a blank window.
class StartupGuard {
  StartupGuard(this.sp, {this.confirmAfter = const Duration(seconds: 4)});

  final SharedPreferences sp;
  final Duration confirmAfter;

  /// Shown at the top of the window until dismissed: why Kodama switched to Light.
  final problem = ValueNotifier<String?>(null);

  /// Called when Kodama has to fall back to Light while running (main.dart saves it through the prefs notifier).
  void Function()? onFallback;

  static const look = 'appearance';
  static const pending = 'appearance_unconfirmed';
  bool _watching = true;
  Timer? _timer;

  /// Before runApp.
  void begin() {
    final last = sp.getString(pending);
    if (last != null && last != 'light') {
      sp.setString(look, 'light');
      sp.remove(pending);
      problem.value = 'Kodama did not start correctly last time with the ${last == 'dark' ? 'Dark' : 'System'} '
          'appearance, so it uses Light now. You can change it in Settings → General.';
    } else {
      final a = sp.getString(look) ?? 'system';
      if (a != 'light') sp.setString(pending, a);
    }
    final previous = FlutterError.onError;
    FlutterError.onError = (d) {
      previous?.call(d);
      if (_watching) fail(d.exceptionAsString());
    };
  }

  /// The first frame is on screen: confirm the setting after [confirmAfter] without an error.
  void drawn() {
    if (_watching) _timer ??= Timer(confirmAfter, confirm);
  }

  void confirm() {
    _watching = false;
    _timer?.cancel();
    sp.remove(pending);
  }

  /// A build error while starting: Light now, the error shown.
  void fail(String error) {
    _watching = false;
    _timer?.cancel();
    sp.remove(pending);
    if ((sp.getString(look) ?? 'system') == 'light') return; // Light itself failed: nothing to fall back to
    sp.setString(look, 'light');
    if (onFallback case final f?) scheduleMicrotask(f); // not during the build that failed
    problem.value = 'Kodama could not draw its window, so it switched to the Light appearance. '
        'You can change it in Settings → General. What went wrong: ${_short(error)}';
  }

  static String _short(String s) {
    final line = s.trim().split('\n').first;
    return line.length > 240 ? '${line.substring(0, 240)}…' : line;
  }

  /// [ErrorWidget.builder]: the error in plain words on a light box instead of a grey or blank area.
  static Widget errorBox(FlutterErrorDetails d) => Directionality(
        textDirection: TextDirection.ltr,
        child: ColoredBox(
          color: const Color(0xFFFFFFFF),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              'Kodama could not draw this part of the window.\n${_short(d.exceptionAsString())}',
              key: const Key('build-error'),
              style: const TextStyle(color: Color(0xFF1C1C1E), fontSize: 13, decoration: TextDecoration.none),
            ),
          ),
        ),
      );
}

/// null outside the real app (tests).
final startupGuardProvider = Provider<StartupGuard?>((ref) => null);

/// The [StartupGuard.problem] line above the whole window, with Dismiss; drawn without the app theme.
class StartupProblemBanner extends StatefulWidget {
  const StartupProblemBanner({super.key, required this.guard, required this.child});

  final StartupGuard? guard;
  final Widget child;

  @override
  State<StartupProblemBanner> createState() => _StartupProblemBannerState();
}

class _StartupProblemBannerState extends State<StartupProblemBanner> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.guard?.drawn());
  }

  @override
  Widget build(BuildContext context) {
    final g = widget.guard;
    if (g == null) return widget.child;
    return ValueListenableBuilder<String?>(
      valueListenable: g.problem,
      builder: (context, msg, child) => msg == null
          ? child!
          : Column(children: [
              Directionality(
                textDirection: TextDirection.ltr,
                child: ColoredBox(
                  key: const Key('startup-problem'),
                  color: const Color(0xFFFFF4E5),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(80, 8, 12, 8), // clear of the window buttons
                    child: Row(children: [
                      Expanded(
                        child: Text(msg,
                            key: const Key('startup-problem-text'),
                            style: const TextStyle(color: Color(0xFF7A4A00), fontSize: 12, decoration: TextDecoration.none)),
                      ),
                      GestureDetector(
                        key: const Key('startup-problem-dismiss'),
                        onTap: () => g.problem.value = null,
                        child: const Padding(
                          padding: EdgeInsets.all(4),
                          child: Text('Dismiss',
                              style: TextStyle(color: Color(0xFF7A4A00), fontSize: 12, fontWeight: FontWeight.w600,
                                  decoration: TextDecoration.none)),
                        ),
                      ),
                    ]),
                  ),
                ),
              ),
              Expanded(child: child!),
            ]),
      child: widget.child,
    );
  }
}
