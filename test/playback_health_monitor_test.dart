import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/network/source_quality.dart';
import 'package:kazumi/services/player/playback_health_monitor.dart';

/// Fake player: emits events synchronously at controlled clock times.
class _Session {
  _Session({bool measureStartup = true}) {
    monitor = PlaybackHealthMonitor(
      measureStartup: measureStartup,
      clock: () => now,
      onReport: reports.add,
    );
    monitor.attachSignals(
      PlaybackSignals(
        buffering: buffering.stream,
        playing: playing.stream,
        position: position.stream,
        error: error.stream,
      ),
    );
  }

  Duration now = Duration.zero;
  final reports = <PlaybackHealthReport>[];
  late final PlaybackHealthMonitor monitor;
  final buffering = StreamController<bool>(sync: true);
  final playing = StreamController<bool>(sync: true);
  final position = StreamController<Duration>(sync: true);
  final error = StreamController<String>(sync: true);
  var _pos = Duration.zero;

  void at(Duration time) => now = time;

  /// Opens with auto-play: playing, buffering, then frames advance at [start].
  void startPlayback(Duration start) {
    playing.add(true);
    buffering.add(true);
    position.add(_pos);
    at(start);
    buffering.add(false);
    advance();
  }

  void advance() {
    _pos += const Duration(milliseconds: 500);
    position.add(_pos);
  }

  Future<PlaybackHealthReport?> finish() async {
    await monitor.finish();
    return reports.isEmpty ? null : reports.single;
  }
}

Duration s(num seconds) => Duration(milliseconds: (seconds * 1000).round());

void main() {
  group('PlaybackHealthMonitor', () {
    test('measures startup and counts a real stall', () async {
      final session = _Session()..startPlayback(s(2));

      session.at(s(40));
      session.buffering.add(true);
      session.at(s(43));
      session.buffering.add(false);
      session.at(s(62));

      final report = (await session.finish())!;
      expect(report.startup, s(2));
      expect(report.stallCount, 1);
      expect(report.stallTime, s(3));
      // 2..40 and 43..62 seconds were spent playing.
      expect(report.watchTime, s(57));
      expect(report.rebufferRatio, closeTo(3 / 60, 1e-9));
      expect(report.startupFailed, isFalse);
    });

    test('buffering right after a seek is not a stall', () async {
      final session = _Session()..startPlayback(s(1));

      session.at(s(20));
      session.monitor.notifySeek();
      session.at(s(21));
      session.buffering.add(true);
      session.at(s(25));
      session.buffering.add(false);
      session.at(s(60));

      final report = (await session.finish())!;
      expect(report.stallCount, 0);
      expect(report.stallTime, Duration.zero);
    });

    test('ignores very short buffering blips', () async {
      final session = _Session()..startPlayback(s(1));

      session.at(s(10));
      session.buffering.add(true);
      session.at(s(10.1));
      session.buffering.add(false);
      session.at(s(45));

      final report = (await session.finish())!;
      expect(report.stallCount, 0);
    });

    test('buffering while paused is not a stall', () async {
      final session = _Session()..startPlayback(s(1));

      session.at(s(10));
      session.playing.add(false);
      session.buffering.add(true);
      session.at(s(30));
      session.buffering.add(false);
      session.playing.add(true);
      session.at(s(50));

      final report = (await session.finish())!;
      expect(report.stallCount, 0);
      expect(report.watchTime, s(29));
    });

    test('error before the first frame is a failed startup', () async {
      final session = _Session();
      session.playing.add(true);
      session.buffering.add(true);
      session.at(s(3));
      session.error.add('Failed to open https://cdn.example.com/a.m3u8');

      final report = (await session.finish())!;
      expect(report.startupFailed, isTrue);
      expect(report.startup, isNull);
    });

    test('never starting within the give-up time is a failure', () async {
      final session = _Session();
      session.playing.add(true);
      session.buffering.add(true);
      session.at(s(25));

      expect((await session.finish())!.startupFailed, isTrue);
    });

    test('leaving quickly while loading reports nothing', () async {
      final session = _Session();
      session.playing.add(true);
      session.buffering.add(true);
      session.at(s(4));

      expect(await session.finish(), isNull);
    });

    test('startup is not measured when auto-play is off', () async {
      final session = _Session(measureStartup: false);
      session.buffering.add(false);
      session.at(s(30));
      session.startPlayback(s(31));
      session.at(s(70));

      final report = (await session.finish())!;
      expect(report.startup, isNull);
      expect(report.rebufferRatio, 0);
    });

    test('events after finish are ignored and finish is idempotent', () async {
      final session = _Session()..startPlayback(s(1));
      session.at(s(40));
      await session.monitor.finish();
      session.buffering.add(true);
      await session.monitor.finish();

      expect(session.reports, hasLength(1));
      expect(session.reports.single.stallCount, 0);
    });
  });

  group('playback results in SourceQualityStats', () {
    test('stalling playback scores below smooth playback', () {
      SourceQualityStats played(double ratio) => SourceQualityStats()
        ..addSearchSample(const Duration(milliseconds: 800))
        ..addPlaybackSample(startup: s(2), rebufferRatio: ratio);

      expect(played(0.0).score!, greaterThan(played(0.08).score!));
    });

    test('failed playback lowers reliability without touching averages', () {
      final stats = SourceQualityStats()
        ..addPlaybackSample(startup: s(2))
        ..addPlaybackSample(failed: true);

      expect(stats.startupEwmaMs, 2000);
      expect(stats.playbackFailure, 1);
      expect(stats.reliability, closeTo(2 / 4, 1e-9));
    });

    test('playback fields survive a JSON round trip', () {
      final stats = SourceQualityStats()
        ..addPlaybackSample(startup: s(3), rebufferRatio: 0.02);
      final copy = SourceQualityStats.fromJson(stats.toJson());

      expect(copy.startupEwmaMs, 3000);
      expect(copy.rebufferRatioEwma, 0.02);
      expect(copy.playbackSuccess, 1);
    });
  });
}
