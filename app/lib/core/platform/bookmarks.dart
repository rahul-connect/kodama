import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// M8b: Kodama follows a dubbed video the user moved or renamed. On macOS each output is remembered with a
/// bookmark ("kodama/bookmarks" channel, `macos/Runner/MainFlutterWindow.swift`); a bookmark finds the file again
/// wherever it went, also in the Trash (then the engine reports it "deleted"). On Windows the engine follows the
/// file by its file ID itself, so here nothing is needed.
abstract class Bookmarks {
  Future<void> remember(String id, String path);

  /// Where the file is now, or null (no bookmark, or the file is gone for good).
  Future<String?> resolve(String id);
  Future<void> forget(String id);
}

class ChannelBookmarks implements Bookmarks {
  static const _ch = MethodChannel('kodama/bookmarks');

  Future<T?> _call<T>(String m, Map<String, String> a) async {
    if (!Platform.isMacOS) return null;
    try {
      return await _ch.invokeMethod<T>(m, a);
    } on Exception {
      return null; // no channel (tests, older build) or the bookmark cannot be made: nothing to follow
    }
  }

  @override
  Future<void> remember(String id, String path) => _call<bool>('remember', {'id': id, 'path': path});

  @override
  Future<String?> resolve(String id) => _call<String>('resolve', {'id': id});

  @override
  Future<void> forget(String id) => _call<bool>('forget', {'id': id});
}

final bookmarksProvider = Provider<Bookmarks>((ref) => ChannelBookmarks());
