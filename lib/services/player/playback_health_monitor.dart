import 'dart:async';

import 'package:media_kit/media_kit.dart';

/// Player events the monitor needs, decoupled from media_kit for testing.
class PlaybackSignals {
  const PlaybackSignals({
    required this.buffering,
    required this.playing,
    required this.position,
    required this.error,
  });

  factory PlaybackSignals.fromPlayer(Player player) => PlaybackSignals(
    buffering: player.stream.buffering,
    playing: player.stream.playing,
    position: player.stream.position,
    error: player.stream.error,
  );

  final Stream<bool> buffering;
  final Stream<bool> playing;
  final Stream<Duration> position;
  final Stream<String> error;
}

/// What one playback session looked like from the viewer's side.
class PlaybackHealthReport {
  const PlaybackHealthReport({
    required this.startup,
    required this.startupFailed,
    required this.stallCount,
    required this.stallTime,
    required this.watchTime,
  });

  /// Time from opening the media to the first advancing frame. Null when not
  /// measurable (auto-play off, paused while loading, or never started).
  final Duration? startup;

  /// The media never started playing (error before start, or gave up).
  final bool startupFailed;

  /// Buffering interruptions after playback started, excluding seeks.
  final int stallCount;
  final Duration stallTime;

  /// Time spent actually playing.
  final Duration watchTime;

  /// Share of viewing time spent stalled, once enough was watched to judge.
  double? get rebufferRatio {
    final total = watchTime + stallTime;
    if (total < PlaybackHealthMonitor.minJudgedTime) return null;
    return stallTime.inMicroseconds / total.inMicroseconds;
  }

  /// Whether the report carries anything worth recording.
  bool get isMeaningful =>
      startupFailed || startup != null || rebufferRatio != null;

  @override
  String toString() =>
      'PlaybackHealthReport(startup: ${startup?.inMilliseconds}ms, '
      'failed: $startupFailed, stalls: $stallCount, '
      'stallTime: ${stallTime.inMilliseconds}ms, '
      'watchTime: ${watchTime.inSeconds}s, '
      'rebufferRatio: ${rebufferRatio?.toStringAsFixed(3)})';
}

/// Watches one playback session and reports startup time and stalls.
///
/// Call [attach] right before opening the media, [notifySeek] before every
/// seek (buffering caused by seeking is not a network problem), and [finish]
/// when the session ends.
class PlaybackHealthMonitor {
  PlaybackHealthMonitor({
    required this.onReport,
    this.measureStartup = true,
    Duration Function()? clock,
  }) : _clock = clock ?? _stopwatchClock();

  /// Stalls shorter than this are ignored (normal segment boundaries).
  static const minStall = Duration(milliseconds: 300);

  /// Buffering that begins within this window after a seek is seek-induced.
  static const seekGrace = Duration(seconds: 5);

  /// A session that never starts within this time counts as a failure.
  static const startupGiveUp = Duration(seconds: 20);

  /// Minimum viewing time before a rebuffer ratio is meaningful.
  static const minJudgedTime = Duration(seconds: 30);

  final void Function(PlaybackHealthReport report) onReport;

  /// False when auto-play is off: the wait for the user to press play is not
  /// network time.
  final bool measureStartup;

  final Duration Function() _clock;
  final List<StreamSubscription<Object?>> _subscriptions = [];

  bool _attached = false;
  bool _finished = false;
  bool _buffering = true;
  bool _playing = false;
  bool _started = false;
  bool _startupValid = true;
  bool _errorBeforeStart = false;
  bool _failedToOpen = false;
  Duration? _lastPosition;

  Duration _openedAt = Duration.zero;
  Duration? _startup;
  Duration _lastTick = Duration.zero;
  Duration _watchTime = Duration.zero;
  Duration _stallTime = Duration.zero;
  int _stallCount = 0;
  Duration? _stallStartedAt;
  bool _seekBuffering = false;
  Duration? _seekGraceUntil;

  static Duration Function() _stopwatchClock() {
    final stopwatch = Stopwatch()..start();
    return () => stopwatch.elapsed;
  }

  void attach(Player player) =>
      attachSignals(PlaybackSignals.fromPlayer(player));

  void attachSignals(PlaybackSignals signals) {
    if (_attached || _finished) return;
    _attached = true;
    _openedAt = _clock();
    _lastTick = _openedAt;
    _subscriptions
      ..add(signals.buffering.listen(_onBuffering))
      ..add(signals.playing.listen(_onPlaying))
      ..add(signals.position.listen(_onPosition))
      ..add(signals.error.listen(_onError));
  }

  /// Opening the media threw: the source could not be played at all.
  void markOpenFailed() => _failedToOpen = true;

  void notifySeek() {
    if (_finished) return;
    _tick();
    _seekGraceUntil = _clock() + seekGrace;
    // A stall in progress ends here; what follows belongs to the seek.
    _endStall();
    if (_buffering) _seekBuffering = true;
    if (!_started) _lastPosition = null;
  }

  void _onBuffering(bool buffering) {
    if (_finished || buffering == _buffering) return;
    _tick();
    _buffering = buffering;
    if (buffering) {
      final graceUntil = _seekGraceUntil;
      _seekBuffering = graceUntil != null && _clock() <= graceUntil;
      _seekGraceUntil = null;
      if (_started && _playing && !_seekBuffering) {
        _stallStartedAt = _clock();
      }
    } else {
      _seekBuffering = false;
      _endStall();
    }
  }

  void _onPlaying(bool playing) {
    if (_finished || playing == _playing) return;
    _tick();
    _playing = playing;
    if (!playing) {
      // Paused while loading: the wait is no longer network time.
      if (!_started) _startupValid = false;
      _endStall();
    } else if (_started && _buffering && !_seekBuffering) {
      _stallStartedAt = _clock();
    }
  }

  void _onPosition(Duration position) {
    if (_finished) return;
    final previous = _lastPosition;
    _lastPosition = position;
    if (_started || previous == null || position <= previous) return;
    _tick();
    _started = true;
    if (measureStartup && _startupValid) _startup = _clock() - _openedAt;
    _lastTick = _clock();
  }

  void _onError(String error) {
    if (_finished) return;
    if (!_started) _errorBeforeStart = true;
  }

  void _tick() {
    final now = _clock();
    if (_started && _playing && !_buffering) {
      _watchTime += now - _lastTick;
    }
    _lastTick = now;
  }

  void _endStall() {
    final startedAt = _stallStartedAt;
    if (startedAt == null) return;
    _stallStartedAt = null;
    final stall = _clock() - startedAt;
    if (stall >= minStall) {
      _stallCount++;
      _stallTime += stall;
    }
  }

  /// Ends monitoring and reports the session if it carries useful data.
  /// Safe to call more than once.
  Future<void> finish() async {
    if (_finished) return;
    _tick();
    _endStall();
    _finished = true;
    final subscriptions = List.of(_subscriptions);
    _subscriptions.clear();
    await Future.wait(subscriptions.map((s) => s.cancel()));
    if (!_attached) return;

    final waited = _clock() - _openedAt;
    final startupFailed =
        !_started &&
        (_failedToOpen ||
            _errorBeforeStart ||
            (_playing && waited >= startupGiveUp));
    final report = PlaybackHealthReport(
      startup: _startup,
      startupFailed: startupFailed,
      stallCount: _stallCount,
      stallTime: _stallTime,
      watchTime: _watchTime,
    );
    if (report.isMeaningful) onReport(report);
  }
}
