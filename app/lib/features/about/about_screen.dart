import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/app_version.dart';
import '../../core/ui/brand.dart';

/// Same as `version:` in pubspec.yaml (test/brand_test.dart checks it).
export '../../core/app_version.dart';

/// What Kodama is built on and under which licence (checked 2026-12-04 on each project's own page).
const credits = [
  ('IndexTTS2', 'bilibili Index team', 'Makes the English voices', 'bilibili Model Use License Agreement'),
  ('Whisper', 'OpenAI', 'Checks the English speech (on the GPU)', 'MIT'),
  ('mlx-whisper', 'Apple MLX', 'Listens to videos without subtitles (Apple silicon Macs)', 'MIT'),
  ('faster-whisper', 'SYSTRAN', 'Listens to videos without subtitles (Intel Macs and Windows)', 'MIT'),
  ('audio-separator', 'nomadkaraoke', 'Separates voices from music and effects', 'MIT'),
  ('BS-RoFormer separation model', 'viperx', 'The model audio-separator uses', 'not stated by its author'),
  ('WeSpeaker ResNet34 voice model', 'WeSpeaker', 'Tells the characters\' voices apart', 'CC BY 4.0'),
  ('Silero VAD', 'Silero Team', 'Finds where speech starts and ends', 'MIT'),
  ('FFmpeg', 'FFmpeg developers',
      'Reads and writes videos (downloaded during setup: builds by Martin Riedl for macOS, Gyan Doshi for Windows)',
      'GPL-3.0'),
  ('Python and uv', 'Python Software Foundation, Astral', 'Run Kodama\'s engine (installed during setup)',
      'PSF License / MIT or Apache-2.0'),
  ('mpv and media_kit', 'mpv developers, media_kit', 'The player', 'LGPL 2.1+ / MIT'),
  ('Flutter and macos_ui', 'Google, macos_ui', 'The app', 'BSD-3-Clause / MIT'),
  ('Gemini and Groq', 'Google, Groq', 'Translation and line adaptation (your own keys)', 'their terms of service'),
];

const responsibleUse = [
  'Use it for personal viewing of videos you have the right to watch.',
  'Don\'t publish or share dubbed copies.',
  'Don\'t use cloned voices to impersonate anyone.',
];

class AboutScreen extends StatelessWidget {
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context) => MacosScaffold(
        toolBar: const ToolBar(title: Text('About Kodama'), titleWidth: 200),
        children: [ContentArea(builder: (context, scroll) => AboutView(scrollController: scroll))],
      );
}

class AboutView extends StatelessWidget {
  const AboutView({super.key, this.scrollController});

  final ScrollController? scrollController;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final dim = t.body.copyWith(color: CupertinoColors.systemGrey);
    return ListView(
      controller: scrollController,
      padding: const EdgeInsets.all(24),
      children: [
        Row(children: [
          const KodamaMark(key: Key('about-mark'), size: 64),
          const SizedBox(width: 16),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(Brand.name, style: t.largeTitle),
              Text(Brand.descriptor, key: const Key('about-descriptor'), style: t.title3),
              Text('Version $appVersion', key: const Key('about-version'), style: dim),
            ]),
          ),
        ]),
        const SizedBox(height: 12),
        Text(Brand.tagline, style: t.headline.copyWith(fontStyle: FontStyle.italic)),
        const SizedBox(height: 20),
        Text('Responsible use', style: t.title2),
        const SizedBox(height: 6),
        Text('Kodama uses voice cloning to imitate the voices in a video. Please use it responsibly:', style: t.body),
        for (final r in responsibleUse)
          Padding(padding: const EdgeInsets.only(left: 8, top: 3), child: Text('•  $r', style: t.body)),
        const SizedBox(height: 6),
        Text('AI-generated speech is an imitation, not the original actors\' performance.',
            key: const Key('about-imitation'), style: t.body),
        const SizedBox(height: 20),
        Text('Made with', style: t.title2),
        const SizedBox(height: 6),
        for (final (name, by, what, licence) in credits)
          Padding(
            key: Key('credit-$name'),
            padding: const EdgeInsets.only(bottom: 6),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('$name · $by', style: t.body.copyWith(fontWeight: FontWeight.w600)),
              Text('$what. Licence: $licence.', style: dim),
            ]),
          ),
        const SizedBox(height: 12),
        Text('In Japanese, kodama (木霊) means both an echo and a spirit believed to live in trees.', style: dim),
      ],
    );
  }
}
