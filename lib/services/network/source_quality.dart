import 'dart:async';
import 'dart:math' as math;

import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/storage/storage.dart';

/// Coarse rating shown next to a source in the UI.
enum SourceQualityTier { good, fair, poor }

/// Per-source network quality statistics.
///
/// Latencies are kept as exponentially weighted moving averages (EWMA) so
/// recent measurements matter more than old ones, while a single outlier does
/// not wipe out the history.
class SourceQualityStats {
  SourceQualityStats({
    this.searchLatencyEwmaMs,
    this.lastSearchLatencyMs,
    this.resolveLatencyEwmaMs,
    this.lastResolveLatencyMs,
    this.searchSuccess = 0,
    this.searchFailure = 0,
    this.resolveSuccess = 0,
    this.resolveFailure = 0,
    this.mediaTtfbEwmaMs,
    this.throughputEwmaBps,
    this.lastThroughputBps,
    this.headroomEwma,
    this.probeSuccess = 0,
    this.probeFailure = 0,
    this.lastProbeAtMs,
    this.startupEwmaMs,
    this.rebufferRatioEwma,
    this.playbackSuccess = 0,
    this.playbackFailure = 0,
    this.updatedAtMs,
  });

  /// Weight of the newest sample in the moving averages.
  static const double ewmaAlpha = 0.3;

  // Latency ranges mapped linearly onto a 1.0 (best) .. 0.0 (worst) score.
  static const double _searchBestMs = 300;
  static const double _searchWorstMs = 5000;
  static const double _resolveBestMs = 2000;
  static const double _resolveWorstMs = 15000;
  static const double _ttfbBestMs = 200;
  static const double _ttfbWorstMs = 3000;

  // Download speed vs. the stream's bitrate: below 0.8x playback stalls,
  // 2x or more leaves comfortable room for buffering ahead.
  static const double _headroomWorst = 0.8;
  static const double _headroomBest = 2.0;

  // Used when the stream bitrate is unknown (e.g. plain MP4).
  static const double _throughputWorstBps = 1e6;
  static const double _throughputBestBps = 10e6;

  static const double _startupBestMs = 1000;
  static const double _startupWorstMs = 10000;

  // Share of viewing time spent stalled; 10% is already unwatchable.
  static const double _rebufferBest = 0.0;
  static const double _rebufferWorst = 0.10;

  // What viewers actually experienced (stalls, startup) and the video
  // server's speed predict smooth playback best, so they dominate.
  static const double _searchWeight = 0.10;
  static const double _resolveWeight = 0.15;
  static const double _ttfbWeight = 0.05;
  static const double _throughputWeight = 0.25;
  static const double _startupWeight = 0.10;
  static const double _rebufferWeight = 0.20;
  static const double _reliabilityWeight = 0.15;

  /// Search request round trip to the source site (includes rule parsing).
  double? searchLatencyEwmaMs;
  int? lastSearchLatencyMs;

  /// Time for the WebView to extract the playable media URL from an episode
  /// page. Usually dominated by the site's player page and its video host.
  double? resolveLatencyEwmaMs;
  int? lastResolveLatencyMs;

  /// Time to first byte from the video server (playlist or file).
  double? mediaTtfbEwmaMs;

  /// Measured download speed from the video server, in bits per second.
  double? throughputEwmaBps;
  int? lastThroughputBps;

  /// Download speed divided by the stream bitrate, when the bitrate is known.
  double? headroomEwma;

  /// Time from opening the media to the first frame, as seen in the player.
  double? startupEwmaMs;

  /// Share of viewing time spent stalled, from real playback sessions.
  double? rebufferRatioEwma;

  int searchSuccess;
  int searchFailure;
  int resolveSuccess;
  int resolveFailure;
  int probeSuccess;
  int probeFailure;
  int? lastProbeAtMs;
  int playbackSuccess;
  int playbackFailure;
  int? updatedAtMs;

  int get totalAttempts =>
      searchSuccess +
      searchFailure +
      resolveSuccess +
      resolveFailure +
      probeSuccess +
      probeFailure +
      playbackSuccess +
      playbackFailure;

  /// Success rate with Laplace smoothing, or null without any attempts.
  double? get reliability {
    final total = totalAttempts;
    if (total == 0) return null;
    final successes =
        searchSuccess + resolveSuccess + probeSuccess + playbackSuccess;
    return (successes + 1) / (total + 2);
  }

  /// Score in 0..1 for the video server's download speed, or null.
  double? get _throughputScore {
    final headroom = headroomEwma;
    if (headroom != null) {
      return _linearScore(headroom, _headroomBest, _headroomWorst);
    }
    final throughput = throughputEwmaBps;
    if (throughput == null) return null;
    return _linearScore(throughput, _throughputBestBps, _throughputWorstBps);
  }

  /// Combined score in 0..100, or null when nothing was measured yet.
  ///
  /// Components that have no data are left out and the remaining weights are
  /// renormalized, so a source that was only searched can still be ranked.
  double? get score {
    var weighted = 0.0;
    var weights = 0.0;
    final search = searchLatencyEwmaMs;
    if (search != null) {
      weighted +=
          _searchWeight * _linearScore(search, _searchBestMs, _searchWorstMs);
      weights += _searchWeight;
    }
    final resolve = resolveLatencyEwmaMs;
    if (resolve != null) {
      weighted +=
          _resolveWeight *
          _linearScore(resolve, _resolveBestMs, _resolveWorstMs);
      weights += _resolveWeight;
    }
    final ttfb = mediaTtfbEwmaMs;
    if (ttfb != null) {
      weighted += _ttfbWeight * _linearScore(ttfb, _ttfbBestMs, _ttfbWorstMs);
      weights += _ttfbWeight;
    }
    final throughput = _throughputScore;
    if (throughput != null) {
      weighted += _throughputWeight * throughput;
      weights += _throughputWeight;
    }
    final startup = startupEwmaMs;
    if (startup != null) {
      weighted +=
          _startupWeight *
          _linearScore(startup, _startupBestMs, _startupWorstMs);
      weights += _startupWeight;
    }
    final rebuffer = rebufferRatioEwma;
    if (rebuffer != null) {
      weighted +=
          _rebufferWeight *
          _linearScore(rebuffer, _rebufferBest, _rebufferWorst);
      weights += _rebufferWeight;
    }
    if (weights == 0) return null;
    final rate = reliability;
    if (rate != null) {
      weighted += _reliabilityWeight * rate;
      weights += _reliabilityWeight;
    }
    return weighted / weights * 100;
  }

  SourceQualityTier? get tier {
    final value = score;
    if (value == null) return null;
    if (value >= 70) return SourceQualityTier.good;
    if (value >= 40) return SourceQualityTier.fair;
    return SourceQualityTier.poor;
  }

  void addSearchSample(Duration latency) {
    final ms = latency.inMilliseconds;
    lastSearchLatencyMs = ms;
    searchLatencyEwmaMs = _ewma(searchLatencyEwmaMs, ms.toDouble());
    searchSuccess++;
    _touch();
  }

  void addSearchFailure() {
    searchFailure++;
    _touch();
  }

  void addResolveSample(Duration latency) {
    final ms = latency.inMilliseconds;
    lastResolveLatencyMs = ms;
    resolveLatencyEwmaMs = _ewma(resolveLatencyEwmaMs, ms.toDouble());
    resolveSuccess++;
    _touch();
  }

  void addResolveFailure() {
    resolveFailure++;
    _touch();
  }

  void addProbeSample({
    required Duration ttfb,
    required double throughputBps,
    double? headroom,
  }) {
    mediaTtfbEwmaMs = _ewma(mediaTtfbEwmaMs, ttfb.inMilliseconds.toDouble());
    throughputEwmaBps = _ewma(throughputEwmaBps, throughputBps);
    lastThroughputBps = throughputBps.round();
    if (headroom != null) headroomEwma = _ewma(headroomEwma, headroom);
    probeSuccess++;
    _touch();
    lastProbeAtMs = updatedAtMs;
  }

  void addProbeFailure() {
    probeFailure++;
    _touch();
    lastProbeAtMs = updatedAtMs;
  }

  /// Records one playback session. [startup] and [rebufferRatio] are null
  /// when that part could not be measured.
  void addPlaybackSample({
    Duration? startup,
    double? rebufferRatio,
    bool failed = false,
  }) {
    if (failed) {
      playbackFailure++;
    } else {
      playbackSuccess++;
      if (startup != null) {
        startupEwmaMs = _ewma(startupEwmaMs, startup.inMilliseconds.toDouble());
      }
      if (rebufferRatio != null) {
        rebufferRatioEwma = _ewma(rebufferRatioEwma, rebufferRatio);
      }
    }
    _touch();
  }

  void _touch() => updatedAtMs = DateTime.now().millisecondsSinceEpoch;

  static double _ewma(double? previous, double sample) => previous == null
      ? sample
      : ewmaAlpha * sample + (1 - ewmaAlpha) * previous;

  /// Maps [value] to 1.0 at [best] and 0.0 at [worst], clamped. Works for
  /// both lower-is-better and higher-is-better ranges.
  static double _linearScore(double value, double best, double worst) =>
      ((value - worst) / (best - worst)).clamp(0.0, 1.0);

  Map<String, dynamic> toJson() => {
    'searchLatencyEwmaMs': searchLatencyEwmaMs,
    'lastSearchLatencyMs': lastSearchLatencyMs,
    'resolveLatencyEwmaMs': resolveLatencyEwmaMs,
    'lastResolveLatencyMs': lastResolveLatencyMs,
    'searchSuccess': searchSuccess,
    'searchFailure': searchFailure,
    'resolveSuccess': resolveSuccess,
    'resolveFailure': resolveFailure,
    'mediaTtfbEwmaMs': mediaTtfbEwmaMs,
    'throughputEwmaBps': throughputEwmaBps,
    'lastThroughputBps': lastThroughputBps,
    'headroomEwma': headroomEwma,
    'probeSuccess': probeSuccess,
    'probeFailure': probeFailure,
    'lastProbeAtMs': lastProbeAtMs,
    'startupEwmaMs': startupEwmaMs,
    'rebufferRatioEwma': rebufferRatioEwma,
    'playbackSuccess': playbackSuccess,
    'playbackFailure': playbackFailure,
    'updatedAtMs': updatedAtMs,
  };

  factory SourceQualityStats.fromJson(Map<dynamic, dynamic> json) {
    double? asDouble(Object? value) => value is num ? value.toDouble() : null;
    int? asInt(Object? value) => value is num ? value.toInt() : null;
    return SourceQualityStats(
      searchLatencyEwmaMs: asDouble(json['searchLatencyEwmaMs']),
      lastSearchLatencyMs: asInt(json['lastSearchLatencyMs']),
      resolveLatencyEwmaMs: asDouble(json['resolveLatencyEwmaMs']),
      lastResolveLatencyMs: asInt(json['lastResolveLatencyMs']),
      searchSuccess: asInt(json['searchSuccess']) ?? 0,
      searchFailure: asInt(json['searchFailure']) ?? 0,
      resolveSuccess: asInt(json['resolveSuccess']) ?? 0,
      resolveFailure: asInt(json['resolveFailure']) ?? 0,
      mediaTtfbEwmaMs: asDouble(json['mediaTtfbEwmaMs']),
      throughputEwmaBps: asDouble(json['throughputEwmaBps']),
      lastThroughputBps: asInt(json['lastThroughputBps']),
      headroomEwma: asDouble(json['headroomEwma']),
      probeSuccess: asInt(json['probeSuccess']) ?? 0,
      probeFailure: asInt(json['probeFailure']) ?? 0,
      lastProbeAtMs: asInt(json['lastProbeAtMs']),
      startupEwmaMs: asDouble(json['startupEwmaMs']),
      rebufferRatioEwma: asDouble(json['rebufferRatioEwma']),
      playbackSuccess: asInt(json['playbackSuccess']) ?? 0,
      playbackFailure: asInt(json['playbackFailure']) ?? 0,
      updatedAtMs: asInt(json['updatedAtMs']),
    );
  }
}

/// Persistence backend for [SourceQualityTracker].
abstract class SourceQualityStore {
  Map<String, Map<dynamic, dynamic>> loadAll();
  Future<void> save(String sourceName, Map<String, dynamic> json);
}

class HiveSourceQualityStore implements SourceQualityStore {
  const HiveSourceQualityStore();

  @override
  Map<String, Map<dynamic, dynamic>> loadAll() {
    final box = GStorage.sourceQuality;
    return {
      for (final key in box.keys)
        if (key is String && box.get(key) is Map)
          key: box.get(key) as Map<dynamic, dynamic>,
    };
  }

  @override
  Future<void> save(String sourceName, Map<String, dynamic> json) =>
      GStorage.sourceQuality.put(sourceName, json);
}

/// Collects network quality measurements per source (plugin) and ranks them.
class SourceQualityTracker {
  SourceQualityTracker({SourceQualityStore? store}) : _store = store;

  static final SourceQualityTracker instance = SourceQualityTracker(
    store: const HiveSourceQualityStore(),
  );

  final SourceQualityStore? _store;
  Map<String, SourceQualityStats>? _stats;

  Map<String, SourceQualityStats> get _all => _stats ??= _load();

  Map<String, SourceQualityStats> _load() {
    final store = _store;
    if (store == null) return {};
    try {
      return {
        for (final entry in store.loadAll().entries)
          entry.key: SourceQualityStats.fromJson(entry.value),
      };
    } catch (error) {
      KazumiLogger().w(
        'SourceQualityTracker: failed to load stats',
        error: error,
      );
      return {};
    }
  }

  SourceQualityStats? statsFor(String sourceName) => _all[sourceName];

  void recordSearch(String sourceName, Duration latency) =>
      _update(sourceName, (stats) => stats.addSearchSample(latency));

  void recordSearchFailure(String sourceName) =>
      _update(sourceName, (stats) => stats.addSearchFailure());

  void recordResolve(String sourceName, Duration latency) =>
      _update(sourceName, (stats) => stats.addResolveSample(latency));

  void recordResolveFailure(String sourceName) =>
      _update(sourceName, (stats) => stats.addResolveFailure());

  void recordProbe(
    String sourceName, {
    required Duration ttfb,
    required double throughputBps,
    double? headroom,
  }) => _update(
    sourceName,
    (stats) => stats.addProbeSample(
      ttfb: ttfb,
      throughputBps: throughputBps,
      headroom: headroom,
    ),
  );

  void recordProbeFailure(String sourceName) =>
      _update(sourceName, (stats) => stats.addProbeFailure());

  void recordPlayback(
    String sourceName, {
    Duration? startup,
    double? rebufferRatio,
    bool failed = false,
  }) => _update(
    sourceName,
    (stats) => stats.addPlaybackSample(
      startup: startup,
      rebufferRatio: rebufferRatio,
      failed: failed,
    ),
  );

  /// Whether enough time passed since this source's last speed test, so
  /// switching episodes does not re-download test data every time.
  bool shouldProbe(
    String sourceName, {
    Duration minInterval = const Duration(minutes: 10),
  }) {
    final last = statsFor(sourceName)?.lastProbeAtMs;
    if (last == null) return true;
    final elapsed = DateTime.now().millisecondsSinceEpoch - last;
    return elapsed >= minInterval.inMilliseconds;
  }

  /// Picks the best-scoring source among [candidates].
  ///
  /// Returns null unless at least two candidates have a score: with a single
  /// option there is nothing to recommend.
  String? recommend(Iterable<String> candidates) {
    String? best;
    var bestScore = double.negativeInfinity;
    var scored = 0;
    for (final name in candidates) {
      final score = statsFor(name)?.score;
      if (score == null) continue;
      scored++;
      if (score > bestScore) {
        bestScore = score;
        best = name;
      }
    }
    return scored >= 2 ? best : null;
  }

  void _update(String sourceName, void Function(SourceQualityStats) apply) {
    if (sourceName.isEmpty) return;
    final stats = _all.putIfAbsent(sourceName, SourceQualityStats.new);
    apply(stats);
    final store = _store;
    if (store == null) return;
    unawaited(
      store.save(sourceName, stats.toJson()).catchError((Object error) {
        KazumiLogger().w(
          'SourceQualityTracker: failed to save stats',
          error: error,
        );
      }),
    );
  }
}

/// Formats a latency for compact display, e.g. `820ms` or `3.4s`.
String formatLatency(int milliseconds) => milliseconds < 1000
    ? '${milliseconds}ms'
    : '${(milliseconds / 1000).toStringAsFixed(milliseconds < 10000 ? 1 : 0)}s';

/// Formats a bit rate for compact display, e.g. `850Kbps` or `5.2Mbps`.
String formatBitrate(num bitsPerSecond) => bitsPerSecond < 1e6
    ? '${(bitsPerSecond / 1e3).round()}Kbps'
    : '${(bitsPerSecond / 1e6).toStringAsFixed(bitsPerSecond < 1e8 ? 1 : 0)}Mbps';

/// Rounds a score for display, guarding against NaN.
int displayScore(double score) =>
    score.isNaN ? 0 : math.max(0, math.min(100, score.round()));
