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

/// 1 → "1st", 2 → "2nd", 3 → "3rd", 4 → "4th", 11 → "11th" (order badges).
String ordinal(int n) {
  final teen = n % 100 >= 11 && n % 100 <= 13;
  final suffix = teen ? 'th' : switch (n % 10) { 1 => 'st', 2 => 'nd', 3 => 'rd', _ => 'th' };
  return '$n$suffix';
}
