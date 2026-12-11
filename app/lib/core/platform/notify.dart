import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../permissions/permissions.dart';

/// M7d: system notifications ("continues now" after a quota reset, a dub finished). macOS through the
/// "kodama/notify" channel (`macos/Runner/MainFlutterWindow.swift`); elsewhere nothing yet (M7 polish).
/// Asked once, after Kodama's own explainer (`Perm.notifications`, docs/PERMISSIONS.md); a refusal only turns
/// notifications off, it never asks again by itself.
abstract class Notifications {
  /// granted | denied | not_asked | unsupported
  Future<String> status();
  Future<bool> request();
  /// [action]: handed to [onClick] when the user clicks the notification (e.g. `choice:<job id>`).
  Future<void> show(String title, String body, {String? action});

  /// The Dock icon bounces once (asks for attention without bringing the window to the front).
  Future<void> bounce();

  void onClick(void Function(String action) f);
}

class ChannelNotifications implements Notifications {
  static const _ch = MethodChannel('kodama/notify');

  @override
  Future<String> status() async {
    if (!Platform.isMacOS) return 'unsupported';
    try {
      return await _ch.invokeMethod<String>('status') ?? 'not_asked';
    } on MissingPluginException {
      return 'unsupported';
    } on PlatformException {
      return 'unsupported';
    }
  }

  @override
  Future<bool> request() async {
    if (!Platform.isMacOS) return false;
    try {
      return await _ch.invokeMethod<bool>('request') ?? false;
    } on Exception {
      return false;
    }
  }

  @override
  Future<void> show(String title, String body, {String? action}) async {
    if (!Platform.isMacOS) return;
    try {
      await _ch.invokeMethod<void>('show', {'title': title, 'body': body, 'action': ?action});
    } on Exception {
      // notifications are a nicety: never break the app over one
    }
  }

  @override
  Future<void> bounce() async {
    if (!Platform.isMacOS) return;
    try {
      await _ch.invokeMethod<void>('bounce');
    } on Exception {
      // a nicety too
    }
  }

  @override
  void onClick(void Function(String action) f) {
    if (!Platform.isMacOS) return;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'clicked' && call.arguments is String) f(call.arguments as String);
    });
  }
}

final notificationsProvider = Provider<Notifications>((ref) => ChannelNotifications());

/// Before the first dub: Kodama's screen, then macOS's own question, once per install. Never blocks the dub.
Future<void> askNotificationsOnce(BuildContext context, WidgetRef ref) async {
  final perms = ref.read(permissionsProvider.notifier);
  if (perms.explained(Perm.notifications)) return;
  final n = ref.read(notificationsProvider);
  final st = await n.status();
  if (st == 'unsupported' || st == 'granted' || st == 'denied') {
    await perms.markExplained(Perm.notifications); // nothing to ask (or macOS already knows the answer)
    return;
  }
  if (!context.mounted) return;
  if (await explainOnce(context, ref, Perm.notifications)) {
    await n.request();
  } else {
    await perms.markExplained(Perm.notifications); // "Not now" = no notifications; Settings of macOS can change it
  }
}
