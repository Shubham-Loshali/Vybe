import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:vybe/constants/clients.dart';
import 'package:vybe/main.dart' show logger;
import 'package:vybe/services/artist_service.dart' show ytMusicClient;
import 'package:vybe/services/data_manager.dart';
import 'package:vybe/services/explore_service.dart';
import 'package:vybe/services/io_service.dart';
import 'package:vybe/services/lyrics_manager.dart';
import 'package:vybe/services/playlists_manager.dart';
import 'package:vybe/services/proxy_manager.dart';
import 'package:vybe/services/settings_manager.dart';
import 'package:vybe/utilities/app_utils.dart';
import 'package:vybe/utilities/formatter.dart';
import 'package:vybe/utilities/map_utils.dart';
import 'package:vybe/utilities/stream_prefetch.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

List globalSongs = [];

ValueNotifier<List> userLikedSongsList = ValueNotifier<List>(
  Hive.box('user').get('likedSongs', defaultValue: []),
);

ValueNotifier<List<String>> userLikedRadioStations =
    ValueNotifier<List<String>>(
      List<String>.from(
        Hive.box('user').get('likedRadioStations', defaultValue: []),
      ),
    );

ValueNotifier<List> userRecentlyPlayed = ValueNotifier<List>(
  Hive.box('user').get('recentlyPlayedSongs', defaultValue: []),
);
ValueNotifier<List> userOfflineSongs = ValueNotifier<List>(
  Hive.box('userNoBackup').get('offlineSongs', defaultValue: []),
);

Set<String> _createSongIdCache(ValueNotifier<List> source) {
  final cache = _songIds(source.value);

  source.addListener(() {
    cache
      ..clear()
      ..addAll(_songIds(source.value));
  });

  return cache;
}

Set<String> _songIds(Iterable songs) =>
    songs.whereType<Map>().map(songYtid).whereType<String>().toSet();

final _cachedLikedSongIds = _createSongIdCache(userLikedSongsList);
final _cachedOfflineSongIds = _createSongIdCache(userOfflineSongs);

var _songLikeUpdateToken = 0;
final _latestSongLikeUpdateTokens = <String, int>{};

final lyrics = ValueNotifier<String?>(null);
String? lastFetchedLyrics;

void reloadSongLibraryStateFromStorage() {
  final userBox = Hive.box('user');
  userLikedRadioStations.value = List<String>.from(
    userBox.get('likedRadioStations', defaultValue: []),
  );
  userLikedSongsList.value = List.from(
    userBox.get('likedSongs', defaultValue: []),
  );
  userRecentlyPlayed.value = List.from(
    userBox.get('recentlyPlayedSongs', defaultValue: []),
  );
}

// Timeouts and durations used across manifest fetching and cache validation.
const Duration _manifestTimeout = Duration(seconds: 12);
const Duration _cacheValidationDuration = Duration(hours: 1);

/// Fetches a stream manifest for a song, honoring proxy settings.
Future<StreamManifest?> _fetchStreamManifest(
  String songId,
  String quality,
) async {
  if (useProxy.value) {
    return ProxyManager().getSongManifest(songId).timeout(_manifestTimeout);
  }

  // With proxies disabled, use only the direct clients. Waiting for a
  // separate proxy pool here used to add up to 12s after a failed lookup.
  return getManifestWithFallback(
    ytClient,
    songId,
    timeout: _manifestTimeout,
    selectAudio: (manifest) =>
        selectAudioOnlyStreamForQuality(manifest.audioOnly, quality: quality),
  );
}

/// Returns a cached song URL if present and still valid.
Future<String?> _getCachedSongUrl(
  String songId,
  String cacheKey,
  Duration cacheDuration,
) async {
  final cachedUrl = await getData(
    'cache',
    cacheKey,
    cachingDuration: cacheDuration,
  );

  if (cachedUrl is! String || cachedUrl.isEmpty) {
    return null;
  }

  // Stream URLs say when they expire. Trusting that avoids a network check
  // (up to 1.5 s) before replaying a song; a URL that fails anyway is
  // refetched by the player's retry.
  final expiry = _streamUrlExpiry(cachedUrl);
  if (expiry != null) {
    if (expiry.isAfter(DateTime.now().add(const Duration(minutes: 5)))) {
      return cachedUrl;
    }
    await deleteData('cache', cacheKey);
    await deleteData('cache', '${cacheKey}_date');
    return null;
  }

  final cacheBox = await Hive.openBox('cache');
  final cacheDate = cacheBox.get('${cacheKey}_date') as DateTime?;
  final now = DateTime.now();
  final isOld =
      cacheDate != null && now.difference(cacheDate) > _cacheValidationDuration;

  if (!isOld) {
    return cachedUrl;
  }

  if (await _validateCachedUrl(songId, cachedUrl)) {
    return cachedUrl;
  }

  await deleteData('cache', cacheKey);
  await deleteData('cache', '${cacheKey}_date');
  return null;
}

/// The expiry time in a YouTube stream URL's `expire` parameter, if any.
DateTime? _streamUrlExpiry(String url) {
  final seconds = int.tryParse(
    Uri.tryParse(url)?.queryParameters['expire'] ?? '',
  );
  return seconds == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
}

/// Starts looking up stream URLs for [songs] in the background to reduce
/// the wait after a tap. Songs already cached, downloaded or live are
/// skipped, and at most [limit] are looked up.
void prefetchSongStreamUrls(
  Iterable<dynamic> songs, {
  int limit = 3,
  bool parallel = false,
  bool Function()? isCurrent,
}) {
  if (offlineMode.value) return;
  final ids = <String>{};
  for (final song in songs) {
    if (ids.length >= limit) break;
    if (song is! Map || song['isLive'] == true) continue;
    final id = (song['ytid'] ?? song['id'])?.toString();
    if (id == null || id.isEmpty || isSongAlreadyOffline(id)) continue;
    final key = 'song_${id}_${audioQualitySetting.value}_url';
    final cached = _memoryStreamUrlCache[key];
    if (cached != null && cached.expiry.isAfter(DateTime.now())) continue;
    ids.add(id);
  }
  if (ids.isEmpty) return;
  unawaited(
    prefetchStreamMetadata(
      ids,
      parallel: parallel,
      isCurrent: () => !offlineMode.value && (isCurrent?.call() ?? true),
      resolve: (id) async {
        await fetchSongStreamUrl(id, false);
      },
    ),
  );
}

/// Checks if a cached URL still responds successfully.
Future<bool> _validateCachedUrl(String songId, String cachedUrl) async {
  try {
    final response = await http
        .head(Uri.parse(cachedUrl), headers: streamPlaybackHeaders(songId))
        .timeout(const Duration(milliseconds: 1500));
    return response.statusCode >= 200 && response.statusCode < 300;
  } catch (_) {
    return false;
  }
}

Future<List> fetchSongsList(String searchQuery) async {
  return ExploreService.instance.searchSongs(searchQuery);
}

Future<List> getRecommendedSongs() async {
  try {
    if (externalRecommendations.value && userRecentlyPlayed.value.isNotEmpty) {
      return await _getRecommendationsFromRecentlyPlayed();
    } else {
      return await _getRecommendationsFromMixedSources();
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error in getRecommendedSongs',
      error: e,
      stackTrace: stackTrace,
    );
    return [];
  }
}

Future<List> _getRecommendationsFromRecentlyPlayed() async {
  final seedPool = userRecentlyPlayed.value.isNotEmpty
      ? userRecentlyPlayed.value
      : userLikedSongsList.value;
  if (seedPool.isEmpty) {
    return await _getRecommendationsFromMixedSources();
  }
  // Maintain chronological recency order: most recently played song is seed #0 with highest weight
  final recent = seedPool
      .whereType<Map>()
      .where((s) => (s['ytid']?.toString() ?? '').isNotEmpty)
      .take(5)
      .toList();

  return _getRecommendationsFromSeedSongs(recent);
}

/// Expands seed songs into related videos and ranks them for home and playlist recommendations.
Future<List> _getRecommendationsFromSeedSongs(
  List seedSongs, {
  int tracksPerSeed = 8,
}) async {
  final seeds = seedSongs
      .whereType<Map>()
      .where((song) => (song['ytid']?.toString() ?? '').isNotEmpty)
      .toList();
  if (seeds.isEmpty) return [];

  final scores = <String, double>{};
  final songMap = <String, Map>{};

  final futures = seeds.asMap().entries.map((entry) async {
    final seedIndex = entry.key;
    final songData = entry.value;
    try {
      final song = await ytClient.videos.get(songData['ytid']);
      final related = await ytClient.videos.getRelatedVideos(song) ?? [];
      for (var i = 0; i < related.length && i < tracksPerSeed; i++) {
        final s = returnSongLayout(0, related[i]);
        final id = s['ytid'];
        final positionWeight = 1.0 - (i / tracksPerSeed);
        final recencyWeight = 1.0 - (seedIndex / seeds.length);
        scores[id] = (scores[id] ?? 0) + positionWeight * recencyWeight;
        songMap[id] = s;
      }
    } catch (e, st) {
      logger.log(
        'related videos error for ${songData['ytid']}',
        error: e,
        stackTrace: st,
      );
    }
  }).toList();

  await Future.wait(futures);

  final sorted = scores.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  return sorted.take(15).map((e) => songMap[e.key]!).toList();
}

/// Number of playlist tracks used to seed recommendations while keeping network cost bounded.
const _playlistRecommendationSeedCount = 5;

/// In-memory recommendations cache keyed by playlist ytid and cleared on app restart.
final Map<String, List> _playlistRecommendationsCache = {};

/// Use the existing related-track ranking for a Home shelf with a named seed.
Future<List<Map>> getHomeSeedRecommendations(Map seed) async {
  final id = seed['ytid']?.toString();
  if (id == null || id.isEmpty) return [];
  final key = 'home_related_v2_$id';
  final cached = await getData(
    'cache',
    key,
    cachingDuration: const Duration(hours: 6),
  );
  if (cached is List) return cached.whereType<Map>().toList();
  final songs = await _getRecommendationsFromSeedSongs([
    seed,
  ], tracksPerSeed: 15);
  if (songs.isNotEmpty) await addOrUpdateData('cache', key, songs);
  return songs.whereType<Map>().toList();
}

/// Gets playlist-seeded recommendations, reusing cached results and returning an empty list on failure.
Future<List> getRecommendedSongsForPlaylist(
  String playlistId,
  List playlistSongs,
) async {
  try {
    final existingIds = playlistSongs
        .whereType<Map>()
        .map((song) => song['ytid']?.toString())
        .toSet();

    final cached = _playlistRecommendationsCache[playlistId];
    if (cached != null) {
      final stillFresh = cached
          .where((song) => !existingIds.contains(song['ytid']?.toString()))
          .toList();
      if (stillFresh.isNotEmpty) return stillFresh;
    }

    final seeds = _sampleSeedSongs(
      playlistSongs,
      _playlistRecommendationSeedCount,
    );
    final recommendations = await _getRecommendationsFromSeedSongs(seeds);
    final filtered = recommendations
        .where((song) => !existingIds.contains(song['ytid']?.toString()))
        .toList();

    _playlistRecommendationsCache[playlistId] = filtered;
    return filtered;
  } catch (e, stackTrace) {
    logger.log(
      'Error in getRecommendedSongsForPlaylist',
      error: e,
      stackTrace: stackTrace,
    );
    return [];
  }
}

/// Uniformly samples up to [count] valid songs in one pass without copying or shuffling the playlist.
List<Map> _sampleSeedSongs(List songs, int count) {
  final random = Random();
  final reservoir = <Map>[];
  var seen = 0;

  for (final song in songs) {
    if (song is! Map || (song['ytid']?.toString() ?? '').isEmpty) continue;
    seen++;
    if (reservoir.length < count) {
      reservoir.add(song);
    } else {
      final slot = random.nextInt(seen);
      if (slot < count) reservoir[slot] = song;
    }
  }

  return reservoir;
}

Future<List> _getRecommendationsFromMixedSources() async {
  final recommendationSources = <Iterable<dynamic>>[
    userLikedSongsList.value,
    userRecentlyPlayed.value,
  ];

  if (globalSongs.isEmpty) {
    try {
      final explorePlaylists = await ExploreService.instance
          .fetchExplorePlaylists();
      if (explorePlaylists.isNotEmpty) {
        final firstId = explorePlaylists.first['ytid']?.toString() ?? '';
        if (firstId.isNotEmpty) {
          globalSongs = await getSongsFromPlaylist(firstId);
        }
      }
    } catch (_) {}
  }
  if (globalSongs.isNotEmpty) {
    recommendationSources.add(globalSongs.take(10));
  }

  if (userCustomPlaylists.value.isNotEmpty) {
    for (final userPlaylist in userCustomPlaylists.value) {
      final playlistSongs = userPlaylist['list'] as List;
      recommendationSources.add(_sampleSeedSongs(playlistSongs, 5));
    }
  }

  return sampleUniqueSongs(recommendationSources, 15);
}

Future<void> updateSongLikeStatus(
  dynamic songId,
  bool add, {
  Map? songData,
}) async {
  try {
    final normalizedSongId = songId?.toString().trim() ?? '';
    if (normalizedSongId.isEmpty) return;

    final updateToken = ++_songLikeUpdateToken;
    _latestSongLikeUpdateTokens[normalizedSongId] = updateToken;

    final songToAdd = add
        ? await _resolveSongForLikedStatus(normalizedSongId, songData)
        : null;

    if (_latestSongLikeUpdateTokens[normalizedSongId] != updateToken) {
      return;
    }

    final updatedLikedSongs = _deduplicateLikedSongs(userLikedSongsList.value);

    if (add) {
      if (songToAdd != null &&
          !updatedLikedSongs.any(
            (song) => song['ytid']?.toString() == normalizedSongId,
          )) {
        updatedLikedSongs.insert(0, songToAdd);
      }
    } else {
      updatedLikedSongs.removeWhere(
        (song) => song['ytid']?.toString() == normalizedSongId,
      );
    }

    if (_likedSongIdsAreEqual(userLikedSongsList.value, updatedLikedSongs))
      return;

    userLikedSongsList.value = updatedLikedSongs;
    unawaited(
      addOrUpdateData<List>('user', 'likedSongs', userLikedSongsList.value),
    );
  } catch (e, stackTrace) {
    logger.log(
      'Error updating song like status',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

Future<Map?> _resolveSongForLikedStatus(String songId, Map? songData) async {
  if (songData?['ytid']?.toString() == songId) {
    return Map<String, dynamic>.from(songData!);
  }

  final cachedSong = findSongByYtid(userLikedSongsList.value, songId);
  if (cachedSong != null) return Map<String, dynamic>.from(cachedSong);

  return getSongDetails(userLikedSongsList.value.length, songId);
}

List _deduplicateLikedSongs(Iterable<dynamic> likedSongs) {
  final seenSongIds = <String>{};
  final deduplicatedSongs = [];

  for (final song in likedSongs) {
    if (song is! Map) {
      deduplicatedSongs.add(song);
      continue;
    }

    final songId = song['ytid']?.toString();
    if (songId == null || songId.isEmpty) {
      deduplicatedSongs.add(song);
      continue;
    }

    if (seenSongIds.add(songId)) {
      deduplicatedSongs.add(song);
    }
  }

  return deduplicatedSongs;
}

bool _likedSongIdsAreEqual(List previous, List updated) {
  if (previous.length != updated.length) return false;

  for (var i = 0; i < previous.length; i++) {
    final previousSong = previous[i];
    final updatedSong = updated[i];
    if (previousSong is! Map || updatedSong is! Map) {
      if (previousSong != updatedSong) return false;
      continue;
    }

    if (previousSong['ytid']?.toString() != updatedSong['ytid']?.toString()) {
      return false;
    }
  }

  return true;
}

Future<void> renameSongInLikedSongs(
  dynamic songId,
  String newTitle,
  String newArtist,
) async {
  try {
    final songIndex = userLikedSongsList.value.indexWhere(
      (song) => song['ytid'] == songId,
    );

    if (songIndex != -1) {
      final updatedList = List.from(userLikedSongsList.value);
      updatedList[songIndex] = Map.from(updatedList[songIndex] as Map)
        ..['title'] = newTitle
        ..['artist'] = newArtist;
      userLikedSongsList.value = updatedList;

      unawaited(
        addOrUpdateData<List>('user', 'likedSongs', userLikedSongsList.value),
      );
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error renaming song in liked songs',
      error: e,
      stackTrace: stackTrace,
    );
    rethrow;
  }
}

bool isSongAlreadyLiked(songIdToCheck) {
  final songId = songIdToCheck?.toString();
  return songId != null && _cachedLikedSongIds.contains(songId);
}

bool isPlaylistAlreadyLiked(playlistIdToCheck) {
  final playlistId = playlistIdToCheck?.toString();
  if (playlistId == null || playlistId.isEmpty) return false;
  return userLikedPlaylists.value.any(
    (playlist) => playlist['ytid']?.toString() == playlistId,
  );
}

bool isRadioStationLiked(String radioStationId) {
  return userLikedRadioStations.value.contains(radioStationId);
}

Future<void> addRadioStationToLiked(String radioStationId) async {
  if (!userLikedRadioStations.value.contains(radioStationId)) {
    final updatedList = List<String>.from(userLikedRadioStations.value)
      ..add(radioStationId);
    userLikedRadioStations.value = updatedList;
    await addOrUpdateData<List<String>>(
      'user',
      'likedRadioStations',
      updatedList,
    );
  }
}

Future<void> removeRadioStationFromLiked(String radioStationId) async {
  if (userLikedRadioStations.value.contains(radioStationId)) {
    final updatedList = List<String>.from(userLikedRadioStations.value)
      ..remove(radioStationId);
    userLikedRadioStations.value = updatedList;
    unawaited(
      addOrUpdateData<List<String>>('user', 'likedRadioStations', updatedList),
    );
  }
}

bool isSongAlreadyOffline(songIdToCheck) {
  final songId = songIdToCheck?.toString();
  return songId != null && _cachedOfflineSongIds.contains(songId);
}

bool isPlaylistFullyOffline(List songs) {
  if (songs.isEmpty) return false;
  final offlineIds = userOfflineSongs.value
      .map((s) => (s is Map ? (s['ytid'] ?? s['id']) : null)?.toString())
      .whereType<String>()
      .toSet();
  return songs.every((s) {
    if (s is! Map) return false;
    final id = (s['ytid'] ?? s['id'])?.toString();
    return id != null && offlineIds.contains(id);
  });
}

Map<String, dynamic> getOfflineSongByYtid(String ytid) {
  try {
    final song = userOfflineSongs.value.firstWhere(
      (s) => (s['ytid'] ?? s['id'])?.toString() == ytid,
      orElse: () => <String, dynamic>{},
    );
    return Map<String, dynamic>.from(song);
  } catch (_) {
    return <String, dynamic>{};
  }
}

Future<List<String>> getSearchSuggestions(String query) async {
  return ExploreService.instance.getSearchSuggestions(query);
}

// Throws on network, HTTP and parsing failure instead of swallowing it, so
// callers that need to tell "confirmed no segments" apart from "failed to
// fetch" (e.g. the offline cache, which must not persist a false negative)
// can do so.
Future<List<Map<String, int>>> _fetchSkipSegments(String id) async {
  final res = await ProxyManager().getProxiedResponse(
    Uri(
      scheme: 'https',
      host: 'sponsor.ajay.app',
      path: '/api/skipSegments',
      queryParameters: {
        'videoID': id,
        'category': [
          'sponsor',
          'selfpromo',
          'interaction',
          'intro',
          'outro',
          'music_offtopic',
        ],
        'actionType': 'skip',
      },
    ),
  );
  // 404 is how the API answers "this video has no segments", so it is a real
  // empty result and safe to remember. Any other non-200 is a failure, and
  // throwing keeps it from being stored as a confirmed "no segments".
  if (res.statusCode == 404 || res.body == 'Not Found') return [];
  if (res.statusCode != 200) {
    throw HttpException('SponsorBlock responded ${res.statusCode} for $id');
  }

  final data = jsonDecode(res.body);
  final segments = data.map((obj) {
    return Map.castFrom<String, dynamic, String, int>({
      'start': obj['segment'].first.toInt(),
      'end': obj['segment'].last.toInt(),
    });
  }).toList();
  return List.castFrom<dynamic, Map<String, int>>(segments);
}

Future<List<Map<String, int>>> getSkipSegments(String id) async {
  try {
    return await _fetchSkipSegments(id)
        .timeout(const Duration(milliseconds: 1500));
  } catch (e, stackTrace) {
    logger.log('Error in getSkipSegments', error: e, stackTrace: stackTrace);
    return [];
  }
}

/// Song radios fetched this session, keyed by seed ytid. Autoplay asks for
/// the same seed's radio after every song, so this saves a request each time.
final Map<String, List<Map<String, dynamic>>> _radioCache = {};
final Map<String, Future<List<Map<String, dynamic>>>> _radioRequests = {};
const _maxCachedRadios = 20;

/// Songs of a similar genre and mood to [songYtId], in the order they should
/// play next (like a "song radio"). Uses YouTube Music's radio, and falls
/// back to YouTube's related videos when that is unavailable.
Future<List<Map<String, dynamic>>> getRadioSongs(String songYtId) {
  final cached = _radioCache[songYtId];
  if (cached != null) return Future.value(cached);
  return _radioRequests[songYtId] ??= _fetchRadioSongs(songYtId).whenComplete(
    () => _radioRequests.remove(songYtId),
  );
}

Future<List<Map<String, dynamic>>> _fetchRadioSongs(String songYtId) async {
  var songs = <Map<String, dynamic>>[];
  try {
    final tracks = await ytMusicClient.music
        .getRadio(songYtId)
        .timeout(const Duration(seconds: 10));
    songs = [
      for (final (index, track) in tracks.indexed)
        returnSongLayout(index, track, isCatalogTrack: true),
    ];
  } catch (e, stackTrace) {
    logger.log('Song radio failed for $songYtId', error: e, stackTrace: stackTrace);
  }

  if (songs.isEmpty) {
    try {
      final song = await ytClient.videos.get(songYtId);
      final related = await ytClient.videos.getRelatedVideos(song) ?? [];
      songs = [
        for (final (index, video) in related.indexed)
          if (!video.isLive) returnSongLayout(index, video),
      ];
    } catch (e, stackTrace) {
      logger.log(
        'Related songs failed for $songYtId',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  if (songs.isNotEmpty) {
    if (_radioCache.length >= _maxCachedRadios) {
      _radioCache.remove(_radioCache.keys.first);
    }
    _radioCache[songYtId] = songs;
  }
  return songs;
}

/// The first song from [songYtId]'s radio whose ytid is not in
/// [excludedYtIds].
Future<Map<String, dynamic>?> getSimilarSong(
  String songYtId, {
  Set<String> excludedYtIds = const {},
}) async {
  for (final candidate in await getRadioSongs(songYtId)) {
    if (!excludedYtIds.contains(candidate['ytid']?.toString())) {
      return Map<String, dynamic>.from(candidate);
    }
  }
  logger.log('No new similar songs found for $songYtId');
  return null;
}

/// In-memory cache of the audio stream picked for a song at the current
/// quality setting. The Hive cache only keeps the URL, so without this every
/// caller that needs the stream itself (bitrate, codec) would fetch the
/// manifest again right after playback already resolved it.
final Map<String, ({AudioOnlyStreamInfo stream, DateTime resolvedAt})>
_selectedAudioStreams = {};

const _maxSelectedAudioStreams = 50;

String _selectedAudioStreamKey(String songId, String quality) =>
    '${songId}_$quality';

/// Returns the stream resolved earlier for a song, unless it is old enough
/// that its URL may have expired.
AudioOnlyStreamInfo? _getSelectedAudioStream(String key) {
  final entry = _selectedAudioStreams[key];
  if (entry == null) return null;

  if (DateTime.now().difference(entry.resolvedAt) > _cacheValidationDuration) {
    _selectedAudioStreams.remove(key);
    return null;
  }

  return entry.stream;
}

void _cacheSelectedAudioStream(String key, AudioOnlyStreamInfo stream) {
  if (_selectedAudioStreams.length >= _maxSelectedAudioStreams) {
    _selectedAudioStreams.remove(_selectedAudioStreams.keys.first);
  }

  _selectedAudioStreams[key] = (stream: stream, resolvedAt: DateTime.now());
}

final Map<String, ({String url, DateTime expiry})> _memoryStreamUrlCache = {};
final _inFlightPlaybackUrls = <String, Future<String?>>{};

/// Drops both cached forms of a song's stream, so the next request resolves
/// it again. Used when a cached URL turns out to be dead.
Future<void> invalidateSongStreamCache(String songId) async {
  final quality = audioQualitySetting.value;
  final cacheKey = 'song_${songId}_${quality}_url';
  // Finish a concurrent validation before clearing its result for the retry.
  try {
    await _inFlightPlaybackUrls[cacheKey];
  } catch (error) {
    logger.log(
      'Concurrent stream lookup failed during invalidation',
      error: error,
    );
  }
  _memoryStreamUrlCache.remove(cacheKey);
  _selectedAudioStreams.remove(_selectedAudioStreamKey(songId, quality));
  await deleteData('cache', cacheKey);
}

/// Fetches the best available audio stream for a song.
Future<AudioOnlyStreamInfo?> fetchBestAudioStream(
  String? songId, {
  String? quality,
}) async {
  try {
    if (songId == null || songId.isEmpty) {
      logger.log('fetchBestAudioStream: songId is null or empty');
      return null;
    }

    final requestedQuality = quality ?? audioQualitySetting.value;
    final key = _selectedAudioStreamKey(songId, requestedQuality);
    final cachedStream = _getSelectedAudioStream(key);
    if (cachedStream != null) return cachedStream;

    final manifest = await _fetchStreamManifest(songId, requestedQuality);
    final audioStream = manifest?.audioOnly;
    if (audioStream == null || audioStream.isEmpty) {
      logger.log('fetchBestAudioStream: no audio streams for $songId');
      return null;
    }

    final selectedStream = selectAudioOnlyStreamForQuality(
      audioStream,
      quality: requestedQuality,
    );
    if (selectedStream == null) {
      logger.log(
        'fetchBestAudioStream: no compatible audio streams for $songId',
      );
      return null;
    }

    _cacheSelectedAudioStream(key, selectedStream);
    return selectedStream;
  } on TimeoutException catch (_) {
    logger.log('fetchBestAudioStream request timed out for $songId');
    return null;
  } catch (e, stackTrace) {
    logger.log(
      'Error while fetching best audio stream',
      error: e,
      stackTrace: stackTrace,
    );
    return null;
  }
}

/// Resolves a playable stream URL for a song (cached when possible).
Future<String?> fetchSongStreamUrl(String songId, bool isLive) async {
  try {
    if (songId.isEmpty) {
      logger.log('fetchSongStreamUrl: songId is empty');
      return null;
    }
    if (isLive) {
      final streamInfo = await ytClient.videos.streamsClient
          .getHttpLiveStreamUrl(VideoId(songId));
      return streamInfo;
    }

    final quality = audioQualitySetting.value;
    final cacheKey = 'song_${songId}_${quality}_url';
    final mem = _memoryStreamUrlCache[cacheKey];
    if (mem != null && DateTime.now().isBefore(mem.expiry)) {
      return mem.url;
    }

    // A tap can arrive while the next track is already being preloaded.
    final pending = _inFlightPlaybackUrls[cacheKey];
    if (pending != null) return await pending;
    final lookup = _resolveSongStreamUrl(songId, cacheKey, quality);
    _inFlightPlaybackUrls[cacheKey] = lookup;
    try {
      return await lookup;
    } finally {
      unawaited(_inFlightPlaybackUrls.remove(cacheKey));
    }
  } on TimeoutException catch (_) {
    logger.log('fetchSongStreamUrl request timed out for $songId');
    return null;
  } catch (e, stackTrace) {
    logger.log(
      'Error in fetchSongStreamUrl for $songId:',
      error: e,
      stackTrace: stackTrace,
    );
    return null;
  }
}

Future<String?> _resolveSongStreamUrl(
  String songId,
  String cacheKey,
  String quality,
) async {
  const cacheDuration = Duration(hours: 3);
  final cachedUrl = await _getCachedSongUrl(songId, cacheKey, cacheDuration);
  final url =
      cachedUrl ??
      (await fetchBestAudioStream(songId, quality: quality))?.url.toString();
  if (url == null) {
    logger.log('fetchSongStreamUrl: no audio streams for $songId');
    return null;
  }

  if (_memoryStreamUrlCache.length > 200) {
    _memoryStreamUrlCache.remove(_memoryStreamUrlCache.keys.first);
  }
  _memoryStreamUrlCache[cacheKey] = (
    url: url,
    expiry: DateTime.now().add(const Duration(minutes: 90)),
  );
  if (cachedUrl == null) {
    unawaited(addOrUpdateData<String>('cache', cacheKey, url));
  }
  return url;
}

Future<Map<String, dynamic>> getSongDetails(
  int songIndex,
  String songId,
) async {
  try {
    final song = await ytClient.videos.get(songId);
    return returnSongLayout(songIndex, song);
  } catch (e, stackTrace) {
    logger.log(
      'Error while getting song details',
      error: e,
      stackTrace: stackTrace,
    );
    rethrow;
  }
}

int _lyricsRequestCounter = 0;

String _customLyricsKey(String? artist, String title, String? album) =>
    'lyrics_custom_${sha256.convert(utf8.encode('${artist ?? ''}|$title|${album ?? ''}'))}';

Future<void> saveCustomSongLyrics(
  Lyrics result,
  String? artist,
  String title, {
  String? album,
}) => addOrUpdateData(
  'user',
  _customLyricsKey(artist, title, album),
  result.toJson(),
);

/// Plain-text version of [result] as shown for unsynced lyrics.
String formatPlainLyrics(Lyrics result) {
  return '${result.text}\n\n© ${result.source}'
      .replaceAll(RegExp(r'\n{4}'), '\n\n')
      .replaceAll(RegExp(r'\n{2}'), '\n');
}

/// Fetches lyrics for a song, keeping timestamps when the provider has them.
Future<Lyrics?> getSongLyricsResult(
  String? artist,
  String title, {
  Duration? duration,
  String? album,
  String? videoId,
  bool forceRefresh = false,
}) async {
  final metadataKey =
      '${artist ?? ''}|$title|${album ?? ''}|${duration?.inSeconds ?? 0}';
  final key = videoId == null || videoId.isEmpty
      ? metadataKey
      : '$metadataKey|$videoId';
  final cacheKey = 'lyrics_v2_${sha256.convert(utf8.encode(key))}';
  lastFetchedLyrics = key;
  lyrics.value = null;
  final requestId = ++_lyricsRequestCounter;
  Lyrics? result;
  try {
    result = Lyrics.fromJson(
      await getData('user', _customLyricsKey(artist, title, album)),
    );
  } catch (e, st) {
    logger.log('Could not read custom lyrics', error: e, stackTrace: st);
  }
  if (result == null && (!forceRefresh || offlineMode.value)) {
    try {
      result = Lyrics.fromJson(
        await getData(
          'cache',
          cacheKey,
          cachingDuration: Duration(days: offlineMode.value ? 365 : 7),
        ),
      );
      // Keep previously downloaded lyrics usable without a network connection
      // after adding video-specific lookup keys.
      if (result == null && offlineMode.value && key != metadataKey) {
        result = Lyrics.fromJson(
          await getData(
            'cache',
            'lyrics_v2_${sha256.convert(utf8.encode(metadataKey))}',
            cachingDuration: const Duration(days: 365),
          ),
        );
      }
    } catch (e, st) {
      logger.log('Could not read saved lyrics', error: e, stackTrace: st);
    }
  }
  if (result == null && !offlineMode.value) {
    result = await LyricsManager().fetchLyricsResult(
      TrackInfo(
        title: title,
        artist: artist ?? '',
        album: album,
        duration: duration,
        videoId: videoId,
      ),
      forceRefresh: forceRefresh,
    );
    if (result != null) {
      try {
        await addOrUpdateData('cache', cacheKey, result.toJson());
      } catch (e, st) {
        logger.log('Could not save lyrics', error: e, stackTrace: st);
      }
    }
  }

  // Ignore the response if the user already moved on to another song.
  if (requestId == _lyricsRequestCounter) {
    lyrics.value = result == null ? null : formatPlainLyrics(result);
  }
  return result;
}

final _activeSongDownloads = <String, Future<bool>>{};

Future<bool> makeSongOffline(dynamic song) {
  final ytid = song is Map ? (song['ytid'] ?? song['id'])?.toString() : null;
  if (ytid == null || ytid.isEmpty) {
    logger.log('makeSongOffline: missing song ID');
    return Future.value(false);
  }
  // The playlist and single-track controls write to the same audio file.
  return _activeSongDownloads.putIfAbsent(
    ytid,
    () => _downloadSongOffline(song as Map, ytid).whenComplete(() {
      _activeSongDownloads.remove(ytid);
    }),
  );
}

Future<bool> _downloadSongOffline(Map song, String ytid) async {
  try {
    if (isSongAlreadyOffline(ytid)) {
      final existingPath = FilePaths.getAudioPath(ytid);
      if (await File(existingPath).exists()) {
        unawaited(cacheSponsorBlockSegments(ytid));
        return true;
      }
    }

    final offlineSong = Map<String, dynamic>.from(song)..['ytid'] = ytid;

    final audioPath = FilePaths.getAudioPath(ytid);
    final audioFile = File(audioPath);
    final artworkPath = FilePaths.getArtworkPath(ytid);

    await audioFile.parent.create(recursive: true);

    int? audioBitrateKbps;
    String? audioCodec;
    IOSink? fileStream;
    try {
      final audioManifest = await fetchBestAudioStream(ytid);
      if (audioManifest == null) {
        logger.log('makeSongOffline: audioManifest is null for $ytid');
        return false;
      }
      audioBitrateKbps = audioManifest.bitrate.kiloBitsPerSecond.round();
      audioCodec = audioManifest.audioCodec;

      final stream = ytClient.videos.streamsClient.get(audioManifest);
      fileStream = audioFile.openWrite();
      await stream.pipe(fileStream);
      await fileStream.flush();
      await fileStream.close();
      fileStream = null;
    } catch (e, stackTrace) {
      logger.log(
        'Error downloading audio file',
        error: e,
        stackTrace: stackTrace,
      );
      try {
        await fileStream?.close();
      } catch (_) {}
      if (await audioFile.exists()) {
        await audioFile.delete();
      }
      return false;
    }

    try {
      if (offlineSong['highResImage'] != null &&
          offlineSong['highResImage'].toString().isNotEmpty) {
        final _artworkFile = await _downloadAndSaveArtworkFile(
          offlineSong['highResImage'],
          artworkPath,
        );

        if (_artworkFile != null && await _artworkFile.exists()) {
          offlineSong['artworkPath'] = artworkPath;
        } else {
          logger.log(
            'Artwork download failed or file does not exist for $ytid',
          );
          offlineSong['artworkPath'] = null;
        }
      }
    } catch (e, stackTrace) {
      logger.log('Error downloading artwork', error: e, stackTrace: stackTrace);
      offlineSong['artworkPath'] = null;
    }

    offlineSong['audioPath'] = audioFile.path;
    offlineSong['audioBitrateKbps'] = audioBitrateKbps;
    offlineSong['audioCodec'] = audioCodec;
    offlineSong['dateAdded'] = DateTime.now().millisecondsSinceEpoch;

    try {
      final existingIndex = userOfflineSongs.value.indexWhere(
        (s) => s['ytid'] == ytid,
      );

      final updatedOfflineSongs = List.from(userOfflineSongs.value);
      if (existingIndex != -1) {
        updatedOfflineSongs[existingIndex] = offlineSong;
      } else {
        updatedOfflineSongs.add(offlineSong);
      }
      userOfflineSongs.value = updatedOfflineSongs;

      unawaited(
        addOrUpdateData<List>(
          'userNoBackup',
          'offlineSongs',
          userOfflineSongs.value,
        ),
      );

      unawaited(cacheSponsorBlockSegments(ytid));
    } catch (e, st) {
      logger.log(
        'Error updating global offline songs list',
        error: e,
        stackTrace: st,
      );
    }

    return true;
  } catch (e, stackTrace) {
    logger.log('Error making song offline', error: e, stackTrace: stackTrace);
    return false;
  }
}

Future<void> _deleteFileIfExists(File file, String errorDescription) async {
  try {
    if (await file.exists()) {
      await file.delete(recursive: true);
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error deleting $errorDescription',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

Future<bool> removeSongFromOffline(dynamic songId) async {
  try {
    final audioPath = FilePaths.getAudioPath(songId);
    final artworkPath = FilePaths.getArtworkPath(songId);

    await Future.wait([
      _deleteFileIfExists(File(audioPath), 'audio file'),
      _deleteFileIfExists(File(artworkPath), 'artwork file'),
    ]);

    try {
      userOfflineSongs.value = List.from(userOfflineSongs.value)
        ..removeWhere((song) => song['ytid'] == songId);
      unawaited(
        addOrUpdateData<List>(
          'userNoBackup',
          'offlineSongs',
          userOfflineSongs.value,
        ),
      );
    } catch (e, st) {
      logger.log(
        'Error updating offline songs registry after removal',
        error: e,
        stackTrace: st,
      );
    }

    return true;
  } catch (e, stackTrace) {
    logger.log(
      'Error removing song from offline storage',
      error: e,
      stackTrace: stackTrace,
    );
    return false;
  }
}

const _sponsorCallSpacing = Duration(seconds: 1);
Future<void> _sponsorSerialChain = Future.value();

/// Runs SponsorBlock lookups one at a time, spaced out, so that a playlist
/// download finishing several songs at once does not fire them all together.
Future<T> _sponsorSerialCall<T>(Future<T> Function() action) {
  final result = _sponsorSerialChain.then((_) => action());
  _sponsorSerialChain = result
      .then((_) {}, onError: (_) {})
      .then((_) => Future<void>.delayed(_sponsorCallSpacing));
  return result;
}

/// Stores the SponsorBlock segments of a downloaded song next to the download
/// itself, so they last exactly as long as it does: they are not backed up,
/// they never expire, and removing the song removes them.
///
/// Looked up once per song: a stored result — including a confirmed empty one —
/// is never fetched again.
Future<void> cacheSponsorBlockSegments(String ytid) async {
  try {
    if (getOfflineSongByYtid(ytid)['sponsorSegments'] != null) return;

    // Two attempts, spaced out by the queue above; a failure stores nothing so
    // it is not mistaken for a confirmed "no segments", and is looked up again
    // the next time the song plays.
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final segments = await _sponsorSerialCall(
          () => _fetchSkipSegments(ytid),
        );
        await _storeSponsorBlockSegments(ytid, segments);
        return;
      } catch (_) {
        continue;
      }
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error caching sponsor block for $ytid',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

Future<void> _storeSponsorBlockSegments(
  String ytid,
  List<Map<String, int>> segments,
) async {
  final index = userOfflineSongs.value.indexWhere((s) => s['ytid'] == ytid);
  // The song was removed while the lookup was in flight.
  if (index == -1) return;

  final updatedOfflineSongs = List.from(userOfflineSongs.value);
  updatedOfflineSongs[index] = {
    ...Map<String, dynamic>.from(updatedOfflineSongs[index] as Map),
    'sponsorSegments': segments,
  };
  userOfflineSongs.value = updatedOfflineSongs;
  await addOrUpdateData<List>(
    'userNoBackup',
    'offlineSongs',
    userOfflineSongs.value,
  );
}

/// The stored segments of a downloaded song, or null when it has none stored
/// yet. An empty list means the song was looked up and has no segments.
List<Map<String, int>>? getCachedSponsorBlockSegments(String ytid) {
  final stored = getOfflineSongByYtid(ytid)['sponsorSegments'];
  if (stored is! List) return null;
  return [for (final segment in stored) Map<String, int>.from(segment as Map)];
}

Future<File?> _downloadAndSaveArtworkFile(String url, String filePath) async {
  try {
    final response = await ProxyManager().getProxiedResponse(Uri.parse(url));

    if (response.statusCode == 200) {
      final file = File(filePath);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(response.bodyBytes);

      // Validate that the file was actually written
      if (await file.exists() && await file.length() > 0) {
        return file;
      } else {
        logger.log('Artwork file was not written properly: $filePath');
        return null;
      }
    } else {
      logger.log(
        'Failed to download file. Status code: ${response.statusCode}',
      );
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error downloading and saving file',
      error: e,
      stackTrace: stackTrace,
    );
  }

  return null;
}

const recentlyPlayedSongsLimit = 100;

/// Updates the recently played list and listening count for [songId].
///
/// When [songFallback] is provided, its metadata is used to seed the history
/// entry if the song has never been played before. This avoids a network
/// request when registering offline songs whose metadata is already available
/// locally (e.g. from [userOfflineSongs]).
Future<void> updateRecentlyPlayed(dynamic songId, {Map? songFallback}) async {
  try {
    final now = DateTime.now();

    if (userRecentlyPlayed.value.isNotEmpty &&
        userRecentlyPlayed.value[0]['ytid'] == songId) {
      final updatedList = List.from(userRecentlyPlayed.value);
      final existing = Map.from(updatedList[0] as Map);
      existing['listeningCount'] = (existing['listeningCount'] ?? 0) + 1;
      existing['lastPlayed'] = now;
      updatedList[0] = existing;
      userRecentlyPlayed.value = updatedList;
      unawaited(
        addOrUpdateData<List>(
          'user',
          'recentlyPlayedSongs',
          userRecentlyPlayed.value,
        ),
      );
      return;
    }

    final existingIndex = userRecentlyPlayed.value.indexWhere(
      (song) => song['ytid'] == songId,
    );

    final updatedList = List.from(userRecentlyPlayed.value);

    if (existingIndex == -1 && updatedList.length >= recentlyPlayedSongsLimit) {
      updatedList.removeLast();
    }

    if (existingIndex != -1) {
      final song = Map.from(updatedList.removeAt(existingIndex) as Map);
      song['listeningCount'] = (song['listeningCount'] ?? 0) + 1;
      song['lastPlayed'] = now;
      updatedList.insert(0, song);
    } else {
      final dynamic fetchedSongDetails = songFallback != null
          ? Map<String, dynamic>.from(songFallback)
          : await getSongDetails(0, songId);

      if (fetchedSongDetails is! Map) {
        logger.log('Failed to update recently played: invalid song details');
        return;
      }

      final newSongDetails = Map<String, dynamic>.from(fetchedSongDetails);
      newSongDetails['ytid'] ??= songId;
      newSongDetails['listeningCount'] = 1;
      newSongDetails['lastPlayed'] = now;
      updatedList.insert(0, newSongDetails);
    }

    userRecentlyPlayed.value = updatedList;
    unawaited(
      addOrUpdateData<List>(
        'user',
        'recentlyPlayedSongs',
        userRecentlyPlayed.value,
      ),
    );
  } catch (e, stackTrace) {
    logger.log(
      'Error updating recently played',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

Future<void> removeFromRecentlyPlayed(dynamic songId) async {
  if (userRecentlyPlayed.value.any((song) => song['ytid'] == songId)) {
    userRecentlyPlayed.value = List.from(userRecentlyPlayed.value)
      ..removeWhere((song) => song['ytid'] == songId);
    unawaited(
      addOrUpdateData<List>(
        'user',
        'recentlyPlayedSongs',
        userRecentlyPlayed.value,
      ),
    );
  }
}
