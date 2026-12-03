import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/network/media_probe.dart';
import 'package:kazumi/services/network/source_quality.dart';

/// Serves canned bodies in fixed-size chunks and records what was requested.
class _FakeServer {
  _FakeServer(this.bodies);

  final Map<String, List<int>> bodies;
  static const chunkSize = 1000;
  final List<String> requested = [];
  final List<Map<String, String>> requestHeaders = [];
  final List<CancelToken> tokens = [];

  Future<Stream<List<int>>> open(
    String url,
    Map<String, String> headers,
    CancelToken cancelToken,
  ) async {
    requested.add(url);
    requestHeaders.add(headers);
    tokens.add(cancelToken);
    final body = bodies[url];
    if (body == null) throw Exception('404 $url');
    return Stream.fromIterable([
      for (var i = 0; i < body.length; i += chunkSize)
        body.sublist(
          i,
          i + chunkSize > body.length ? body.length : i + chunkSize,
        ),
    ]);
  }
}

List<int> _text(String value) => utf8.encode(value);
List<int> _bytes(int count) => List<int>.filled(count, 0);

const _base = 'https://cdn.example.com/video';

void main() {
  group('MediaProbeService', () {
    test('direct file reads the body up to the byte limit', () async {
      final server = _FakeServer({'$_base/ep1.mp4': _bytes(50000)});
      final result = await MediaProbeService(
        opener: server.open,
        maxBytes: 5000,
      ).probe('$_base/ep1.mp4', headers: {'referer': 'https://site.example'});

      expect(result.isHls, isFalse);
      expect(result.bytes, 5000);
      expect(result.bitrateBps, isNull);
      expect(result.headroom, isNull);
      expect(server.requestHeaders.single['referer'], 'https://site.example');
      // Stopped early, so the request is aborted instead of draining 50 KB.
      expect(server.tokens.single.isCancelled, isTrue);
    });

    test(
      'master playlist follows best variant and uses its bandwidth',
      () async {
        final server = _FakeServer({
          '$_base/master.m3u8': _text(
            '#EXTM3U\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360\n'
            'low/index.m3u8\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1920x1080\n'
            'high/index.m3u8\n',
          ),
          '$_base/high/index.m3u8': _text(
            '#EXTM3U\n'
            '#EXT-X-TARGETDURATION:4\n'
            '#EXTINF:4.0,\nseg0.ts\n'
            '#EXTINF:4.0,\nseg1.ts\n'
            '#EXTINF:4.0,\nseg2.ts\n'
            '#EXT-X-ENDLIST\n',
          ),
          '$_base/high/seg0.ts': _bytes(3000),
          '$_base/high/seg1.ts': _bytes(4000),
          '$_base/high/seg2.ts': _bytes(4000),
        });

        final result = await MediaProbeService(
          opener: server.open,
        ).probe('$_base/master.m3u8');

        expect(result.isHls, isTrue);
        expect(result.bitrateBps, 2400000);
        // First segment is skipped; the next two are measured.
        expect(server.requested, isNot(contains('$_base/high/seg0.ts')));
        expect(server.requested, contains('$_base/high/seg1.ts'));
        expect(result.bytes, 8000);
        expect(server.requested, isNot(contains('$_base/low/index.m3u8')));
      },
    );

    test('media playlist estimates bitrate from a complete segment', () async {
      final server = _FakeServer({
        '$_base/index.m3u8': _text(
          '﻿  #EXTM3U\n'
          '#EXT-X-TARGETDURATION:2\n'
          '#EXTINF:2.0,\na.ts\n'
          '#EXTINF:2.0,\nb.ts\n'
          '#EXT-X-ENDLIST\n',
        ),
        '$_base/a.ts': _bytes(1000),
        '$_base/b.ts': _bytes(10000),
      });

      final result = await MediaProbeService(
        opener: server.open,
      ).probe('$_base/index.m3u8');

      expect(result.bytes, 10000);
      expect(result.bitrateBps, 10000 * 8 ~/ 2);
    });

    test('playlist without segments fails', () async {
      final server = _FakeServer({
        '$_base/empty.m3u8': _text('#EXTM3U\n#EXT-X-ENDLIST\n'),
      });

      await expectLater(
        MediaProbeService(opener: server.open).probe('$_base/empty.m3u8'),
        throwsA(isA<MediaProbeException>()),
      );
    });

    test('a cancelled probe stops before requesting segments', () async {
      final server = _FakeServer({
        '$_base/index.m3u8': _text('#EXTM3U\n#EXTINF:2.0,\na.ts\n'),
        '$_base/a.ts': _bytes(1000),
      });
      final token = CancelToken()..cancel();

      await expectLater(
        MediaProbeService(
          opener: server.open,
        ).probe('$_base/index.m3u8', cancelToken: token),
        throwsA(isA<MediaProbeCancelledException>()),
      );
      expect(server.requested, isEmpty);
    });
  });

  test('throughput and headroom are derived from bytes and time', () {
    const result = MediaProbeResult(
      ttfb: Duration(milliseconds: 100),
      bytes: 1000000,
      transferTime: Duration(seconds: 2),
      isHls: true,
      bitrateBps: 2000000,
    );
    expect(result.throughputBps, 4000000);
    expect(result.headroom, 2.0);
  });

  group('probe results in SourceQualityStats', () {
    test('ample headroom outranks a server slower than the bitrate', () {
      SourceQualityStats probed(double headroom) => SourceQualityStats()
        ..addSearchSample(const Duration(milliseconds: 800))
        ..addProbeSample(
          ttfb: const Duration(milliseconds: 300),
          throughputBps: 4e6,
          headroom: headroom,
        );

      final smooth = probed(2.5);
      final stalling = probed(0.6);
      expect(smooth.score!, greaterThan(stalling.score!));
      expect(stalling.tier, isNot(SourceQualityTier.good));
    });

    test('raw throughput is used when the bitrate is unknown', () {
      SourceQualityStats probed(double bps) => SourceQualityStats()
        ..addProbeSample(
          ttfb: const Duration(milliseconds: 300),
          throughputBps: bps,
        );

      expect(probed(12e6).score!, greaterThan(probed(0.5e6).score!));
    });

    test('probe fields survive a JSON round trip', () {
      final stats = SourceQualityStats()
        ..addProbeSample(
          ttfb: const Duration(milliseconds: 250),
          throughputBps: 3e6,
          headroom: 1.5,
        )
        ..addProbeFailure();
      final copy = SourceQualityStats.fromJson(stats.toJson());

      expect(copy.throughputEwmaBps, 3e6);
      expect(copy.headroomEwma, 1.5);
      expect(copy.mediaTtfbEwmaMs, 250);
      expect(copy.probeFailure, 1);
      expect(copy.lastProbeAtMs, isNotNull);
    });

    test('shouldProbe waits for the interval after a probe', () {
      final tracker = SourceQualityTracker()
        ..recordProbe('site', ttfb: Duration.zero, throughputBps: 1e6);

      expect(tracker.shouldProbe('site'), isFalse);
      expect(tracker.shouldProbe('site', minInterval: Duration.zero), isTrue);
      expect(tracker.shouldProbe('other'), isTrue);
    });
  });

  test('formatBitrate', () {
    expect(formatBitrate(850000), '850Kbps');
    expect(formatBitrate(5200000), '5.2Mbps');
  });
}
