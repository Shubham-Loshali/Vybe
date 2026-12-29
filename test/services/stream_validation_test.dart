import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vybe/constants/clients.dart';
import 'package:vybe/utilities/app_utils.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

void main() {
  const id = 'abcdefghijk';
  late YoutubeExplode yt;
  late List<String> probes;
  late int pages;
  late int failures;
  late bool includeVideo;
  late bool badUrl;

  setUp(() {
    pages = 0;
    failures = 0;
    includeVideo = false;
    badUrl = false;
    probes = [];
    final client = MockClient((request) async {
      if (request.method == 'GET' && request.url.path == '/watch') {
        pages++;
        return http.Response(
          '<html><head><meta property="og:url" content="test">'
          '<script>ytcfg.set({"INNERTUBE_CONTEXT":{"client":{"visitorData":"test"}}});</script>'
          '</head><body><div id="player"></div></body></html>',
          200,
          request: request,
          headers: {'set-cookie': 'session=test;'},
        );
      }
      if (request.method == 'POST') {
        return http.Response(
          jsonEncode({
            'playabilityStatus': {'status': 'OK'},
            'videoDetails': {'videoId': id},
            'streamingData': {
              'adaptiveFormats': [
                if (includeVideo)
                  {
                    'itag': 137,
                    'url': 'https://example.org/unused',
                    'mimeType': 'video/mp4; codecs="avc1.640028"',
                    'bitrate': 3000000,
                    'quality': 'hd1080',
                  },
                for (final tag in [139, 140])
                  {
                    'itag': tag,
                    'url': badUrl && tag == 140
                        ? '/missing-host'
                        : 'https://example.org/$tag',
                    'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                    'contentLength': '100000',
                    'bitrate': tag == 139 ? 48000 : 128000,
                    'audioQuality': 'AUDIO_QUALITY_MEDIUM',
                    'quality': 'tiny',
                  },
              ],
            },
          }),
          200,
          request: request,
        );
      }
      if (request.method == 'HEAD') {
        probes.add(request.url.path);
        return http.Response('', probes.length <= failures ? 403 : 200);
      }
      fail('Unexpected request ${request.method} ${request.url.path}');
    });
    yt = YoutubeExplode(httpClient: YoutubeHttpClient(client));
    addTearDown(yt.close);
  });

  Future<StreamManifest> resolve(String quality) => getManifestWithFallback(
    yt,
    id,
    timeout: const Duration(seconds: 5),
    selectAudio: (manifest) =>
        selectAudioOnlyStreamForQuality(manifest.audioOnly, quality: quality),
  );

  test('checks the requested audio quality before returning the URL', () async {
    await resolve('high');
    await resolve('low');
    expect(probes, ['/140', '/139']);
    expect(pages, 2);
  });

  test(
    'a rejected URL is rechecked and only one retry reuses the page',
    () async {
      failures = 2;
      await yt.videos.streams.getManifest(
        id,
        ytClients: [YoutubeApiClient.visionOs],
        selectAudio: (manifest) => manifest.audioOnly.last,
      );
      expect(probes, ['/140', '/140', '/140']);
      expect(pages, 2);
    },
  );

  test(
    'audio lookups skip probes for video formats with missing length',
    () async {
      includeVideo = true;
      final manifest = await resolve('high');
      expect(manifest.video, isEmpty);
      expect(probes, ['/140']);
    },
  );

  test(
    'a malformed source does not prevent playback of a valid format',
    () async {
      badUrl = true;
      final manifest = await resolve('high');
      expect(manifest.audioOnly.single.tag, 139);
      expect(probes, ['/139']);
    },
  );

  test('other callers still validate the first stream', () async {
    await yt.videos.streams.getManifest(
      id,
      ytClients: [YoutubeApiClient.visionOs],
      requireWatchPage: false,
    );
    expect(probes, ['/139']);
    expect(pages, 0);
  });
}
