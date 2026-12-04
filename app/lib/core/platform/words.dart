import 'dart:io';

/// The few words that differ between macOS and Windows in the UI.
abstract final class PlatformWords {
  static bool get _win => Platform.isWindows;

  /// "this Mac" / "this PC"
  static String get thisComputer => _win ? 'this PC' : 'this Mac';

  /// "your Mac" / "your PC"
  static String get yourComputer => _win ? 'your PC' : 'your Mac';

  /// Where the keys are kept.
  static String get keyStore => _win ? 'Credential Manager' : 'Keychain';

  /// "Show in Finder" / "Show in File Explorer"
  static String get fileManager => _win ? 'File Explorer' : 'Finder';
}
