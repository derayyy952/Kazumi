import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/network/source_quality.dart';

class _MemoryStore implements SourceQualityStore {
  _MemoryStore([Map<String, Map<dynamic, dynamic>>? initial])
    : data = {...?initial};

  final Map<String, Map<dynamic, dynamic>> data;

  @override
  Map<String, Map<dynamic, dynamic>> loadAll() => data;

  @override
  Future<void> save(String sourceName, Map<String, dynamic> json) async {
    data[sourceName] = json;
  }
}

void main() {
  group('SourceQualityStats', () {
    test('has no score before any latency sample', () {
      final stats = SourceQualityStats()..addSearchFailure();
      expect(stats.score, isNull);
      expect(stats.tier, isNull);
    });

    test('first sample sets the average, later ones are smoothed', () {
      final stats = SourceQualityStats()
        ..addSearchSample(const Duration(milliseconds: 1000));
      expect(stats.searchLatencyEwmaMs, 1000);

      stats.addSearchSample(const Duration(milliseconds: 2000));
      expect(stats.searchLatencyEwmaMs, closeTo(1300, 0.001));
      expect(stats.lastSearchLatencyMs, 2000);
    });

    test('fast, reliable sources rate good and slow ones poor', () {
      final fast = SourceQualityStats()
        ..addSearchSample(const Duration(milliseconds: 300))
        ..addResolveSample(const Duration(seconds: 2));
      final slow = SourceQualityStats()
        ..addSearchSample(const Duration(seconds: 5))
        ..addResolveSample(const Duration(seconds: 15))
        ..addResolveFailure()
        ..addResolveFailure();

      expect(fast.tier, SourceQualityTier.good);
      expect(slow.tier, SourceQualityTier.poor);
      expect(fast.score!, greaterThan(slow.score!));
    });

    test('latency scores are clamped to the 0..100 range', () {
      final stats = SourceQualityStats()
        ..addSearchSample(const Duration(milliseconds: 10));
      expect(stats.score, lessThanOrEqualTo(100));

      final worst = SourceQualityStats()
        ..addSearchSample(const Duration(seconds: 60));
      expect(worst.score, greaterThanOrEqualTo(0));
    });

    test('survives a JSON round trip', () {
      final stats = SourceQualityStats()
        ..addSearchSample(const Duration(milliseconds: 800))
        ..addResolveSample(const Duration(seconds: 4))
        ..addSearchFailure();
      final copy = SourceQualityStats.fromJson(stats.toJson());

      expect(copy.searchLatencyEwmaMs, stats.searchLatencyEwmaMs);
      expect(copy.resolveLatencyEwmaMs, stats.resolveLatencyEwmaMs);
      expect(copy.searchFailure, 1);
      expect(copy.score, stats.score);
    });
  });

  group('SourceQualityTracker', () {
    test('recommends the best scored source among candidates', () {
      final tracker = SourceQualityTracker(store: _MemoryStore())
        ..recordSearch('slow', const Duration(seconds: 4))
        ..recordSearch('fast', const Duration(milliseconds: 400))
        ..recordSearch('ignored', const Duration(milliseconds: 100));

      expect(tracker.recommend(['slow', 'fast']), 'fast');
    });

    test('does not recommend with fewer than two scored candidates', () {
      final tracker = SourceQualityTracker(store: _MemoryStore())
        ..recordSearch('only', const Duration(milliseconds: 400));

      expect(tracker.recommend(['only', 'unknown']), isNull);
    });

    test('persists updates and reloads them', () async {
      final store = _MemoryStore();
      SourceQualityTracker(
        store: store,
      ).recordResolve('site', const Duration(seconds: 3));
      await Future<void>.delayed(Duration.zero);

      final reloaded = SourceQualityTracker(store: store);
      expect(reloaded.statsFor('site')?.resolveLatencyEwmaMs, 3000);
    });
  });

  test('formatLatency', () {
    expect(formatLatency(820), '820ms');
    expect(formatLatency(3400), '3.4s');
    expect(formatLatency(12000), '12s');
  });
}
