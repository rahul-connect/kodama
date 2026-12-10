import 'dart:async';
import 'dart:io';

/// Guard for every widget test (M8b follow-up: test jobs leaked into the real Library from engine tests): no
/// test may reach a real engine, account or web page. Tests use the fake API (`fakes.dart`); any real HTTP
/// connection (Dio to 127.0.0.1, a download) fails the test at once.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  HttpOverrides.global = _NoRealNetwork();
  await testMain();
}

class _NoRealNetwork extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('A widget test tried to open a real network connection (use the fake engine API).');
}
