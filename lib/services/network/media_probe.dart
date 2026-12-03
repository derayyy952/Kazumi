import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:kazumi/request/clients/download_http_client.dart';
import 'package:kazumi/utils/m3u8_parser.dart';

/// Result of a short download test against a video server.
class MediaProbeResult {
  const MediaProbeResult({
    required this.ttfb,
    required this.bytes,
    required this.transferTime,
    required this.isHls,
    this.bitrateBps,
  });

  /// Time until the first response headers of the first request arrived.
  final Duration ttfb;

  /// Media bytes downloaded (segments or file body, not playlists).
  final int bytes;

  /// Wall time spent downloading [bytes], including per-segment requests.
  final Duration transferTime;

  final bool isHls;

  /// Stream bitrate: from the HLS master playlist, or estimated from a fully
  /// downloaded segment. Null when unknown (typically plain MP4).
  final int? bitrateBps;

  double get throughputBps => transferTime.inMicroseconds <= 0
      ? 0
      : bytes *
            8 *
            Duration.microsecondsPerSecond /
            transferTime.inMicroseconds;

  /// How many times faster than real time the server delivers the stream.
  double? get headroom {
    final bitrate = bitrateBps;
    if (bitrate == null || bitrate <= 0) return null;
    return throughputBps / bitrate;
  }

  @override
  String toString() =>
      'MediaProbeResult(ttfb: ${ttfb.inMilliseconds}ms, bytes: $bytes, '
      'transfer: ${transferTime.inMilliseconds}ms, '
      'throughput: ${(throughputBps / 1e6).toStringAsFixed(2)}Mbps, '
      'bitrate: $bitrateBps, hls: $isHls)';
}

class MediaProbeException implements Exception {
  const MediaProbeException(this.message);

  final String message;

  @override
  String toString() => 'MediaProbeException: $message';
}

/// Opens an HTTP GET and completes once response headers arrive, returning
/// the body as a byte stream.
typedef MediaStreamOpener =
    Future<Stream<List<int>>> Function(
      String url,
      Map<String, String> headers,
      CancelToken cancelToken,
    );

Future<Stream<List<int>>> _openWithDownloadClient(
  String url,
  Map<String, String> headers,
  CancelToken cancelToken,
) async {
  final response = await DownloadHttpClient.instance.getStream(
    url,
    headers: headers,
    receiveTimeout: const Duration(seconds: 10),
    cancelToken: cancelToken,
  );
  final body = response.data;
  if (body == null) throw const MediaProbeException('空响应');
  return body.stream;
}

/// Measures how fast a video server delivers a resolved media URL.
///
/// For HLS it reads the playlist (following a master playlist to its highest
/// bitrate variant, as the downloader does) and downloads a few segments; for
/// direct files it reads the start of the body. Downloads stop at [maxBytes]
/// or after [maxTransferTime], whichever comes first.
class MediaProbeService {
  MediaProbeService({
    MediaStreamOpener? opener,
    this.maxBytes = 2 * 1024 * 1024,
    this.maxTransferTime = const Duration(seconds: 8),
    this.maxPlaylistBytes = 1024 * 1024,
    this.maxSegments = 3,
  }) : _open = opener ?? _openWithDownloadClient;

  final MediaStreamOpener _open;
  final int maxBytes;
  final Duration maxTransferTime;
  final int maxPlaylistBytes;
  final int maxSegments;

  Future<MediaProbeResult> probe(
    String url, {
    Map<String, String> headers = const {},
    CancelToken? cancelToken,
  }) async {
    final token = cancelToken ?? CancelToken();
    final stopwatch = Stopwatch()..start();
    final reader = await _request(url, headers, token);
    final ttfb = stopwatch.elapsed;
    // Start timing the body now, so bytes peeked below count as transfer.
    final transfer = Stopwatch()..start();

    if (await reader.startsWithPlaylistTag()) {
      final playlist = await reader.readText(maxPlaylistBytes);
      return _probeHls(url, playlist, headers, token, ttfb);
    }

    // Direct file: keep reading the body we already have open.
    final bytes = await reader.drain(
      limit: maxBytes,
      deadline: maxTransferTime,
      elapsed: transfer,
    );
    await reader.cancel();
    if (bytes.count == 0) throw const MediaProbeException('未读取到视频数据');
    return MediaProbeResult(
      ttfb: ttfb,
      bytes: bytes.count,
      transferTime: transfer.elapsed,
      isHls: false,
    );
  }

  Future<MediaProbeResult> _probeHls(
    String url,
    String playlist,
    Map<String, String> headers,
    CancelToken token,
    Duration ttfb,
  ) async {
    var mediaUrl = url;
    var mediaPlaylist = playlist;
    int? bitrate;
    if (M3u8Parser.detectType(playlist) == M3u8Type.master) {
      final master = M3u8Parser.parseMasterPlaylist(playlist, url);
      if (master.variants.isEmpty) {
        throw const MediaProbeException('主播放列表没有可用码率');
      }
      final variant = master.bestVariant;
      if (variant.bandwidth > 0) bitrate = variant.bandwidth;
      mediaUrl = variant.uri;
      mediaPlaylist = await _fetchText(mediaUrl, headers, token);
    }

    final segments = M3u8Parser.parseMediaPlaylist(
      mediaPlaylist,
      mediaUrl,
    ).segments;
    if (segments.isEmpty) throw const MediaProbeException('播放列表中没有分片');

    // Skip the first segment when possible: it is often a short intro or an
    // inserted ad, and too small to measure speed reliably.
    final candidates = await M3u8Parser.resolveNestedSegments(
      segments.skip(segments.length > 1 ? 1 : 0).take(maxSegments).toList(),
      (nestedUrl) => _fetchText(nestedUrl, headers, token),
      maxDepth: 2,
    );
    if (candidates.isEmpty) throw const MediaProbeException('播放列表中没有分片');

    final transfer = Stopwatch()..start();
    var total = 0;
    int? estimatedBitrate;
    for (final segment in candidates) {
      final remaining = maxTransferTime - transfer.elapsed;
      if (total >= maxBytes || remaining <= Duration.zero) break;
      final reader = await _request(segment.uri, headers, token);
      final bytes = await reader.drain(
        limit: maxBytes - total,
        deadline: maxTransferTime,
        elapsed: transfer,
      );
      await reader.cancel();
      total += bytes.count;
      if (bytes.complete && segment.duration > 0) {
        final segmentBitrate = (bytes.count * 8 / segment.duration).round();
        if (segmentBitrate > (estimatedBitrate ?? 0)) {
          estimatedBitrate = segmentBitrate;
        }
      }
    }
    transfer.stop();
    if (total == 0) throw const MediaProbeException('未读取到视频数据');

    return MediaProbeResult(
      ttfb: ttfb,
      bytes: total,
      transferTime: transfer.elapsed,
      isHls: true,
      bitrateBps: bitrate ?? estimatedBitrate,
    );
  }

  Future<String> _fetchText(
    String url,
    Map<String, String> headers,
    CancelToken token,
  ) async {
    final reader = await _request(url, headers, token);
    return reader.readText(maxPlaylistBytes);
  }

  /// Opens [url] with its own cancel token, so stopping one download early
  /// does not abort the rest of the probe, while cancelling [parent] still
  /// aborts everything.
  Future<_BodyReader> _request(
    String url,
    Map<String, String> headers,
    CancelToken parent,
  ) async {
    if (parent.isCancelled) throw const MediaProbeCancelledException();
    final child = CancelToken();
    unawaited(parent.whenCancel.then((_) => child.cancel()));
    return _BodyReader(await _open(url, headers, child), child);
  }
}

class MediaProbeCancelledException extends MediaProbeException {
  const MediaProbeCancelledException() : super('测速已取消');
}

class _DrainResult {
  const _DrainResult(this.count, {required this.complete});

  final int count;

  /// True when the whole body was read before hitting a limit.
  final bool complete;
}

/// Sequential reader over a response body that allows peeking at the start.
class _BodyReader {
  _BodyReader(Stream<List<int>> stream, this._token)
    : _iterator = StreamIterator(stream);

  final StreamIterator<List<int>> _iterator;
  final CancelToken _token;
  final List<int> _buffered = [];
  bool _done = false;

  Future<bool> _fill(int minBytes) async {
    while (_buffered.length < minBytes && !_done) {
      if (await _iterator.moveNext()) {
        _buffered.addAll(_iterator.current);
      } else {
        _done = true;
      }
    }
    return _buffered.length >= minBytes;
  }

  /// Whether the body starts with `#EXTM3U`, ignoring a BOM and whitespace.
  Future<bool> startsWithPlaylistTag() async {
    await _fill(64);
    final head = utf8.decode(_buffered, allowMalformed: true);
    return head.replaceFirst('﻿', '').trimLeft().startsWith('#EXTM3U');
  }

  Future<String> readText(int maxBytes) async {
    await _fill(maxBytes + 1);
    await cancel();
    if (_buffered.length > maxBytes) {
      throw const MediaProbeException('播放列表过大');
    }
    return utf8.decode(_buffered, allowMalformed: true);
  }

  /// Counts bytes until [limit], end of body, or [deadline] on [elapsed].
  Future<_DrainResult> drain({
    required int limit,
    required Duration deadline,
    required Stopwatch elapsed,
  }) async {
    var count = _buffered.length;
    _buffered.clear();
    while (count < limit && elapsed.elapsed < deadline) {
      if (_done || !await _iterator.moveNext()) {
        _done = true;
        return _DrainResult(count, complete: true);
      }
      count += _iterator.current.length;
    }
    return _DrainResult(count, complete: false);
  }

  /// Stops reading and aborts the request if it is still transferring.
  Future<void> cancel() async {
    // Detach first so the abort error is not delivered to a listener.
    final stillOpen = !_done;
    await _iterator.cancel();
    if (stillOpen && !_token.isCancelled) _token.cancel('probe finished');
  }
}
