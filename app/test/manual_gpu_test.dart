// M8b: Manual GPU from the Library card (docs/API.md "Manual GPU"): Open the notebook (a fresh copy of this app
// version's notebook every time, shown in Finder + Colab opened), Show job zip, Bring back results….
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show pumpQueue, settle, text;

Map<String, dynamic> manualJob({bool inDrive = false}) => jobJson('j_m', 'waiting_gpu', gpu: 'manual')
  ..['manual'] = {
    'job_zip': '/Users/me/Library/Application Support/Kodama/data/output/Episode 01_full_job.zip',
    'exists': true,
    'in_drive': inDrive,
  };

void main() {
  testWidgets('a manual job waiting for the user: the three steps', (tester) async {
    final api = FakeEngineApi([manualJob()]);
    final desktop = FakeDesktop();
    await pumpQueue(tester, api: api, desktop: desktop);
    await settle(tester);
    expect(find.byKey(const Key('manual-notebook-j_m')), findsOneWidget);
    expect(find.byKey(const Key('manual-zip-j_m')), findsOneWidget);
    expect(find.byKey(const Key('manual-results-j_m')), findsOneWidget);
    expect(find.textContaining('upload the job zip'), findsOneWidget);

    // the notebook is asked for anew on every press: never a copy the app kept
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byKey(const Key('manual-notebook-j_m')));
      await settle(tester);
    }
    expect(api.calls.where((c) => c == 'notebook'), hasLength(2));
    expect(desktop.calls, contains('finder /Users/me/Library/Application Support/Kodama/notebook/Kodama GPU worker 1.0.0.ipynb'));
    expect(desktop.calls, contains('url https://colab.research.google.com/#create=true'));

    await tester.tap(find.byKey(const Key('manual-zip-j_m')));
    await settle(tester);
    expect(desktop.calls.last, 'finder /Users/me/Library/Application Support/Kodama/data/output/Episode 01_full_job.zip');

    desktop.results = '/Users/me/Downloads/Episode 01_full_results.zip';
    await tester.tap(find.byKey(const Key('manual-results-j_m')));
    await settle(tester);
    expect(api.calls, contains('results j_m /Users/me/Downloads/Episode 01_full_results.zip'));
    expect(find.byKey(const Key('manual-notebook-j_m')), findsNothing); // dubbing from the results now
  });

  testWidgets('the job zip already in Google Drive; a wrong zip shows the engine\'s words', (tester) async {
    final api = FakeEngineApi([manualJob(inDrive: true)]);
    final desktop = FakeDesktop()..results = '/Users/me/Downloads/Episode 01_full_job.zip';
    await pumpQueue(tester, api: api, desktop: desktop);
    await settle(tester);
    expect(find.textContaining('My Drive/anime-dub'), findsOneWidget);
    await tester.tap(find.byKey(const Key('manual-results-j_m')));
    await settle(tester);
    expect(find.textContaining('not the job zip'), findsWidgets);
    expect(find.byKey(const Key('manual-notebook-j_m')), findsOneWidget); // still waiting
  });

  testWidgets('other jobs have no manual steps', (tester) async {
    await pumpQueue(tester, api: FakeEngineApi([jobJson('j_c', 'waiting_gpu')]));
    await settle(tester);
    expect(find.byKey(const Key('manual-notebook-j_c')), findsNothing);
    expect(text(tester, 'title-j_c'), isNotEmpty);
  });
}
