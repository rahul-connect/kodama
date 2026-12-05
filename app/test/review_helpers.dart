// Helpers for the Watch & review side panel: open a line row, switch tabs, pick a filter.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';

import 'queue_screen_test.dart' show settle;

/// Expand line [id] in the Lines tab (its Original / Dub / Fix / Mark buttons), unless it is open already.
Future<void> openLine(WidgetTester tester, int id) async {
  if (find.byKey(Key('fix-$id')).evaluate().isNotEmpty) return;
  await tester.ensureVisible(find.byKey(Key('jump-$id')));
  await tester.tap(find.byKey(Key('jump-$id')));
  await settle(tester);
}

Future<void> tab(WidgetTester tester, String name) async {
  await tester.tap(find.byKey(Key('tab-$name')));
  await tester.pump(const Duration(milliseconds: 300)); // the estimate is debounced
  await settle(tester);
}

/// A choice in a compact menu (the line filter, audio, subtitles…).
Future<void> pickMenu(WidgetTester tester, String menu, Object value) async {
  await tester.tap(find.descendant(of: find.byKey(Key(menu)), matching: find.byType(MacosPulldownButton)));
  await settle(tester);
  await tester.tap(find.byKey(ValueKey('menu-item-$value')).last);
  await settle(tester);
}

/// The Fixes tab's "n fixes waiting · m lines to re-dub", then back to the Lines tab.
Future<String?> pendingCount(WidgetTester tester) async {
  await tab(tester, 'fixes');
  final t = tester.widget<Text>(find.byKey(const Key('pending-count'))).data;
  await tab(tester, 'lines');
  return t;
}
