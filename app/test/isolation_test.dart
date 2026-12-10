import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The guard in flutter_test_config.dart: no widget test can reach a real engine (its jobs, its Library).
void main() {
  test('a real network connection fails in tests', () {
    expect(() => HttpClient(), throwsStateError);
  });
}
