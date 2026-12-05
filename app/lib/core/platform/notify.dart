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
  Future<void> show(String title, String body);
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
  Future<void> show(String title, String body) async {
    if (!Platform.isMacOS) return;
    try {
      await _ch.invokeMethod<void>('show', {'title': title, 'body': body});
    } on Exception {
      // notifications are a nicety: never break the app over one
    }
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
