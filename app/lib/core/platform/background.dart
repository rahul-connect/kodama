import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// M8c: Kodama keeps running without its window while it dubs. macOS: a menu-bar item (NSStatusItem) and the window
/// is hidden instead of closed (`macos/Runner/MainFlutterWindow.swift` `Background`); Windows: a notification-area
/// (tray) icon and the window is hidden (`windows/runner/flutter_window.cpp`). Channel "kodama/background".
/// Native → Dart actions: `open`, `pauseAll`, `quit`.
abstract class BackgroundHost {
  /// While true, closing the window hides it (Kodama goes on in the menu bar / tray) instead of quitting.
  Future<void> setKeepOnClose(bool keep);

  /// The menu-bar / tray item: [visible], a short [title] next to the icon (macOS, e.g. "42 %"), one [lines] entry
  /// per job (shown greyed at the top of its menu), and whether "Pause all" can be used.
  Future<void> setTray({required bool visible, String title = '', List<String> lines = const [], bool canPause = false});

  Future<void> showWindow();
  Future<void> hideWindow();

  /// Settings → Appearance for the native parts (window frame, alerts, the menu-bar menu): `system` | `light` | `dark`.
  Future<void> setAppearance(String appearance);

  /// The theme in use is dark (System + macOS dark, or Dark): native surfaces use Kodama's dark tokens.
  Future<void> setDarkSurfaces(bool dark);

  /// Called for the menu's actions.
  void onAction(void Function(String action) handler);
}

class ChannelBackgroundHost implements BackgroundHost {
  static const _ch = MethodChannel('kodama/background');
  static bool get _supported => Platform.isMacOS || Platform.isWindows;

  Future<void> _call(String method, [Object? args]) async {
    if (!_supported) return;
    try {
      await _ch.invokeMethod<void>(method, args);
    } on MissingPluginException {
      // an older runner: no menu-bar item, closing quits as before
    } on PlatformException {
      // never break the app over the menu bar
    }
  }

  @override
  Future<void> setKeepOnClose(bool keep) => _call('keepOnClose', keep);

  @override
  Future<void> setTray({required bool visible, String title = '', List<String> lines = const [], bool canPause = false}) =>
      _call('tray', {'visible': visible, 'title': title, 'lines': lines, 'canPause': canPause});

  @override
  Future<void> showWindow() => _call('show');

  @override
  Future<void> hideWindow() => _call('hide');

  @override
  Future<void> setAppearance(String appearance) => _call('appearance', appearance);

  @override
  Future<void> setDarkSurfaces(bool dark) => _call('darkSurfaces', dark);

  @override
  void onAction(void Function(String action) handler) {
    if (!_supported) return;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'action' && call.arguments is String) handler(call.arguments as String);
    });
  }
}

final backgroundHostProvider = Provider<BackgroundHost>((ref) => ChannelBackgroundHost());
