import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// What the review screen needs from a video player. The app uses [MediaKitPlayer] (mpv); widget
/// tests use a fake, since no native player runs in a widget test.
abstract class DubPlayer {
  Future<void> open(String file);
  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration to);

  /// The n-th audio track of the file (as `/media` lists them).
  Future<void> setAudio(int index);

  /// The n-th subtitle track, or none.
  Future<void> setSubtitles(int? index);

  Stream<Duration> get position;
  Stream<bool> get playing;
  Duration get positionNow;
  bool get isPlaying;

  /// The picture (letterboxed).
  Widget view();
  Future<void> dispose();
}

final playerFactoryProvider = Provider<DubPlayer Function()>((ref) => MediaKitPlayer.new);

class MediaKitPlayer implements DubPlayer {
  MediaKitPlayer() {
    _controller = VideoController(_player);
  }

  final Player _player = Player(configuration: const PlayerConfiguration(title: 'AI Dub Studio'));
  late final VideoController _controller;

  @override
  Future<void> open(String file) => _player.open(Media(Uri.file(file).toString()), play: false);

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(Duration to) => _player.seek(to);

  // mpv numbers the tracks of each kind from 1, in file order.
  @override
  Future<void> setAudio(int index) => _player.setAudioTrack(AudioTrack('${index + 1}', null, null));

  @override
  Future<void> setSubtitles(int? index) =>
      _player.setSubtitleTrack(index == null ? SubtitleTrack.no() : SubtitleTrack('${index + 1}', null, null));

  @override
  Stream<Duration> get position => _player.stream.position;

  @override
  Stream<bool> get playing => _player.stream.playing;

  @override
  Duration get positionNow => _player.state.position;

  @override
  bool get isPlaying => _player.state.playing;

  @override
  Widget view() => Video(
        controller: _controller,
        controls: NoVideoControls,
        fill: const Color(0xFF000000),
        subtitleViewConfiguration: const SubtitleViewConfiguration(visible: true),
      );

  @override
  Future<void> dispose() => _player.dispose();
}

/// Plays a short sound on its own (an earlier version of a line). The app uses media_kit; tests a fake.
abstract class ClipPlayer {
  Future<void> play(Uint8List wav);
  Future<void> dispose();
}

final clipPlayerProvider = Provider<ClipPlayer>((ref) {
  final p = MediaKitClipPlayer();
  ref.onDispose(p.dispose);
  return p;
});

class MediaKitClipPlayer implements ClipPlayer {
  Player? _player;
  var _n = 0;

  @override
  Future<void> play(Uint8List wav) async {
    final f = File('${Directory.systemTemp.path}/aidub_clip_${pid}_${_n++ % 4}.wav');
    await f.writeAsBytes(wav, flush: true);
    final p = _player ??= Player(configuration: const PlayerConfiguration(title: 'AI Dub Studio'));
    await p.open(Media(Uri.file(f.path).toString()));
  }

  @override
  Future<void> dispose() async => _player?.dispose();
}
