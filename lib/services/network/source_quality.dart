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
    this.updatedAtMs,
  });

  /// Weight of the newest sample in the moving averages.
  static const double ewmaAlpha = 0.3;

  // Latency ranges mapped linearly onto a 1.0 (best) .. 0.0 (worst) score.
  static const double _searchBestMs = 300;
  static const double _searchWorstMs = 5000;
  static const double _resolveBestMs = 2000;
  static const double _resolveWorstMs = 15000;

  static const double _searchWeight = 0.35;
  static const double _resolveWeight = 0.40;
  static const double _reliabilityWeight = 0.25;

  /// Search request round trip to the source site (includes rule parsing).
  double? searchLatencyEwmaMs;
  int? lastSearchLatencyMs;

  /// Time for the WebView to extract the playable media URL from an episode
  /// page. Usually dominated by the site's player page and its video host.
  double? resolveLatencyEwmaMs;
  int? lastResolveLatencyMs;

  int searchSuccess;
  int searchFailure;
  int resolveSuccess;
  int resolveFailure;
  int? updatedAtMs;

  int get totalAttempts =>
      searchSuccess + searchFailure + resolveSuccess + resolveFailure;

  /// Success rate with Laplace smoothing, or null without any attempts.
  double? get reliability {
    final total = totalAttempts;
    if (total == 0) return null;
    return (searchSuccess + resolveSuccess + 1) / (total + 2);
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

  void _touch() => updatedAtMs = DateTime.now().millisecondsSinceEpoch;

  static double _ewma(double? previous, double sample) => previous == null
      ? sample
      : ewmaAlpha * sample + (1 - ewmaAlpha) * previous;

  static double _linearScore(double value, double best, double worst) =>
      (1 - (value - best) / (worst - best)).clamp(0.0, 1.0);

  Map<String, dynamic> toJson() => {
    'searchLatencyEwmaMs': searchLatencyEwmaMs,
    'lastSearchLatencyMs': lastSearchLatencyMs,
    'resolveLatencyEwmaMs': resolveLatencyEwmaMs,
    'lastResolveLatencyMs': lastResolveLatencyMs,
    'searchSuccess': searchSuccess,
    'searchFailure': searchFailure,
    'resolveSuccess': resolveSuccess,
    'resolveFailure': resolveFailure,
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

/// Rounds a score for display, guarding against NaN.
int displayScore(double score) =>
    score.isNaN ? 0 : math.max(0, math.min(100, score.round()));
