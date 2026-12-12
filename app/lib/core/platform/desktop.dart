import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:macos_window_utils/macos_window_utils.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'desktop.g.dart';

/// Finder (Explorer on Windows) actions and the open panels. Tests override it to record calls and return paths.
class Desktop {
  const Desktop();

  static const videoTypes = XTypeGroup(
    label: 'Videos',
    extensions: ['mkv', 'mp4', 'mov', 'webm', 'avi', 'm4v', 'ts', 'm2ts', 'wmv', 'flv'],
  );

  // macOS: /usr/bin/open by its full path (a release app started from Finder gets only the system PATH).
  Future<void> showInFinder(String path) =>
      Platform.isWindows ? Process.run('explorer.exe', ['/select,', path]) : Process.run('/usr/bin/open', ['-R', path]);

  // Windows: `start` is a cmd built-in; the empty "" is the window title.
  Future<void> open(String path) =>
      Platform.isWindows ? Process.run('cmd', ['/c', 'start', '', path]) : Process.run('/usr/bin/open', [path]);

  /// A web page in the default browser (only https).
  Future<void> openUrl(String url) async {
    if (url.startsWith('https://')) await open(url);
  }

  Future<List<String>> pickVideos() async =>
      (await openFiles(acceptedTypeGroups: const [videoTypes], confirmButtonText: 'Add')).map((f) => f.path).toList();

  /// "Locate file…": one dubbed video.
  Future<String?> pickDub() async => (await openFile(
          acceptedTypeGroups: const [XTypeGroup(label: 'MKV video', extensions: ['mkv'])], confirmButtonText: 'Choose'))
      ?.path;

  /// M8b manual GPU: the `…_results.zip` the notebook saved.
  Future<String?> pickResults() async => (await openFile(
          acceptedTypeGroups: const [XTypeGroup(label: 'Results zip', extensions: ['zip'])], confirmButtonText: 'Choose'))
      ?.path;

  Future<String?> pickFolder({String? initial}) =>
      getDirectoryPath(initialDirectory: initial, confirmButtonText: 'Choose');

  /// The window out of full screen (Esc in Watch & review's full screen video).
  Future<void> exitFullScreen() async {
    if (!Platform.isMacOS) return;
    try {
      if (await WindowManipulator.isWindowFullscreened()) await WindowManipulator.exitFullscreen();
    } catch (_) {
      // not in full screen
    }
  }

  /// The window in or out of full screen (Watch & review). Returns whether it is full screen now.
  Future<bool> toggleFullScreen() async {
    if (!Platform.isMacOS) return false;
    try {
      final on = await WindowManipulator.isWindowFullscreened();
      on ? await WindowManipulator.exitFullscreen() : await WindowManipulator.enterFullscreen();
      return !on;
    } catch (_) {
      return false;
    }
  }
}

@Riverpod(keepAlive: true)
Desktop desktop(Ref ref) => const Desktop();
