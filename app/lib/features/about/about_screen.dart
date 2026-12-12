import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/core/ui/app_button.dart';

import '../../core/platform/desktop.dart';

import '../../core/app_version.dart';
import '../../core/ui/brand.dart';

/// Same as `version:` in pubspec.yaml (test/brand_test.dart checks it).
export '../../core/app_version.dart';

/// What Kodama is built on and under which licence (checked 2026-12-04 on each project's own page).
const credits = [
  ('IndexTTS2', 'bilibili Index team', 'Makes the English voices', 'bilibili Model Use License Agreement'),
  ('w2v-BERT 2.0', 'Meta', 'Speech features inside IndexTTS2', 'MIT'),
  ('MaskGCT semantic codec', 'Amphion', 'Speech tokens inside IndexTTS2', 'CC BY-NC 4.0 (non-commercial)'),
  ('CAM++ speaker model', 'FunASR', 'Speaker features inside IndexTTS2', 'Apache-2.0'),
  ('BigVGAN v2', 'NVIDIA', 'Turns IndexTTS2\'s output into sound', 'MIT'),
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
  ('mpv and media_kit', 'mpv developers, FFmpeg developers, media_kit', 'The player (bundled; LGPL builds)',
      'LGPL 2.1+ / LGPL 3+ / MIT'),
  ('Flutter and macos_ui', 'Google, macos_ui', 'The app', 'BSD-3-Clause / MIT'),
  ('Language-model services', 'Google Gemini, Groq, OpenAI, Anthropic, OpenRouter',
      'Translation and line adaptation (your own keys, the one you choose)', 'their terms of service'),
];

const responsibleUse = [
  'Use it for personal viewing of videos you have the right to watch.',
  'Don\'t publish or share dubbed copies.',
  'Don\'t use cloned voices to impersonate anyone.',
];

/// Where Kodama lives (the GitHub user of the bundle id `io.github.rahul-connect.kodama`).
const repoUrl = 'https://github.com/rahul-connect/kodama';

/// "Made by Rahul Agarwal" opens this in the browser.
const authorUrl = 'https://www.linkedin.com/in/rahul-connect/';
const links = [
  ('Website', 'https://rahul-connect.github.io/kodama'),
  ('GitHub', repoUrl),
  ('Report a problem', '$repoUrl/issues/new'),
  ('Licence', '$repoUrl/blob/main/LICENSE'),
];

/// docs/brand/BRAND.md "Why Kodama?".
const whyKodama = [
  'In Japanese, kodama (木霊) means both an echo and a spirit believed to live in trees. In folklore, a voice echoing '
      'through the mountains was sometimes said to be a tree spirit answering back.',
  'Inspired by this, Kodama re-creates a video\'s dialogue in English while aiming to preserve each character\'s voice, '
      'emotion and timing. It began as a way to enjoy anime beyond the language barrier, and works with videos from '
      'anywhere.',
];

const yourData = [
  'No account, no Kodama server, no tracking: Kodama runs on this computer.',
  'The audio is processed only in your own GPU account (Colab or Kaggle) or on this computer.',
  'Only the text (subtitles and the English lines) goes to the AI service you chose, with your own key.',
  'Your keys stay in this computer\'s secure key store.',
];

class AboutScreen extends StatelessWidget {
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context) => MacosScaffold(
        toolBar: const ToolBar(title: Text('About Kodama'), titleWidth: 200),
        children: [ContentArea(builder: (context, scroll) => AboutView(scrollController: scroll))],
      );
}

/// About Kodama: who it is, what it does, why, your data, responsible use, links, acknowledgements, the author.
class AboutView extends ConsumerWidget {
  const AboutView({super.key, this.scrollController});

  final ScrollController? scrollController;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = MacosTheme.of(context).typography;
    final dim = t.body.copyWith(color: Brand.grey);
    Widget section(String title) => Padding(
          padding: const EdgeInsets.only(top: 22, bottom: 6),
          child: Text(title, style: t.title2),
        );
    Widget bullet(String s) => Padding(padding: const EdgeInsets.only(left: 8, top: 3), child: Text('•  $s', style: t.body));
    Widget link(String label, VoidCallback onTap, {Key? key}) => GestureDetector(
          key: key,
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Text(label, style: t.body.copyWith(decoration: TextDecoration.underline)),
          ),
        );
    return ListView(
      controller: scrollController,
      padding: const EdgeInsets.all(24),
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: AppButton(
            key: const Key('about-back'),
            controlSize: ControlSize.regular,
            secondary: true,
            icon: CupertinoIcons.chevron_left,
            onPressed: () => context.go('/settings'),
            child: const Text('Settings'),
          ),
        ),
        const SizedBox(height: 14),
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
        Text(Brand.tagline, key: const Key('about-tagline'), style: t.headline.copyWith(fontStyle: FontStyle.italic)),
        const SizedBox(height: 14),
        Text(
          'Kodama dubs your videos into English. It reads the subtitles (or listens when there are none), writes '
          'English lines that fit each moment, and speaks them in each character\'s own voice and emotion. The dub '
          'is added as a new audio track with matching subtitles; the original stays, and you can fix any line.',
          key: const Key('about-what'),
          style: t.body,
        ),
        section('Why Kodama'),
        for (final w in whyKodama) Padding(padding: const EdgeInsets.only(bottom: 6), child: Text(w, style: t.body)),
        Text(Brand.tagline, style: t.body.copyWith(fontStyle: FontStyle.italic)),
        section('Your data'),
        for (final d in yourData) bullet(d),
        section('Responsible use'),
        Text('Kodama uses voice cloning to imitate the voices in a video. Please use it responsibly:', style: t.body),
        for (final r in responsibleUse) bullet(r),
        const SizedBox(height: 6),
        Text('AI-generated speech is an imitation, not the original actors\' performance.',
            key: const Key('about-imitation'), style: t.body),
        const SizedBox(height: 22),
        Wrap(
          key: const Key('about-links'),
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final (i, (label, url)) in links.indexed) ...[
              if (i > 0) Text('·', style: dim),
              link(label, () => ref.read(desktopProvider).openUrl(url), key: Key('link-$label')),
            ],
          ],
        ),
        const SizedBox(height: 10),
        link('Acknowledgements', () => context.go('/settings/about/acknowledgements'), key: const Key('acknowledgements')),
        Text('The models and tools Kodama is built on, and their licences.', style: dim),
        const SizedBox(height: 22),
        Align(
          alignment: Alignment.centerLeft,
          child: GestureDetector(
            key: const Key('link-author'),
            behavior: HitTestBehavior.opaque,
            onTap: () => ref.read(desktopProvider).openUrl(authorUrl),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: Text('Made by Rahul Agarwal',
                  key: const Key('about-author'), style: dim.copyWith(decoration: TextDecoration.underline)),
            ),
          ),
        ),
      ],
    );
  }
}

class AcknowledgementsScreen extends StatelessWidget {
  const AcknowledgementsScreen({super.key});

  @override
  Widget build(BuildContext context) => MacosScaffold(
        toolBar: const ToolBar(title: Text('Acknowledgements'), titleWidth: 200),
        children: [ContentArea(builder: (context, scroll) => AcknowledgementsView(scrollController: scroll))],
      );
}

/// Every model and tool with its author and licence (the attribution their licences ask for).
class AcknowledgementsView extends StatelessWidget {
  const AcknowledgementsView({super.key, this.scrollController});

  final ScrollController? scrollController;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final dim = t.body.copyWith(color: Brand.grey);
    return ListView(
      controller: scrollController,
      padding: const EdgeInsets.all(24),
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: AppButton(
            key: const Key('ack-back'),
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: () => context.go('/settings/about'),
            child: const Text('Back to About'),
          ),
        ),
        const SizedBox(height: 14),
        Text('Kodama is built on these projects. Thank you to their authors.', style: t.body),
        const SizedBox(height: 12),
        for (final (name, by, what, licence) in credits)
          Padding(
            key: Key('credit-$name'),
            padding: const EdgeInsets.only(bottom: 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('$name · $by', style: t.body.copyWith(fontWeight: FontWeight.w600)),
              Text('$what. Licence: $licence.', style: dim),
            ]),
          ),
      ],
    );
  }
}
