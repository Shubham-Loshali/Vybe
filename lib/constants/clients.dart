import 'package:vybe/utilities/staggered_lookup.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// Prefer the first client. A slow response can overlap the next lookup.
const fallbackClients = [YoutubeApiClient.visionOs, YoutubeApiClient.android];

// Client that produced the stream URL of each song, so playback can send
// the matching headers.
final Map<String, YoutubeApiClient> _songClients = {};

Future<StreamManifest> getManifestWithFallback(
  YoutubeExplode yt,
  String songId, {
  required Duration timeout,
  AudioOnlyStreamInfo? Function(StreamManifest)? selectAudio,
}) async {
  final clientTimeout = timeout > const Duration(seconds: 8)
      ? const Duration(seconds: 8)
      : timeout;
  final winner = await staggeredLookup(fallbackClients, (client) async {
    final manifest = await yt.videos.streams
        .getManifest(songId, ytClients: [client], selectAudio: selectAudio)
        .timeout(clientTimeout);
    if (manifest.audioOnly.isEmpty) {
      throw VideoUnavailableException('No audio streams for "$songId"');
    }
    return manifest;
  });
  // Only this client produced the selected URL. The slower response must
  // never replace its request headers.
  if (_songClients.length >= 200) _songClients.remove(_songClients.keys.first);
  _songClients[songId] = winner.source;
  return winner.value;
}

/// Headers googlevideo.com expects for URLs minted by the client that served
/// [songId]; a mismatched User-Agent can cause HTTP 403.
Map<String, String> streamPlaybackHeaders(String? songId) {
  final client = _songClients[songId] ?? fallbackClients.first;
  final userAgent = client.payload['context']?['client']?['userAgent'];
  return {
    if (userAgent is String) 'user-agent': userAgent,
    for (final entry in client.headers.entries) entry.key: '${entry.value}',
  };
}
