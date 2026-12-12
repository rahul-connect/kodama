import 'package:kodama/features/settings/presentation/settings_screen.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;

import 'fakes.dart';
import 'm7d_test.dart' show pumpAt;
import 'queue_screen_test.dart' show fakeScope, pumpQueue, settle, text;
import 'review_helpers.dart' show pickMenu;
import 'watch_review_test.dart' show pump;

/// M7e part 1 at 1000×680: model grades + "When the best model isn't available" in Settings, the "Ask me" choice on a
/// paused job, "What happened?" on a failed one, the translation style on the series line of the add-video card
/// (re-dub offered, never automatic), and "Improve n lines" in Watch & review.
void main() {
  final reset = DateTime.now().add(const Duration(hours: 3));
  Map<String, dynamic> waiting(String id) => jobJson(id, 'paused', file: '/v/Grand Blue S01E02.mkv')
    ..['resume_reason'] = 'llm_choice'
    ..['resume_at'] = reset.millisecondsSinceEpoch ~/ 1000
    ..['llm_choice'] = {
      'step': 'dub script',
      'best': 'gemini-3.8-flash',
      'best_grade': 'best',
      'next': {'provider': 'groq', 'label': 'groq/openai/gpt-oss-120b', 'grade': 'good'},
      'others': [
        {'provider': 'openrouter', 'label': 'openrouter/gpt-oss-120b:free', 'grade': 'good'},
      ],
      'reset_at': reset.millisecondsSinceEpoch ~/ 1000,
      'policy': 'ask',
      'reason': 'daily_limit',
      'reason_text': "Google Gemini's free daily limit is used up",
    };

  testWidgets('Settings: a quality grade per provider and the fallback setting', (tester) async {
    final api = FakeEngineApi([])
      ..llmOrder = ['gemini', 'groq']
      ..llmConfigured.addAll(['gemini', 'groq']);
    await pumpAt(tester, const SettingsView(initialTab: 1), await fakeScope(api: api), size: const Size(1000, 2400));
    expect(find.descendant(of: find.byKey(const Key('llm-grade-gemini')), matching: find.text('Best quality')),
        findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('llm-grade-groq')), matching: find.text('Good quality')),
        findsOneWidget);
    // v1.0.4: the default asks, then continues after 5 minutes; the time is adjustable (1 / 5 / 15)
    expect(find.text('Ask me, then continue'), findsOneWidget);
    expect(find.text('after 5 minutes'), findsOneWidget);
    await pickMenu(tester, 'llm-ask-timeout', 15);
    expect(api.calls, contains('set llm - timeout 15'));
    expect(api.llmAskTimeout, 15);
    expect(find.text('after 15 minutes'), findsOneWidget);
    await pickMenu(tester, 'llm-fallback', 'continue');
    expect(find.byKey(const Key('llm-ask-timeout')), findsNothing); // only for "ask"
    expect(api.calls, contains('set llm - fallback continue'));
    expect(api.llmFallback, 'continue');
    expect(tester.takeException(), isNull);
  });

  testWidgets('"Ask me": continue with the next model (its grade), wait until the reset, or another provider',
      (tester) async {
    final api = FakeEngineApi([waiting('j_a'), waiting('j_b'), waiting('j_c')]);
    await pumpQueue(tester, api: api);
    expect(find.textContaining("Waiting for your choice: Google Gemini's free daily limit is used up. Continues by itself "),
        findsNWidgets(3));
    expect(find.textContaining('gemini-3.8-flash'), findsNothing); // never a raw model id
    expect(find.byKey(const Key('resume-j_a')), findsNothing); // the choice replaces Resume

    await tester.tap(find.byKey(const Key('choose-model-j_a')));
    await settle(tester);
    expect(find.text('Continue with GPT-OSS 120B on Groq (Good)'), findsOneWidget);
    expect(find.textContaining('Wait for Gemini 3.8 Flash until'), findsOneWidget);
    expect(find.text('Use GPT-OSS 120B on OpenRouter (Good)'), findsOneWidget);
    expect(find.textContaining('Gemini 3.8 Flash writes the best dub scripts'), findsOneWidget);
    // sized to its content: far smaller than the window
    final box = tester.getSize(find.byKey(const Key('llm-choice')));
    expect(box.width, lessThanOrEqualTo(440));
    expect(box.height, lessThan(400));
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const Key('choice-continue')));
    await settle(tester);
    expect(api.calls, contains('llm-choice j_a continue'));

    await tester.tap(find.byKey(const Key('choose-model-j_b')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('choice-wait')));
    await settle(tester);
    expect(api.calls, contains('llm-choice j_b wait'));
    expect(find.byKey(const Key('choose-model-j_b')), findsNothing);
    expect(find.textContaining('Waiting for the best language model'), findsOneWidget);

    await tester.tap(find.byKey(const Key('choose-model-j_c')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('choice-provider-openrouter')));
    await settle(tester);
    expect(api.calls, contains('llm-choice j_c provider openrouter'));
  });

  testWidgets('"What happened?" explains a failed job with next steps and shows what was sent', (tester) async {
    final api = FakeEngineApi([
      jobJson('j_f', 'failed', error: {
        'code': 'gpu_upload_failed',
        'message': 'Sending the video to Colab failed.',
        'action': 'Press Try again.',
      }),
    ])
      ..explainJson = {
        'source': 'llm',
        'explanation': 'Colab stopped accepting the upload halfway, so the dub never started.',
        'steps': ['Press Try again', 'If it fails again, use Kaggle in Settings → AI services'],
        'provider': 'gemini-3.8-flash',
        'sent': ['Error: Sending the video to Colab failed.', 'upload: HTTP 502 [web address]'],
      };
    await pumpQueue(tester, api: api);
    await tester.tap(find.byKey(const Key('explain-j_f')));
    await settle(tester);
    expect(api.explained, ['j_f']);
    expect(text(tester, 'explain-text'), 'Colab stopped accepting the upload halfway, so the dub never started.');
    expect(text(tester, 'explain-step-0'), '1. Press Try again');
    expect(find.textContaining('keys, emails and file paths removed'), findsOneWidget);
    await tester.tap(find.byKey(const Key('explain-sent')));
    await settle(tester);
    expect(find.textContaining('HTTP 502 [web address]'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const Key('explain-close')));
    await settle(tester);

    // without a language model: the plain message, nothing sent
    api.explainJson = {'source': 'plain', 'explanation': 'Sending the video to Colab failed.', 'steps': ['Press Try again.']};
    await tester.tap(find.byKey(const Key('explain-j_f')));
    await settle(tester);
    expect(text(tester, 'explain-text'), 'Sending the video to Colab failed.');
    expect(find.textContaining('No language model could explain it'), findsOneWidget);
    expect(find.byKey(const Key('explain-sent')), findsNothing);
  });

  testWidgets('translation style on the series line: saved, then a re-dub offered with its estimate', (tester) async {
    final api = voicesApi(FakeEngineApi([]))
      ..styleRedubJson = [
        {
          'job': 'j_e1',
          'title': 'Hajime no Ippo 01',
          'line_ids': [3, 9],
          'count': 2,
          'estimate': {'lines': 2, 'total_s': 420, 'setup_s': 300, 'summary': 'about 7 min'},
        },
      ];
    api.jobs['j_e1'] = jobJson('j_e1', 'done', output: '/o/Hajime no Ippo 01.mkv');
    await pumpQueue(tester, api: api, desktop: FakeDesktop(picked: ['/v/Hajime_no_Ippo_Rising_02.mkv']));
    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('series-style-0')));
    await settle(tester);
    expect(find.byKey(const Key('style-form')), findsOneWidget);
    await tester.tap(find.byKey(const Key('style-honorifics')));
    await settle(tester);
    await tester.tap(find.text('Keep them ("Tanaka-san")').last);
    await settle(tester);
    await tester.tap(find.byKey(const Key('style-save')));
    await settle(tester);
    expect(api.calls, contains('style s_hajime-no-ippo keep casual mild'));
    expect(api.redubs, isEmpty); // never re-dubbed by itself
    expect(text(tester, 'style-redub-text'),
        'Saved. New dubs use it. Re-dub 2 lines in 1 finished episode so they match? About 7 min on the GPU.');
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const Key('style-redub')));
    await settle(tester);
    expect(api.styleRedubs, [
      ['j_e1'],
    ]);
    expect(api.redubs, [
      [3, 9],
    ]);
    expect(find.byKey(const Key('style-form')), findsNothing);
  });

  testWidgets('Watch & review: lower-grade lines are marked and "Improve n lines" re-dubs only them',
      (tester) async {
    final api = demoApi();
    api.lineJson[1]
      ..['script_grade'] = 'basic'
      ..['lower_grade'] = true
      // one status icon per row: a possible problem would show instead of the lower-grade arrow
      ..['flags'] = <String>[]
      ..['checks'] = <String>[]
      ..['suggested_fix'] = null
      ..['versions'] = 0;
    api.improveJson = {'count': 1, 'line_ids': [2], 'model': 'gemini-3.8-flash', 'grade': 'best'};
    await pump(tester, api);
    expect(find.byKey(const Key('lower-2')), findsOneWidget);
    expect(find.byKey(const Key('lower-1')), findsNothing);
    // v1.0.8: no banner; the "⋯" menu of the list has it, with the count; the GPU estimate first
    expect(find.byKey(const Key('improve-offer')), findsNothing);
    expect(find.byKey(const ValueKey('menu-item-improve')), findsNothing);
    await pickMenu(tester, 'list-more', 'improve');
    expect(find.text('Improve 1 line with Gemini 3.8 Flash'), findsOneWidget); // the dialog's title
    expect(text(tester, 'batch-estimate'), contains('About 7 min.'));
    expect(api.improved, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const Key('batch-go')));
    await settle(tester);
    expect(api.improved, ['j_done']);
  });
}
