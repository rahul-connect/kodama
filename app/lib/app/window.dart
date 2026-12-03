import 'dart:ui';

/// The window's size limits. The native side (macos/Runner/MainFlutterWindow.swift) sets the same
/// minimum; every screen is checked at it (integration_test/screens_test.dart).
abstract final class AppWindow {
  static const minSize = Size(1000, 680);
  static const startSize = Size(1280, 820);
}
