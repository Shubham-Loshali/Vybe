import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart';
import 'package:rxdart/rxdart.dart';
import 'package:vybe/constants/clients.dart';
import 'package:vybe/main.dart';
import 'package:vybe/models/position_data.dart';
import 'package:vybe/services/audio_service_android_auto.dart';
import 'package:vybe/services/common_services.dart';
import 'package:vybe/services/data_manager.dart';
import 'package:vybe/services/home_playback_history.dart';
import 'package:vybe/services/io_service.dart';
import 'package:vybe/services/listening_stats_service.dart';
import 'package:vybe/services/playback_recovery.dart';
import 'package:vybe/services/settings_manager.dart';
import 'package:vybe/services/update_manager.dart';
import 'package:vybe/utilities/map_utils.dart';
import 'package:vybe/utilities/media_duration.dart';
import 'package:vybe/utilities/mediaitem.dart';
import 'package:vybe/utilities/platform_utils.dart';
import 'package:vybe/utilities/queue_entry_utils.dart';

/// Receives a guest's playback action so it can be sent to the session host
/// instead of being applied locally.
typedef RemoteCommandSink = void Function(
  String type, {
  Duration? position,
  Map? song,
});

class VybeAudioHandler extends BaseAudioHandler implements AndroidAutoHost {
  VybeAudioHandler({
    this.resolveStream = fetchSongStreamUrl,
    this.findSimilarSong = getSimilarSong,
    this.findRadioSongs = getRadioSongs,
  }) {
    // Two identical players: only one is "active" at a time and every
    // existing code path goes through [audioPlayer], which returns it. The
    // other one stays idle and is used only to pre-load the next song for a
    // crossfade. With crossfade off it is never loaded, so it costs nothing.
    _primaryPlayer = _createPlayer();
    _secondaryPlayer = _createPlayer();
    _activePlayer = BehaviorSubject<AudioPlayer>.seeded(_primaryPlayer);

    _androidAutoBrowser = AndroidAutoBrowser(this);
    _setupEventSubscriptions();
    if (isAndroidPlatform) {
      _androidAutoBrowser.setupMediaBrowserSubscriptions();
    }
    _updatePlaybackState();

    if (isAndroidPlatform) {
      for (final player in _allPlayers) {
        player.setAndroidAudioAttributes(
          const AndroidAudioAttributes(
            contentType: AndroidAudioContentType.music,
            usage: AndroidAudioUsage.media,
          ),
        );
      }
    }

    crossfadeSeconds.addListener(_onCrossfadeSettingChanged);

    _initialize();
  }

  final Future<String?> Function(String, bool) resolveStream;

  final Future<Map<String, dynamic>?> Function(
    String, {
    Set<String> excludedYtIds,
  })
  findSimilarSong;

  /// The full list of songs similar to a seed, used for the suggestions shown
  /// under the queue.
  final Future<List<Map<String, dynamic>>> Function(String) findRadioSongs;

  Future<Map?>? _autoplayCandidate;
  int? _autoplayCandidateTransition;

  AudioPlayer _createPlayer() {
    final androidEqualizer = Platform.isAndroid ? AndroidEqualizer() : null;
    final player = AudioPlayer(
      // Android can send request headers in Media3 directly. Avoid routing
      // every audio byte through a Dart loopback server while backgrounded.
      useProxyForRequestHeaders: !isAndroidPlatform,
      handleInterruptions: isMobilePlatform,
      handleAudioSessionActivation: isMobilePlatform,
      audioPipeline: androidEqualizer == null
          ? null
          : AudioPipeline(androidAudioEffects: [androidEqualizer]),
      audioLoadConfiguration: const AudioLoadConfiguration(
        androidLoadControl: AndroidLoadControl(
          minBufferDuration: Duration(seconds: 15),
          maxBufferDuration: Duration(seconds: 60),
          bufferForPlaybackDuration: Duration(milliseconds: 250),
          bufferForPlaybackAfterRebufferDuration: Duration(seconds: 2),
          prioritizeTimeOverSizeThresholds: true,
        ),
      ),
    );
    if (androidEqualizer != null) {
      _equalizers[player] = androidEqualizer;
    }
    return player;
  }

  // Player and service collaborators.
  final Map<AudioPlayer, AndroidEqualizer> _equalizers = {};
  final Set<AndroidEqualizer> _configuredEqualizers = {};
  late final AudioPlayer _primaryPlayer;
  late final AudioPlayer _secondaryPlayer;
  late final BehaviorSubject<AudioPlayer> _activePlayer;
  late final AndroidAutoBrowser _androidAutoBrowser;

  /// The player currently producing the audible, tracked song.
  AudioPlayer get audioPlayer => _activePlayer.value;
  AudioPlayer get _standbyPlayer => identical(audioPlayer, _primaryPlayer)
      ? _secondaryPlayer
      : _primaryPlayer;
  List<AudioPlayer> get _allPlayers => [_primaryPlayer, _secondaryPlayer];
  AndroidEqualizer? get _androidEqualizer => _equalizers[audioPlayer];
  bool get _equalizerInitialized {
    final equalizer = _androidEqualizer;
    return equalizer != null && _configuredEqualizers.contains(equalizer);
  }

  /// Follows whichever player is active, re-subscribing after a crossfade.
  Stream<T> _fromActive<T>(Stream<T> Function(AudioPlayer player) select) =>
      _activePlayer.switchMap(select);

  // User-chosen volume. Kept separately from the players' own volume because
  // a crossfade ramps the players' volume up and down underneath it.
  final BehaviorSubject<double> _userVolume = BehaviorSubject<double>.seeded(1);

  // Crossfade state.
  static const Duration _crossfadeLeadTime = Duration(seconds: 15);
  static const Duration _crossfadeMinFade = Duration(seconds: 1);
  static const Duration _crossfadeMinPrepWindow = Duration(seconds: 3);
  static const Duration _crossfadeTick = Duration(milliseconds: 50);
  static const Duration _crossfadeLoadTimeout = Duration(seconds: 20);
  int _crossfadeToken = 0;
  String? _crossfadePrepKey;
  _PreparedCrossfade? _preparedCrossfade;
  Timer? _crossfadeRampTimer;
  AudioPlayer? _fadingOutPlayer;
  final Map<AudioPlayer, Stream<Duration>> _lyricsPositionStreams = {};

  // Listen Together hooks. All of them are inert unless a session is active.
  bool _syncSessionActive = false;
  RemoteCommandSink? _remoteCommandSink;
  void Function()? _onRemoteFollowerStopped;
  final StreamController<String> _syncEventsController =
      StreamController<String>.broadcast();

  /// Host-side playback events ('play', 'pause', 'seek', 'song').
  Stream<String> get syncEvents => _syncEventsController.stream;
  bool get isSyncSessionActive => _syncSessionActive;

  /// True for a Listen Together guest: user actions go to the host.
  bool get isFollowingRemote => _remoteCommandSink != null;

  /// Whether the current queue song is loaded in the player (not loading,
  /// not failed), so its position can be trusted.
  bool get isCurrentSongLoaded =>
      _currentLoadingIndex < 0 &&
      audioPlayer.processingState != ProcessingState.idle &&
      _playerSourceMatchesCurrentSong();

  Future<bool>? _equalizerInitFuture;
  AndroidEqualizer? _equalizerInitTarget;
  DateTime _equalizerRetryNotBefore = DateTime.fromMillisecondsSinceEpoch(0);

  // Queue contents and active positions.
  final List<Map> _queueList = [];
  final List<Map> _originalQueueList = [];
  final Map<String, Map> _originalQueueEntriesById = {};
  final List<Map> _historyList = [];
  final BehaviorSubject<List<Map>> _queueMapStream =
      BehaviorSubject<List<Map>>.seeded([]);
  final QueueEntryIdManager _queueEntryIds = QueueEntryIdManager();
  int _currentQueueIndex = 0;
  int _currentLoadingIndex = -1;
  int _currentLoadingTransitionId = -1;

  // Playback transition and state-update coordination.
  bool _isUpdatingState = false;
  bool _pendingPlaybackStateUpdate = false;
  bool _pendingForcedPlaybackStateUpdate = false;
  bool _mediaSessionStopped = false;
  static const _positionKey = 'lastPlaybackPosition';
  Duration? _lastSavedPosition;
  String? _restoredEntryId;
  Duration? _restoredPosition;
  int _songTransitionCounter = 0;
  Future<void>? _pausingForTrackChange;
  bool _queuePlayWhenReady = true;
  bool _completionEventPending = false;
  bool _completionHandlerLoadStarted = false;
  String? _lastError;
  int _consecutiveErrors = 0;
  final _recovery = PlaybackRecovery();
  int? _recoveringRevision;
  Timer? _bufferWatch;

  // Timers and sleep-timer state.
  Timer? _sleepTimer;
  Timer? _debounceTimer;
  bool sleepTimerExpired = false;
  bool sleepTimerEndOfSong = false;

  // Background stream preload state.
  int _activePreloadCount = 0;
  final Set<String> _preloadingYtIds = <String>{};
  final Set<String> _preloadedYtIds = <String>{};

  // Playback, history, and timing limits.
  static const int _maxConsecutiveErrors = 3;
  static const int _maxHistorySize = 50;
  static const int _queueLookahead = 3;
  static const int _maxConcurrentPreloads = 2;
  static const Duration _errorRetryDelay = Duration(seconds: 2);
  static const Duration _songTransitionTimeout = Duration(seconds: 30);
  static const Duration _debounceInterval = Duration(milliseconds: 150);
  static const Duration _positionDataThreshold = Duration(milliseconds: 250);
  static const Duration _playbackStateHeartbeat = Duration(seconds: 1);

  // Derived player streams.
  late final Stream<PositionData> _positionDataStream =
      Rx.combineLatest3<Duration, Duration, Duration?, PositionData>(
        _fromActive((player) => player.positionStream),
        _fromActive((player) => player.bufferedPositionStream),
        _fromActive((player) => player.durationStream),
        (position, bufferedPosition, duration) =>
            PositionData(position, bufferedPosition, duration ?? Duration.zero),
      ).distinct((prev, curr) {
        return (prev.position - curr.position).abs() < _positionDataThreshold &&
            prev.duration == curr.duration &&
            (prev.bufferedPosition - curr.bufferedPosition).abs() <
                _positionDataThreshold;
      }).asBroadcastStream();

  Stream<PositionData> get positionDataStream => _positionDataStream;

  // One position stream per player, created once: just_audio keeps each
  // created stream alive for the player's lifetime, so never create more.
  Stream<Duration> _lyricsPositionStreamFor(AudioPlayer player) =>
      _lyricsPositionStreams.putIfAbsent(
        player,
        () => player.createPositionStream(
          minPeriod: const Duration(milliseconds: 85),
          maxPeriod: const Duration(milliseconds: 85),
        ),
      );

  late final Stream<Duration> lyricsPositionStream = _fromActive(
    _lyricsPositionStreamFor,
  );

  Stream<double> get volumeStream => _userVolume.stream;
  double get volume => _userVolume.value;

  /// Current snapshot, for listeners that subscribe while paused and would
  /// otherwise see nothing until the next position event.
  PositionData get currentPositionData => PositionData(
    audioPlayer.position,
    audioPlayer.bufferedPosition,
    audioPlayer.duration ?? Duration.zero,
  );

  late final Stream<PlaybackState> _playbackStateStream = playbackState
      .distinct((prev, curr) {
        final prevPositionBucket =
            prev.updatePosition.inMilliseconds ~/
            _positionDataThreshold.inMilliseconds;
        final currPositionBucket =
            curr.updatePosition.inMilliseconds ~/
            _positionDataThreshold.inMilliseconds;
        return prev.playing == curr.playing &&
            prev.processingState == curr.processingState &&
            prev.queueIndex == curr.queueIndex &&
            prev.speed == curr.speed &&
            prevPositionBucket == currPositionBucket;
      })
      .asBroadcastStream();

  Stream<PlaybackState> get playbackStateStream => _playbackStateStream;
  Stream<List<Map>> get queueAsMapStream => _queueMapStream.stream;
  int get currentQueueIndex => _currentQueueIndex;
  bool get _hasCurrentQueueIndex =>
      _currentQueueIndex >= 0 && _currentQueueIndex < _queueList.length;

  Map? get currentSong =>
      _hasCurrentQueueIndex ? _queueList[_currentQueueIndex] : null;

  bool get hasNext =>
      _hasCurrentQueueIndex && _currentQueueIndex < _queueList.length - 1;

  bool get shouldContinuePlayback {
    if (_mediaSessionStopped) return false;
    if (_currentLoadingIndex >= 0) return _queuePlayWhenReady;
    if (!audioPlayer.playing) return false;
    return _completionEventPending ||
        (audioPlayer.processingState != ProcessingState.idle &&
            audioPlayer.processingState != ProcessingState.completed);
  }

  bool get hasPrevious => _currentQueueIndex > 0 || _historyList.isNotEmpty;

  bool get canSkipToNext =>
      _hasCurrentQueueIndex &&
      (hasNext ||
          repeatNotifier.value == AudioServiceRepeatMode.all ||
          _canSuggestNext);

  /// Whether a song ending by itself may continue with a similar song. This
  /// is what the Autoplay setting controls.
  bool get _canUseAutoplay =>
      playNextSongAutomatically.value &&
      !sleepTimerExpired &&
      repeatNotifier.value == AudioServiceRepeatMode.none &&
      isCurrentSongLoaded &&
      _canSuggestNext;

  /// Whether pressing Next at the end of the queue can play a similar song.
  /// Like Spotify, this works whatever the Autoplay setting says, and also
  /// while the current song is still loading.
  bool get _canSuggestNext =>
      !offlineMode.value &&
      !isFollowingRemote &&
      currentSong?['isLive'] != true &&
      (currentSong?['ytid']?.toString().isNotEmpty ?? false);

  List<MediaControl> _controls(bool playing) {
    final hasMultipleTracks = _queueList.length > 1;

    return [
      if (hasMultipleTracks || hasPrevious)
        MediaControl.skipToPrevious
      else
        MediaControl.rewind,
      if (playing) MediaControl.pause else MediaControl.play,
      MediaControl.stop,
      // With autoplay a single searched song can still skip to a similar one.
      if (hasMultipleTracks || canSkipToNext)
        MediaControl.skipToNext
      else
        MediaControl.fastForward,
    ];
  }

  final _processingStateMap = {
    ProcessingState.idle: AudioProcessingState.idle,
    ProcessingState.loading: AudioProcessingState.loading,
    ProcessingState.buffering: AudioProcessingState.buffering,
    ProcessingState.ready: AudioProcessingState.ready,
    ProcessingState.completed: AudioProcessingState.completed,
  };

  void _logStreamError(String message, Object error, StackTrace stackTrace) {
    logger.log(message, error: error, stackTrace: stackTrace);
  }

  void _setupEventSubscriptions() {
    _fromActive((player) => player.playbackEventStream)
        .doOnData(_observeSourceError)
        .throttleTime(const Duration(milliseconds: 100))
        .listen(
          (event) {
            _updatePlaybackState();
          },
          onError: (error, stackTrace) {
            _logStreamError('Playback event stream error', error, stackTrace);
          },
        );

    _fromActive((player) => player.processingStateStream).distinct().listen(
      _handleProcessingStateChange,
      onError: (error, stackTrace) {
        _logStreamError('Processing state stream error', error, stackTrace);
      },
    );

    _fromActive((player) => player.durationStream).listen(
      (duration) {
        if (_currentLoadingIndex < 0 &&
            _currentQueueIndex >= 0 &&
            _currentQueueIndex < _queueList.length &&
            duration != null &&
            _playerSourceMatchesCurrentSong()) {
          _updateCurrentMediaItemWithDuration(
            duration,
            preserveLongerKnown: _currentPlayerSourceIsClipped(),
          );
        }
      },
      onError: (error, stackTrace) {
        _logStreamError('Duration stream error', error, stackTrace);
      },
    );

    _fromActive((player) => player.playerStateStream).distinct().listen(
      (state) {
        _watchBuffering(state);
        listeningStatsService.handlePlayerStateForListeningStats(
          state,
          currentSong: currentSong,
        );
        if (_currentLoadingIndex < 0 &&
            state.processingState == ProcessingState.idle &&
            !state.playing &&
            _lastError != null) {
          Future.microtask(_handlePlaybackError);
        }
        _debouncedStateUpdate();
      },
      onError: (error, stackTrace) {
        _logStreamError('Player state stream error', error, stackTrace);
      },
    );

    Rx.combineLatest2(
          _fromActive((player) => player.currentIndexStream).distinct(),
          _fromActive((player) => player.sequenceStateStream).distinct(),
          (index, sequence) => {'index': index, 'sequence': sequence},
        )
        .throttleTime(const Duration(milliseconds: 100))
        .listen(
          (_) => _debouncedStateUpdate(),
          onError: (error, stackTrace) {
            _logStreamError('Current index stream error', error, stackTrace);
          },
        );

    // Share the existing position subscription with the recovery checkpoint.
    _fromActive((player) => player.positionStream)
        .throttleTime(const Duration(milliseconds: 250))
        .listen(
          (position) {
            final song = currentSong;
            if (song != null &&
                _currentLoadingIndex < 0 &&
                audioPlayer.playing &&
                audioPlayer.processingState == ProcessingState.ready) {
              _recovery.remember(song, position);
            }
            _onCrossfadePositionTick(position);
            if (audioPlayer.playing &&
                (position - (_lastSavedPosition ?? Duration.zero)).abs() >=
                    const Duration(seconds: 15)) {
              _lastSavedPosition = position;
              unawaited(savePlaybackPosition());
            }
          },
          onError: (error, stackTrace) {
            _logStreamError('Crossfade position error', error, stackTrace);
          },
        );

    // Safety net: a player that is neither active nor fading out must never
    // be audible (e.g. an audio-focus "resume" reaching a stopped player).
    for (final player in _allPlayers) {
      player.playingStream.listen(
        (playing) {
          if (playing &&
              !identical(player, audioPlayer) &&
              !identical(player, _fadingOutPlayer)) {
            logger.log('Stopping inactive player that started unexpectedly');
            _stopQuietly(player);
          }
        },
        onError: (error, stackTrace) {
          _logStreamError('Playing stream error', error, stackTrace);
        },
      );
    }
  }

  void _debouncedStateUpdate() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(_debounceInterval, () {
      if (!_isUpdatingState) {
        _updatePlaybackState();
      }
    });
  }

  void _hydrateQueueEntryIds() {
    _queueEntryIds
      ..ensureIds(_queueList)
      ..ensureIds(_originalQueueList);
  }

  void _rebuildOriginalQueueEntryIndex() {
    _originalQueueEntriesById
      ..clear()
      ..addEntries(
        _originalQueueList.map(
          (song) => MapEntry(_queueEntryIds.ensureId(song), song),
        ),
      );
  }

  MediaItem _getMediaItemForQueue(Map song) {
    return mapToMediaItem(song).copyWith(id: _queueEntryIds.ensureId(song));
  }

  List<MediaItem> _buildQueueMediaItems() =>
      _queueList.map(_getMediaItemForQueue).toList(growable: false);

  bool _playerSourceMatchesCurrentSong() {
    if (!_hasCurrentQueueIndex) return false;

    final sourceTag = audioPlayer.sequenceState.currentSource?.tag;
    if (sourceTag is! MediaItem) return false;

    final sourceYtid = sourceTag.extras?['ytid']?.toString();
    final currentYtid = _queueList[_currentQueueIndex]['ytid']?.toString();
    if (sourceYtid != null &&
        sourceYtid.isNotEmpty &&
        currentYtid != null &&
        currentYtid.isNotEmpty) {
      return sourceYtid == currentYtid;
    }

    final currentId = _queueList[_currentQueueIndex]['id']?.toString();
    return currentId != null &&
        currentId.isNotEmpty &&
        sourceTag.id == currentId;
  }

  bool _currentPlayerSourceIsClipped() {
    // A clipped SponsorBlock child can report only its own duration. Keeping
    // the longer track metadata deliberately favors a stable full-track total
    // over briefly publishing a segment length in the system notification.
    return audioPlayer.sequenceState.currentSource is ClippingAudioSource;
  }

  bool _isCurrentMediaItemMatchingSong(
    MediaItem? currentItem,
    MediaItem currentQueueMediaItem,
    String? currentSongYtid,
  ) {
    if (currentItem == null) return false;

    if (currentItem.id == currentQueueMediaItem.id) {
      return true;
    }

    return currentSongYtid != null &&
        currentSongYtid.isNotEmpty &&
        currentItem.extras?['ytid']?.toString() == currentSongYtid;
  }

  void _updateCurrentMediaItemWithDuration(
    Duration duration, {
    bool preserveLongerKnown = false,
  }) {
    try {
      final queueIndex = _currentQueueIndex;
      if (queueIndex < 0 || queueIndex >= _queueList.length) return;

      final currentSong = _queueList[queueIndex];
      final currentMediaItem = _getMediaItemForQueue(currentSong);
      final currentSongYtid = currentSong['ytid']?.toString();
      final currentItem = mediaItem.valueOrNull;
      final isMatchingCurrentItem = _isCurrentMediaItemMatchingSong(
        currentItem,
        currentMediaItem,
        currentSongYtid,
      );

      final existingQueue = queue.valueOrNull;
      final queueItem =
          existingQueue != null && queueIndex < existingQueue.length
          ? existingQueue[queueIndex]
          : null;
      final storedDuration = readMediaDuration(currentSong['duration']);
      var stableDuration = storedDuration;
      if (isMatchingCurrentItem) {
        stableDuration = preferStableMediaDuration(
          stableDuration,
          currentItem?.duration,
          preserveLongerKnown: true,
        );
      }
      stableDuration = preferStableMediaDuration(
        stableDuration,
        queueItem?.duration,
        preserveLongerKnown: true,
      );
      stableDuration = preferStableMediaDuration(
        stableDuration,
        duration,
        preserveLongerKnown: preserveLongerKnown,
      );
      if (stableDuration == null) return;

      final durationSeconds = stableDuration.inSeconds;
      var queueMapChanged = false;
      if (!durationEquals(storedDuration, stableDuration)) {
        currentSong['duration'] = durationSeconds;
        queueMapChanged = true;
      }
      final queueEntryId = _queueEntryIds.ensureId(currentSong);
      final originalSong = _originalQueueEntriesById[queueEntryId];
      if (originalSong != null &&
          !durationEquals(
            readMediaDuration(originalSong['duration']),
            stableDuration,
          )) {
        originalSong['duration'] = durationSeconds;
      }

      var mediaItemChanged = false;
      if (currentItem != null &&
          isMatchingCurrentItem &&
          !durationEquals(currentItem.duration, stableDuration)) {
        mediaItem.add(currentItem.copyWith(duration: stableDuration));
        mediaItemChanged = true;
      } else if (!isMatchingCurrentItem) {
        mediaItem.add(currentMediaItem.copyWith(duration: stableDuration));
        mediaItemChanged = true;
      }

      listeningStatsService.updateListeningSessionDuration(
        currentSongYtid,
        stableDuration,
      );

      var publishedQueueChanged = false;
      if (existingQueue != null && queueItem != null) {
        if (!durationEquals(queueItem.duration, stableDuration)) {
          final updatedQueue = List<MediaItem>.from(existingQueue);
          updatedQueue[queueIndex] = queueItem.copyWith(
            duration: stableDuration,
          );
          queue.add(updatedQueue);
          publishedQueueChanged = true;
        }
      } else {
        final rebuiltQueue = _buildQueueMediaItems();
        if (queueIndex < rebuiltQueue.length) {
          rebuiltQueue[queueIndex] = rebuiltQueue[queueIndex].copyWith(
            duration: stableDuration,
          );
        }
        queue.add(rebuiltQueue);
        publishedQueueChanged = true;
      }

      if (queueMapChanged) {
        _queueMapStream.add(List.unmodifiable(_queueList));
      }
      if (mediaItemChanged || publishedQueueChanged) {
        _updatePlaybackState(force: true);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error updating media item with duration',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void resetListeningStatsSession({
    bool countCurrentTick = false,
    bool flushStats = true,
  }) {
    listeningStatsService.finishListeningSession(
      countCurrentTick: countCurrentTick,
      flushStats: flushStats,
    );
  }

  void startListeningStatsSessionIfNeeded() {
    listeningStatsService.startListeningSessionIfNeeded(
      currentSong: currentSong,
      isPlaying:
          audioPlayer.playing &&
          audioPlayer.processingState == ProcessingState.ready,
    );
  }

  Future<void> _initialize() async {
    try {
      if (isMobilePlatform) {
        final session = await AudioSession.instance;
        await session.configure(const AudioSessionConfiguration.music());
      }

      // Always set loop mode to off - we handle all repeating through _handleSongCompletion
      // This ensures ProcessingState.completed is always fired for song transitions
      for (final player in _allPlayers) {
        await player.setLoopMode(LoopMode.off);

        // Apply stored shuffle mode to audio player
        await player.setShuffleModeEnabled(shuffleNotifier.value);
      }

      // Initialize equalizer once at startup
      unawaited(_ensureEqualizerConfigured());
    } catch (e, stackTrace) {
      logger.log(
        'Error initializing audio session',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<bool> _ensureEqualizerConfigured({bool force = false}) async {
    if (_androidEqualizer == null) return false;
    if (_equalizerInitialized) return true;

    final now = DateTime.now();
    if (!force && now.isBefore(_equalizerRetryNotBefore)) {
      return false;
    }

    if (!force && audioPlayer.audioSource == null) {
      return false;
    }

    final targetEqualizer = _androidEqualizer;
    final inFlight = _equalizerInitFuture;
    if (inFlight != null && identical(_equalizerInitTarget, targetEqualizer)) {
      return inFlight;
    }

    final future = _configureEqualizer();
    _equalizerInitFuture = future;
    _equalizerInitTarget = targetEqualizer;
    try {
      return await future;
    } finally {
      if (identical(_equalizerInitFuture, future)) {
        _equalizerInitFuture = null;
        _equalizerInitTarget = null;
      }
    }
  }

  Future<bool> _configureEqualizer() async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) return false;

    final configured = await _applySavedEqualizerSettings(equalizer);
    _equalizerRetryNotBefore = configured
        ? DateTime.fromMillisecondsSinceEpoch(0)
        : DateTime.now().add(const Duration(seconds: 10));
    return configured;
  }

  /// Applies the persisted equalizer settings to [equalizer]. Used for the
  /// active player and, before a crossfade, for the standby player.
  Future<bool> _applySavedEqualizerSettings(AndroidEqualizer equalizer) async {
    try {
      final params = await equalizer.parameters.timeout(
        const Duration(seconds: 3),
      );

      final savedGains = equalizerBandGains.value;
      if (savedGains.isNotEmpty) {
        for (var i = 0; i < params.bands.length && i < savedGains.length; i++) {
          final clamped = savedGains[i].clamp(
            params.minDecibels,
            params.maxDecibels,
          );
          await params.bands[i].setGain(clamped);
        }
      }

      await equalizer.setEnabled(equalizerEnabled.value);
      _configuredEqualizers.add(equalizer);
      return true;
    } catch (e, stackTrace) {
      logger.log(
        'Equalizer initialization deferred',
        error: e,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  Future<AndroidEqualizerParameters?> getEqualizerParameters() async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) return null;

    final initialized = await _ensureEqualizerConfigured();
    if (!initialized) return null;
    try {
      return await equalizer.parameters.timeout(const Duration(seconds: 2));
    } catch (e, stackTrace) {
      logger.log(
        'Failed to get equalizer parameters',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<void> setEqualizerEnabled(bool enabled) async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) return;

    final initialized = await _ensureEqualizerConfigured(force: true);
    if (!initialized) return;
    try {
      await equalizer.setEnabled(enabled);
      equalizerEnabled.value = enabled;
      _markOtherEqualizersStale(equalizer);
      unawaited(addOrUpdateData<bool>('settings', 'equalizerEnabled', enabled));
    } catch (e, stackTrace) {
      logger.log(
        'Failed to set equalizer enabled state',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> setEqualizerBandGain(int index, double gain) async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) return;

    final initialized = await _ensureEqualizerConfigured(force: true);
    if (!initialized) return;

    try {
      final params = await equalizer.parameters;
      if (index < 0 || index >= params.bands.length) {
        return;
      }

      final clamped = gain.clamp(params.minDecibels, params.maxDecibels);
      await params.bands[index].setGain(clamped);

      final gains = params.bands.map((band) => band.gain).toList();
      equalizerBandGains.value = gains;
      _markOtherEqualizersStale(equalizer);
      unawaited(
        addOrUpdateData<List<double>>('settings', 'equalizerBandGains', gains),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Failed to set equalizer band gain',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> resetEqualizerBands() async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) return;

    final initialized = await _ensureEqualizerConfigured(force: true);
    if (!initialized) return;

    try {
      final params = await equalizer.parameters;
      for (final band in params.bands) {
        await band.setGain(0);
      }
      final gains = List<double>.filled(params.bands.length, 0);
      equalizerBandGains.value = gains;
      _markOtherEqualizersStale(equalizer);
      unawaited(
        addOrUpdateData<List<double>>('settings', 'equalizerBandGains', gains),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Failed to reset equalizer bands',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// After a settings change on [updated], every other player's equalizer is
  /// out of date and gets the saved settings re-applied before it is used.
  void _markOtherEqualizersStale(AndroidEqualizer updated) {
    _configuredEqualizers.removeWhere((eq) => !identical(eq, updated));
    // The active player may have changed while the update was in flight.
    if (!_equalizerInitialized) {
      unawaited(_ensureEqualizerConfigured(force: true));
    }
  }

  bool _hasSignificantPositionChange(
    Duration currentPosition,
    Duration lastUpdatePosition,
    DateTime lastUpdateTime,
    DateTime now,
    double speed,
  ) {
    final expectedPosition =
        lastUpdatePosition + (now.difference(lastUpdateTime)) * speed;
    return (currentPosition - expectedPosition).abs() >
        const Duration(milliseconds: 500);
  }

  void _updatePlaybackState({bool force = false}) {
    if (_mediaSessionStopped || _currentLoadingIndex >= 0) return;
    if (_isUpdatingState) {
      _pendingPlaybackStateUpdate = true;
      _pendingForcedPlaybackStateUpdate |= force;
      return;
    }

    _isUpdatingState = true;

    try {
      final now = DateTime.now();
      final currentPosition = audioPlayer.position;
      final playerProcessingState = audioPlayer.processingState;
      final isPlaying =
          audioPlayer.playing &&
          playerProcessingState != ProcessingState.idle &&
          playerProcessingState != ProcessingState.completed;
      final currentState = playbackState.valueOrNull;
      final newProcessingState =
          _processingStateMap[playerProcessingState] ??
          AudioProcessingState.idle;
      final bufferedPosition = audioPlayer.bufferedPosition;

      final shouldEmitProgressTick =
          currentState != null &&
          isPlaying &&
          now.difference(currentState.updateTime) >= _playbackStateHeartbeat;
      final hasBufferedPositionChange =
          currentState == null ||
          (bufferedPosition - currentState.bufferedPosition).abs() >=
              const Duration(seconds: 1);

      final shouldUpdate =
          currentState == null ||
          currentState.playing != isPlaying ||
          currentState.processingState != newProcessingState ||
          currentState.queueIndex != _currentQueueIndex ||
          currentState.speed != audioPlayer.speed ||
          shouldEmitProgressTick ||
          hasBufferedPositionChange ||
          (_hasSignificantPositionChange(
            currentPosition,
            currentState.updatePosition,
            currentState.updateTime,
            now,
            currentState.speed,
          ));

      if (force || shouldUpdate) {
        playbackState.add(
          PlaybackState(
            controls: _controls(isPlaying),
            systemActions: const {
              MediaAction.seek,
              MediaAction.seekForward,
              MediaAction.seekBackward,
            },
            androidCompactActionIndices: const [0, 1, 3],
            processingState: newProcessingState,
            playing: isPlaying,
            updatePosition: currentPosition,
            bufferedPosition: bufferedPosition,
            speed: audioPlayer.speed,
            queueIndex:
                _currentQueueIndex >= 0 &&
                    _currentQueueIndex < _queueList.length
                ? _currentQueueIndex
                : null,
            updateTime: now,
          ),
        );
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error updating playback state',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      _isUpdatingState = false;
      if (_pendingPlaybackStateUpdate) {
        final forcePendingUpdate = _pendingForcedPlaybackStateUpdate;
        _pendingPlaybackStateUpdate = false;
        _pendingForcedPlaybackStateUpdate = false;
        _updatePlaybackState(force: forcePendingUpdate);
      }
    }
  }

  void _handleProcessingStateChange(ProcessingState state) {
    if (_mediaSessionStopped) return;
    try {
      if (state == ProcessingState.completed) {
        if (_currentLoadingIndex >= 0) return;
        if (sleepTimerEndOfSong) {
          sleepTimerExpired = true;
          sleepTimerEndOfSong = false;
          stop();
          sleepTimerNotifier.value = null;
          return;
        }
        unawaited(_clearPlaybackPosition());

        listeningStatsService.finishListeningSession(
          countCurrentTick: true,
          wasPlaying: true,
        );

        if (!sleepTimerExpired && !_completionEventPending) {
          _completionEventPending = true;

          Future.microtask(() async {
            try {
              if (!sleepTimerExpired && _completionEventPending) {
                await _handleSongCompletion();
              }
            } finally {
              // Only reset if still marked as pending (another event didn't override)
              if (_completionEventPending) {
                _completionEventPending = false;
                _completionHandlerLoadStarted = false;
              }
            }
          });
        }
      } else if (state == ProcessingState.ready) {
        _completionEventPending = false;
        _completionHandlerLoadStarted = false;

        // Clear the expired flag so future song completions are not
        // blocked after a sleep timer fired in a previous session.
        // Do NOT touch sleepTimerEndOfSong here — 'ready' fires not
        // only for new songs but also on buffering recovery within the
        // same song, which would cancel an active "end of song" timer.
        sleepTimerExpired = false;
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error handling processing state change',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  // just_audio 0.10 emits Android SOURCE failures as playback event data.
  // Intercept before throttling. Publishing idle even once stops the Android
  // foreground service, including when the player still reports playing=true.
  void _observeSourceError(PlaybackEvent event) {
    if (event.errorCode == 0 && event.processingState == ProcessingState.idle) {
      _beginStreamRecovery();
    }
  }

  void _watchBuffering(PlayerState state) {
    _bufferWatch?.cancel();
    _bufferWatch = null;
    if (!isAndroidPlatform ||
        !state.playing ||
        state.processingState != ProcessingState.buffering ||
        _currentLoadingIndex >= 0 ||
        _mediaSessionStopped)
      return;
    final revision = _songTransitionCounter;
    final player = audioPlayer;
    final buffered = player.bufferedPosition;
    _bufferWatch = Timer(const Duration(seconds: 25), () {
      if (revision != _songTransitionCounter ||
          !identical(player, audioPlayer) ||
          !player.playing ||
          player.processingState != ProcessingState.buffering)
        return;
      if (player.bufferedPosition > buffered) {
        _watchBuffering(player.playerState);
      } else {
        _beginStreamRecovery();
      }
    });
  }

  void _beginStreamRecovery() {
    final player = audioPlayer;
    final source = player.audioSource;
    final song = currentSong;
    if (!isAndroidPlatform ||
        _mediaSessionStopped ||
        _currentLoadingIndex >= 0 ||
        _completionEventPending ||
        _syncSessionActive ||
        sleepTimerExpired ||
        !player.playing ||
        offlineMode.value ||
        song == null ||
        song['isLive'] == true ||
        source is! UriAudioSource ||
        !['http', 'https'].contains(source.uri.scheme) ||
        !_playerSourceMatchesCurrentSong())
      return;
    final id = songYtid(song);
    if (id == null) return;
    final position = _recovery.resumePosition(song, player.position);
    _recovery.remember(song, position);
    _bufferWatch?.cancel();
    _abortCrossfade();
    final revision = ++_songTransitionCounter;
    _recoveringRevision = revision;
    _currentLoadingTransitionId = revision;
    _currentLoadingIndex = _currentQueueIndex;
    _queuePlayWhenReady = true;
    _lastError = null;
    _emitLoadingState(queueIndex: _currentQueueIndex);
    unawaited(_recoverStream(player, song, id, position, revision));
  }

  Future<void> _recoverStream(
    AudioPlayer player,
    Map song,
    String id,
    Duration position,
    int revision,
  ) async {
    bool ownsLoad() =>
        !_isStaleTransition(revision) &&
        identical(audioPlayer, player) &&
        identical(currentSong, song);
    bool canRetry() =>
        ownsLoad() &&
        !_mediaSessionStopped &&
        !_syncSessionActive &&
        !offlineMode.value &&
        _queuePlayWhenReady &&
        player.playing;

    var recovered = false;
    try {
      recovered = await _recovery.retry(
        entry: song,
        stillCurrent: canRetry,
        onError: (error, trace) => logger.log(
          'Playback reconnect failed',
          error: error.runtimeType,
          stackTrace: trace,
        ),
        reload: () async {
          await invalidateSongStreamCache(id)
              .timeout(const Duration(seconds: 5));
          if (!canRetry()) return false;
          final fresh = await resolveStream(
            id,
            false,
          ).timeout(_songTransitionTimeout);
          if (!canRetry() || fresh == null || fresh.isEmpty) return false;
          // Only a plain URI can get here. Preserve absolute playback time,
          // the existing queue entry, history count and listening session.
          final source = await buildAudioSource(
            song,
            fresh,
            false,
            preloadedSegments: const [],
          );
          if (!canRetry() || source is! UriAudioSource) return false;
          // just_audio preserves play intent, including focus loss and pause.
          await player
              .setAudioSource(source, initialPosition: position)
              .timeout(_songTransitionTimeout);
          return ownsLoad() && player.processingState != ProcessingState.idle;
        },
      );
    } finally {
      if (_recoveringRevision == revision) _recoveringRevision = null;
      if (ownsLoad()) {
        if (!recovered) {
          // Never leave an idle decoder looking like it's playing. A manual
          // Play can retry this exact queue entry after connectivity returns.
          _restoredEntryId = _queueEntryIds.ensureId(song);
          _restoredPosition = position;
          _queuePlayWhenReady = false;
          try {
            await player.pause();
          } catch (error) {
            logger.log(
              'Could not pause interrupted stream',
              error: error.runtimeType,
            );
          }
        }
        if (ownsLoad()) {
          _currentLoadingIndex = -1;
          _currentLoadingTransitionId = -1;
          _updatePlaybackState(force: true);
          _watchBuffering(player.playerState);
        }
      }
    }
  }

  bool _canRetryPlayback() =>
      hasNext ||
      (repeatNotifier.value == AudioServiceRepeatMode.all &&
          _queueList.isNotEmpty) ||
      playNextSongAutomatically.value;

  void _handlePlaybackError() {
    if (isFollowingRemote) {
      // Skipping would change the host's song; the session retries the load.
      _lastError = null;
      _consecutiveErrors = 0;
      return;
    }
    _consecutiveErrors++;
    logger.log(
      'Playback error occurred. Consecutive errors: $_consecutiveErrors',
      error: _lastError,
    );

    if (_consecutiveErrors >= _maxConsecutiveErrors) {
      logger.log('Max consecutive errors reached. Stopping playback.');
      unawaited(stop());
      return;
    }

    if (_canRetryPlayback()) {
      final failedSongIndex = _currentQueueIndex;
      final failedTransition = _songTransitionCounter;
      Future.delayed(_errorRetryDelay, () {
        // Only retry if still on the same song (user didn't manually change tracks)
        if (_songTransitionCounter == failedTransition &&
            _currentQueueIndex == failedSongIndex) {
          skipToNext(automatic: true);
        }
      });
    } else {
      _lastError = null;
    }
  }

  Future<void> _handleSongCompletion() async {
    // A guest never advances on its own; the host's next song arrives
    // through the session.
    if (isFollowingRemote) return;
    try {
      if (_hasCurrentQueueIndex) {
        _addToHistory(_queueList[_currentQueueIndex]);
      }

      // Determine what to play next based on queue position and repeat mode
      if (repeatNotifier.value == AudioServiceRepeatMode.one) {
        // Repeat single song - play current song again
        await playAgain();
      } else {
        // For all other cases (next song, repeat all, auto-play), skipToNext handles it
        await skipToNext(automatic: true);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error handling song completion',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// The song whose radio autoplay follows. Songs picked by autoplay keep the
  /// seed of the radio they came from, so a session stays in one genre
  /// instead of drifting with every pick.
  String? _radioSeedFor(Map? song) {
    final seed = song?['radioSeed']?.toString();
    if (seed != null && seed.isNotEmpty) return seed;
    final id = song?['ytid']?.toString();
    return (id == null || id.isEmpty) ? null : id;
  }

  Set<String> _playedOrQueuedIds() => {
    for (final song in [..._queueList, ..._historyList])
      if (song['ytid'] != null) song['ytid'].toString(),
  };

  /// Prepares a suggestion outside the queue until playback advances.
  ///
  /// It is prepared whatever the Autoplay setting says, so a press of Next is
  /// instant too; the setting decides only whether a song that ends by itself
  /// moves on to it.
  Future<Map?>? _prepareAutoplay() {
    if (!_canSuggestNext || hasNext) return null;
    final id = currentSong?['ytid']?.toString();
    final seed = _radioSeedFor(currentSong);
    if (id == null || id.isEmpty || seed == null) return null;

    final transition = _songTransitionCounter;
    if (_autoplayCandidateTransition == transition &&
        _autoplayCandidate != null) {
      return _autoplayCandidate;
    }

    final excluded = {id, ..._playedOrQueuedIds()};
    _autoplayCandidateTransition = transition;
    return _autoplayCandidate = _findAutoplayCandidate(seed, id, excluded);
  }

  Future<Map?> _findAutoplayCandidate(
    String seed,
    String currentId,
    Set<String> excluded,
  ) async {
    try {
      // Once the seed's radio is used up, continue from the current song.
      for (final radioSeed in {seed, currentId}) {
        final song = await findSimilarSong(
          radioSeed,
          excludedYtIds: excluded,
        ).timeout(const Duration(seconds: 10));
        if (song != null) {
          // Not in the queue yet, so the preloader skips it: warm it up here
          // so Next starts instantly.
          prefetchSongStreamUrls([song], limit: 1);
          return {...song, 'radioSeed': radioSeed};
        }
      }
    } catch (error, stackTrace) {
      logger.log(
        'Could not prepare autoplay',
        error: error,
        stackTrace: stackTrace,
      );
    }
    return null;
  }

  /// Songs similar to the current one, as autoplay would play them after the
  /// queue ends. Songs already queued or played are left out.
  Future<List<Map>> upcomingSuggestions({int limit = 10}) async {
    if (offlineMode.value || isFollowingRemote) return const [];
    final seed = _radioSeedFor(currentSong);
    if (seed == null) return const [];
    try {
      final excluded = _playedOrQueuedIds();
      final songs = await findRadioSongs(seed);
      return [
        for (final song in songs)
          if (!excluded.contains(song['ytid']?.toString()))
            {...song, 'radioSeed': seed},
      ].take(limit).toList();
    } catch (error, stackTrace) {
      logger.log(
        'Could not load suggestions',
        error: error,
        stackTrace: stackTrace,
      );
      return const [];
    }
  }

  /// Plays [song] from the suggestions right away, after the current song.
  Future<void> playSuggestion(Map song) async {
    if (song['ytid'] == null) return;
    if (_forwardRemote('playSong', song: song)) return;
    final index = _hasCurrentQueueIndex
        ? _currentQueueIndex + 1
        : _queueList.length;
    _autoplayCandidate = null;
    _insertSongToQueueInternal(song, index, flagName: 'isAutoPicked');
    await _playFromQueue(index);
  }

  Future<void> _advanceAutoplay({
    required bool playWhenReady,
    required bool automatic,
  }) async {
    final pending = _prepareAutoplay();
    if (pending == null) return;
    final transition = _songTransitionCounter;
    final recommendation = await pending;

    // Discard old work after a pause, stop, or a newer song selection.
    if (!identical(pending, _autoplayCandidate) ||
        transition != _songTransitionCounter ||
        !(automatic ? _canUseAutoplay : _canSuggestNext)) {
      return;
    }
    _autoplayCandidate = null;
    if (hasNext) {
      await _playFromQueue(
        _currentQueueIndex + 1,
        playWhenReady: playWhenReady,
      );
      return;
    }

    final id = recommendation?['ytid']?.toString();
    if (recommendation == null ||
        id == null ||
        id.isEmpty ||
        _queueList.any((song) => song['ytid']?.toString() == id)) {
      return;
    }
    final index = _queueList.length;
    _insertSongToQueueInternal(recommendation, index, flagName: 'isAutoPicked');
    await _playFromQueue(index, playWhenReady: playWhenReady);
  }

  void _addToHistory(Map song) {
    try {
      final historySong = cloneMap(song);
      _historyList.insert(0, historySong);

      // Clear manually added/auto-picked flags since song has been played
      song['isManuallyAdded'] = false;
      song['isAutoPicked'] = false;

      if (_historyList.length > _maxHistorySize) {
        _historyList.removeRange(_maxHistorySize, _historyList.length);
      }
    } catch (e, stackTrace) {
      logger.log('Error adding to history', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> addToQueue(Map song, {bool playNext = false}) async {
    try {
      if (song['ytid'] == null || song['ytid'].toString().isEmpty) {
        logger.log('Invalid song data for queue');
        return;
      }

      // A guest adds to the host's queue, which everyone shares.
      if (_forwardRemote(playNext ? 'queueNext' : 'queue', song: song)) {
        return;
      }

      final insertIndex = playNext
          ? (_currentQueueIndex + 1).clamp(0, _queueList.length)
          : _queueList.length;

      final isFirstSong = _insertSongToQueueInternal(
        song,
        insertIndex,
        flagName: 'isManuallyAdded',
      );

      if (isFirstSong) {
        await _playFromQueue(0);
      }
    } catch (e, stackTrace) {
      logger.log('Error adding to queue', error: e, stackTrace: stackTrace);
    }
  }

  bool _insertSongToQueueInternal(
    Map song,
    int insertIndex, {
    required String flagName,
  }) {
    final queueSong = _queueEntryIds.createSong(song);
    queueSong[flagName] = true;
    _queueList.insert(insertIndex, queueSong);

    final isFirstSong = _currentQueueIndex < 0;
    if (isFirstSong) {
      _currentQueueIndex = 0;
    }

    _updateQueueMediaItems();
    _cleanupOldPreloadedSongs();

    return !audioPlayer.playing && _queueList.length == 1;
  }

  void _cleanupOldPreloadedSongs() {
    Future.microtask(() async {
      try {
        final queueYtIds = _queueList
            .map((song) => song['ytid']?.toString())
            .where((ytid) => ytid != null)
            .toSet();

        final removed = _preloadedYtIds.length + _preloadingYtIds.length;
        _preloadedYtIds.removeWhere((ytid) => !queueYtIds.contains(ytid));
        _preloadingYtIds.removeWhere((ytid) => !queueYtIds.contains(ytid));
        final cleaned =
            removed - (_preloadedYtIds.length + _preloadingYtIds.length);

        if (cleaned > 0) {
          logger.log('Cleaned up $cleaned old preload entries');
        }
      } catch (e, stackTrace) {
        logger.log(
          'Error cleaning up preloaded songs',
          error: e,
          stackTrace: stackTrace,
        );
      }
    });
  }

  Future<void> addPlaylistToQueue(
    List<Map> songs, {
    bool replace = false,
    int? startIndex,
    bool? shuffle,
  }) async {
    // A guest's queue only mirrors the host: ask the host to play the chosen
    // song instead of replacing the local queue.
    if (isFollowingRemote) {
      final start = startIndex ?? 0;
      if ((replace || startIndex != null) &&
          start >= 0 &&
          start < songs.length) {
        _forwardRemote('playSong', song: songs[start]);
      }
      return;
    }
    try {
      final manuallyAddedSongs = replace ? _getUnplayedManualSongs() : <Map>[];
      final shuffleAfterReplace = shuffle ?? shuffleNotifier.value;
      if (replace) {
        _queueList.clear();
        _originalQueueList.clear();
        _originalQueueEntriesById.clear();
        _currentQueueIndex = 0;
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
        _resetPreloadingState();
        if (shuffleNotifier.value != shuffleAfterReplace) {
          shuffleNotifier.value = shuffleAfterReplace;
          unawaited(
            Hive.box('settings').put('shuffleEnabled', shuffleAfterReplace),
          );
          await audioPlayer.setShuffleModeEnabled(shuffleAfterReplace);
        }
      }

      int? targetQueueIndex;
      Map? startSong;
      final newSongs = <Map>[];
      final effectiveStartIndex = replace ? (startIndex ?? 0) : startIndex;
      final appendedStartQueueIndex = !replace && startIndex != null
          ? appendedQueueIndexForSourceIndex(
              songs,
              startIndex,
              _queueList.length,
            )
          : null;

      for (var i = 0; i < songs.length; i++) {
        final song = Map<String, dynamic>.from(songs[i]);
        song['ytid'] ??= song['id'];
        final ytid = song['ytid']?.toString();
        if (ytid != null && ytid.isNotEmpty) {
          final queueSong = _queueEntryIds.createSong(song);
          if (replace) {
            newSongs.add(queueSong);
            if (effectiveStartIndex == i) startSong = queueSong;
          } else {
            _queueList.add(queueSong);
          }
        }
      }

      if (replace) {
        if (shuffleAfterReplace && newSongs.isNotEmpty) {
          _originalQueueList.addAll(cloneMaps(newSongs));
          _rebuildOriginalQueueEntryIndex();
          if (startSong != null) {
            newSongs.remove(startSong);
          }
          newSongs.shuffle();
          _queueList
            ..addAll(startSong != null ? [startSong] : <Map>[])
            ..addAll(newSongs);
          targetQueueIndex = 0;
        } else {
          _queueList.addAll(newSongs);
          if (startSong != null) {
            targetQueueIndex = _queueList.indexOf(startSong);
          }
          if (targetQueueIndex == null || targetQueueIndex < 0) {
            targetQueueIndex = _queueList.isNotEmpty ? 0 : null;
          }
        }
      }

      if (replace && manuallyAddedSongs.isNotEmpty) {
        // Always insert after the starting song index
        final insertIndex = (targetQueueIndex ?? 0) + 1;
        final safeInsertIndex = insertIndex > _queueList.length
            ? _queueList.length
            : insertIndex;
        _queueList.insertAll(safeInsertIndex, manuallyAddedSongs);
      }

      _hydrateQueueEntryIds();
      _updateQueueMediaItems(
        publishCurrentItem: !replace || _queueList.isEmpty,
      );

      if (targetQueueIndex != null) {
        await _playFromQueue(targetQueueIndex);
      } else if (appendedStartQueueIndex != null) {
        await _playFromQueue(appendedStartQueueIndex);
      } else if (replace && _queueList.isNotEmpty) {
        await _playFromQueue(0);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error adding playlist to queue',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> removeFromQueue(int index) async {
    // A guest's one-song queue mirrors the host; removing it would stop
    // playback and leave the session.
    if (isFollowingRemote) return;
    try {
      if (index < 0 || index >= _queueList.length) return;

      final removedSong = _queueList[index];
      final removedQueueEntryId = _queueEntryIds.ensureId(removedSong);
      _queueList.removeAt(index);

      if (shuffleNotifier.value && _originalQueueList.isNotEmpty) {
        _originalQueueList.removeWhere(
          (s) => _queueEntryIds.ensureId(s) == removedQueueEntryId,
        );
        _rebuildOriginalQueueEntryIndex();
      }

      if (index == _currentLoadingIndex) {
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
      } else if (index < _currentLoadingIndex) {
        _currentLoadingIndex--;
      }

      if (index < _currentQueueIndex) {
        _currentQueueIndex--;
      } else if (index == _currentQueueIndex) {
        if (_queueList.isEmpty) {
          await stop();
        } else {
          if (_currentQueueIndex >= _queueList.length) {
            _currentQueueIndex = _queueList.length - 1;
          }
          await _playFromQueue(_currentQueueIndex);
        }
      }

      _hydrateQueueEntryIds();
      _updateQueueMediaItems();
    } catch (e, stackTrace) {
      logger.log('Error removing from queue', error: e, stackTrace: stackTrace);
    }
  }

  void _moveQueueEntry(int oldIndex, int newIndex) {
    final song = _queueList.removeAt(oldIndex);
    _queueList.insert(newIndex, song);
    _currentQueueIndex = indexAfterQueueReorder(
      _currentQueueIndex,
      oldIndex,
      newIndex,
    );
    _currentLoadingIndex = indexAfterQueueReorder(
      _currentLoadingIndex,
      oldIndex,
      newIndex,
    );
    _updateQueueMediaItems();
  }

  Future<void> reorderQueue(int oldIndex, int newIndex) async {
    try {
      _queueEntryIds.ensureIds(_queueList);

      if (oldIndex < 0 ||
          oldIndex >= _queueList.length ||
          newIndex < 0 ||
          newIndex > _queueList.length - 1) {
        return;
      }

      _moveQueueEntry(oldIndex, newIndex);
    } catch (e, stackTrace) {
      logger.log('Error reordering queue', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> reorderQueueById(String queueEntryId, int targetIndex) async {
    try {
      _queueEntryIds.ensureIds(_queueList);

      final oldIndex = _queueList.indexWhere(
        (s) => _queueEntryIds.ensureId(s) == queueEntryId,
      );
      if (oldIndex == -1) return;

      final newIndex = targetIndex.clamp(0, _queueList.length - 1);
      _moveQueueEntry(oldIndex, newIndex);
    } catch (e, stackTrace) {
      logger.log(
        'Error reordering queue by id',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void clearQueue() {
    try {
      final currentSong = _hasCurrentQueueIndex
          ? cloneMap(_queueList[_currentQueueIndex])
          : null;

      _queueList.clear();
      _originalQueueList.clear();
      _originalQueueEntriesById.clear();

      if (currentSong != null) {
        _queueList.add(currentSong);
        _originalQueueList.add(cloneMap(currentSong));
        _rebuildOriginalQueueEntryIndex();
      }

      _currentQueueIndex = currentSong != null ? 0 : -1;
      _currentLoadingIndex = -1;
      _currentLoadingTransitionId = -1;
      _resetPreloadingState();
      _hydrateQueueEntryIds();
      _updateQueueMediaItems();
      _updatePlaybackState();
    } catch (e, stackTrace) {
      logger.log('Error clearing queue', error: e, stackTrace: stackTrace);
    }
  }

  void _updateQueueMediaItems({bool publishCurrentItem = true}) {
    try {
      _queueEntryIds.ensureIds(_queueList);

      final mediaItems = _buildQueueMediaItems();
      queue.add(mediaItems);

      _queueMapStream.add(List.unmodifiable(_queueList));

      if (publishCurrentItem &&
          _currentLoadingIndex < 0 &&
          _playerSourceMatchesCurrentSong() &&
          _currentQueueIndex >= 0 &&
          _currentQueueIndex < mediaItems.length) {
        final currentMediaItem = mediaItems[_currentQueueIndex];
        mediaItem.add(currentMediaItem);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error updating queue media items',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void _emitLoadingState({int? queueIndex}) {
    // Report whether the song will start once loaded, so the play button can
    // show pause right away (like Spotify) instead of a spinner.
    final willPlay = _currentLoadingIndex < 0 || _queuePlayWhenReady;
    try {
      playbackState.add(
        PlaybackState(
          controls: [
            MediaControl.skipToPrevious,
            if (willPlay) MediaControl.pause else MediaControl.play,
            MediaControl.stop,
            MediaControl.skipToNext,
          ],
          playing: willPlay,
          systemActions: const {
            MediaAction.seek,
            MediaAction.seekForward,
            MediaAction.seekBackward,
          },
          androidCompactActionIndices: const [0, 1, 3],
          processingState: AudioProcessingState.loading,
          speed: audioPlayer.speed,
          queueIndex:
              queueIndex ?? (_hasCurrentQueueIndex ? _currentQueueIndex : null),
          updateTime: DateTime.now(),
        ),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Error emitting optimistic loading state',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _playFromQueue(
    int index, {
    bool playWhenReady = true,
    bool fromSync = false,
  }) async {
    if (index < 0 || index >= _queueList.length) {
      logger.log('Invalid queue index: $index');
      return;
    }

    // A guest asks the host to play the song instead of playing it alone.
    if (!fromSync && _forwardRemote('playSong', song: _queueList[index])) {
      return;
    }

    // Any explicit song change ends a running crossfade and drops a
    // pre-loaded next song; the normal load path below takes over.
    _abortCrossfade();

    // If already loading any song, skip the request
    // UNLESS we're in the middle of handling a completion event (allow one load attempt)
    if (_currentLoadingIndex == index && !_completionEventPending) {
      return;
    }

    if (_currentLoadingIndex >= 0 &&
        _completionEventPending &&
        !_completionHandlerLoadStarted) {
      _completionHandlerLoadStarted = true;
    } else if (_currentLoadingIndex >= 0 &&
        _completionEventPending &&
        _completionHandlerLoadStarted) {
      return;
    }

    // Start new transition
    _bufferWatch?.cancel();
    _recovery.reset();
    _openMediaSession();
    _songTransitionCounter++;
    final currentTransitionId = _songTransitionCounter;
    _currentLoadingIndex = index;
    _currentLoadingTransitionId = currentTransitionId;
    _queuePlayWhenReady = playWhenReady;

    try {
      final previousQueueIndex = _currentQueueIndex;
      _currentQueueIndex = index;
      _emitLoadingState(queueIndex: index);

      final success = await playSong(
        _queueList[index],
        mediaId: _queueEntryIds.ensureId(_queueList[index]),
        transitionId: currentTransitionId,
        playWhenReady: playWhenReady,
      );

      // Only process result if this is still the current transition
      if (currentTransitionId == _currentLoadingTransitionId) {
        if (success) {
          _consecutiveErrors = 0;
          _preloadUpcomingSongs();
          _emitSyncEvent('song');
        } else {
          _currentQueueIndex = previousQueueIndex;
          for (final player in _allPlayers) {
            if (_isStaleTransition(currentTransitionId)) return;
            try {
              if (player.playing) await player.stop();
            } catch (_) {}
          }
          if (!_isStaleTransition(currentTransitionId)) {
            _handlePlaybackError();
          }
        }
      }
    } catch (e, stackTrace) {
      logger.log('Error playing from queue', error: e, stackTrace: stackTrace);
      if (!_isStaleTransition(currentTransitionId)) _handlePlaybackError();
    } finally {
      // Only reset if this is still the transition that started it
      if (currentTransitionId == _currentLoadingTransitionId) {
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
        _updatePlaybackState(force: true);
      }
    }
  }

  void _preloadUpcomingSongs() {
    // Don't attempt to preload while offline mode is enabled or no current song
    if (offlineMode.value || _currentQueueIndex < 0) return;

    Future.microtask(() async {
      try {
        if (audioPlayer.playing) {
          final candidate = _prepareAutoplay();
          if (candidate != null) unawaited(candidate);
        }
        final songsToPreload = <Map>[];

        for (var i = 1; i <= _queueLookahead; i++) {
          final nextIndex = _currentQueueIndex + i;
          if (nextIndex < _queueList.length) {
            final nextSong = _queueList[nextIndex];
            final ytid = nextSong['ytid'];

            if (ytid != null &&
                !isSongAlreadyOffline(ytid) &&
                !_preloadedYtIds.contains(ytid) &&
                !_preloadingYtIds.contains(ytid)) {
              songsToPreload.add(nextSong);
            }
          }
        }

        await _preloadSongsSequentially(songsToPreload);
      } catch (e, stackTrace) {
        logger.log(
          'Error in _preloadUpcomingSongs',
          error: e,
          stackTrace: stackTrace,
        );
      }
    });
  }

  Future<void> _preloadSongsSequentially(List<Map> songsToPreload) async {
    for (final song in songsToPreload) {
      while (_activePreloadCount >= _maxConcurrentPreloads) {
        await Future.delayed(const Duration(milliseconds: 100));
      }

      final ytid = song['ytid'];
      if (ytid == null || _preloadingYtIds.contains(ytid)) {
        continue;
      }

      unawaited(_preloadSingleSongControlled(song));
    }
  }

  Future<void> _preloadSingleSongControlled(Map nextSong) async {
    final ytid = nextSong['ytid'];
    if (ytid == null) return;

    _preloadingYtIds.add(ytid);
    _activePreloadCount++;
    String? preloadUrl;

    try {
      // Don't attempt to fetch remote streams while offline mode is enabled
      if (offlineMode.value) {
        logger.log('Offline mode enabled; skipping preload for $ytid');
        preloadUrl = null;
      } else {
        // fetchSongStreamUrl handles caching, freshness checks, and validation
        preloadUrl = await resolveStream(ytid, nextSong['isLive'] ?? false)
            .timeout(
              const Duration(seconds: 8),
              onTimeout: () {
                logger.log('Preload timeout for song $ytid');
                return null;
              },
            );
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error preloading song $ytid',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      _preloadingYtIds.remove(ytid);
      if (_activePreloadCount > 0) {
        _activePreloadCount--;
      }
      if (preloadUrl != null && preloadUrl.isNotEmpty) {
        _preloadedYtIds.add(ytid);
      }
    }
  }

  Map? _firstPlayableSong(Iterable songs) {
    for (final song in songs.whereType<Map>()) {
      if (songYtid(song) != null) return song;
    }
    return null;
  }

  Map? _findResumableSongByYtid(String? ytid) {
    if (ytid == null || ytid.isEmpty) return null;

    final activeSong = currentSong;
    if (activeSong?['ytid']?.toString() == ytid) return activeSong;

    for (final source in [
      _queueList,
      userRecentlyPlayed.value,
      userOfflineSongs.value,
      userLikedSongsList.value,
    ]) {
      final song = findSongByYtid(source, ytid);
      if (song != null) return song;
    }

    return null;
  }

  // This checkpoint stays on the device. Only the matching history entry
  // can resume it, so replaying a song from search still starts at zero.
  Future<void> savePlaybackPosition() async {
    if (_mediaSessionStopped ||
        _syncSessionActive ||
        audioPlayer.processingState != ProcessingState.ready ||
        !isCurrentSongLoaded ||
        _currentPlayerSourceIsClipped() ||
        currentSong?['isLive'] == true ||
        userRecentlyPlayed.value.isEmpty) {
      return;
    }
    final recent = userRecentlyPlayed.value.first;
    final id = songYtid(_queueList[_currentQueueIndex]);
    if (recent is! Map || id == null || songYtid(recent) != id) return;
    final playedAt = recent['lastPlayed'];
    final position = audioPlayer.position;
    final duration = audioPlayer.duration;
    if (playedAt is! DateTime || duration == null) return;
    _lastSavedPosition = position;
    try {
      final box = Hive.box('userNoBackup');
      if (position < const Duration(seconds: 2) ||
          duration - position < const Duration(seconds: 5)) {
        if (box.containsKey(_positionKey)) await box.delete(_positionKey);
        return;
      }
      await box.put(_positionKey, {
        'ytid': id,
        'playedAt': playedAt.millisecondsSinceEpoch,
        'positionMs': position.inMilliseconds,
      });
    } catch (e, stackTrace) {
      logger.log(
        'Could not save playback position',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _clearPlaybackPosition() async {
    _restoredEntryId = null;
    _restoredPosition = null;
    _lastSavedPosition = null;
    try {
      final box = Hive.box('userNoBackup');
      if (box.containsKey(_positionKey)) await box.delete(_positionKey);
    } catch (e, stackTrace) {
      logger.log(
        'Could not clear playback position',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// Puts the last played song back in the mini player at startup, paused,
  /// like Spotify. No audio is loaded until play is pressed, which then
  /// plays this song.
  void restoreLastPlayed() {
    if (_queueList.isNotEmpty || mediaItem.valueOrNull != null) return;
    final recent = _firstPlayableSong(userRecentlyPlayed.value);
    final song = recent == null ? null : normaliseResumableSong(recent);
    if (song == null) return;
    try {
      _queueList.add(_queueEntryIds.createSong(song));
      _currentQueueIndex = 0;
      _updateQueueMediaItems(publishCurrentItem: false);
      final item = _getMediaItemForQueue(_queueList.first);
      mediaItem.add(item);
      final saved = Hive.box('userNoBackup').get(_positionKey);
      final playedAt = song['lastPlayed'];
      if (saved is Map &&
          saved['ytid'] == songYtid(song) &&
          playedAt is DateTime &&
          saved['playedAt'] == playedAt.millisecondsSinceEpoch &&
          song['isLive'] != true) {
        final ms = saved['positionMs'];
        if (ms is int && ms > 0) {
          _restoredEntryId = item.id;
          _restoredPosition = Duration(milliseconds: ms);
        }
      }
      playbackState.add(
        // Idle: shows the song without a media notification.
        PlaybackState(controls: _controls(false), queueIndex: 0),
      );
      // Ready for an instant start when play is pressed.
      prefetchSongStreamUrls([song], limit: 1);
    } catch (e, stackTrace) {
      logger.log(
        'Could not restore the last played song',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Map? latestResumableSong() {
    final activeSong = currentSong;
    if (activeSong != null && songYtid(activeSong) != null) return activeSong;

    final activeMediaItem = mediaItem.valueOrNull;
    final activeYtid = activeMediaItem?.extras?['ytid']?.toString();
    final activeMediaSong = _findResumableSongByYtid(activeYtid);
    if (activeMediaSong != null) return activeMediaSong;
    if (activeYtid != null &&
        activeYtid.isNotEmpty &&
        activeMediaItem != null) {
      return mediaItemToMap(activeMediaItem);
    }

    return _firstPlayableSong(userRecentlyPlayed.value) ??
        _firstPlayableSong(userOfflineSongs.value) ??
        _firstPlayableSong(userLikedSongsList.value);
  }

  @override
  Map<String, dynamic>? normaliseResumableSong(Map song) {
    final ytid = songYtid(song);
    if (ytid == null) return null;

    final normalised = cloneMap(song);
    normalised['id'] = ytid;
    normalised['ytid'] = ytid;
    normalised['highResImage'] ??=
        normalised['image'] ?? normalised['lowResImage'] ?? '';
    normalised['lowResImage'] ??= normalised['highResImage'];
    normalised['isLive'] ??= false;
    return normalised;
  }

  @override
  Future<void> playResumableSong(Map song) async {
    final normalisedSong = normaliseResumableSong(song);
    if (normalisedSong == null) return;

    await playPlaylistSong(
      playlist: {
        'title': 'Vybe',
        'source': 'system-recent',
        'list': [normalisedSong],
      },
      songIndex: 0,
    );
  }

  // Android Auto / MediaBrowserService callbacks

  @override
  List<Map> get browserQueue => _queueList;

  @override
  Stream<List<MediaItem>> get browserQueueStream => queue;

  @override
  String ensureBrowserQueueEntryId(Map song) => _queueEntryIds.ensureId(song);

  @override
  void logBrowserError(
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    logger.log(message, error: error, stackTrace: stackTrace);
  }

  @override
  Future<void> resumeAudio() => play();

  @override
  Future<void> playBrowserPlaylist(List<Map> songs, {required int songIndex}) =>
      addPlaylistToQueue(songs, replace: true, startIndex: songIndex);

  @override
  void publishPreparedBrowserItem(MediaItem item) {
    _openMediaSession();
    mediaItem.add(item);
    queue.add([item]);
    playbackState.add(
      PlaybackState(
        controls: _controls(false),
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 3],
        processingState: AudioProcessingState.ready,
        queueIndex: 0,
        updateTime: DateTime.now(),
      ),
    );
  }

  @override
  Future<List<MediaItem>> getChildren(
    String parentMediaId, [
    Map<String, dynamic>? options,
  ]) async {
    if (_mediaSessionStopped && parentMediaId == AudioService.recentRootId) {
      return const [];
    }
    return _androidAutoBrowser.children(parentMediaId);
  }

  @override
  ValueStream<Map<String, dynamic>> subscribeToChildren(String parentMediaId) =>
      _androidAutoBrowser.subscribeToChildren(parentMediaId);

  @override
  Future<List<MediaItem>> search(
    String query, [
    Map<String, dynamic>? extras,
  ]) => _androidAutoBrowser.search(query);

  @override
  Future<void> playFromSearch(String query, [Map<String, dynamic>? extras]) =>
      _androidAutoBrowser.playFromSearch(query);

  @override
  Future<MediaItem?> getMediaItem(String mediaId) =>
      _androidAutoBrowser.mediaItemForId(mediaId);

  @override
  Future<void> prepareFromMediaId(
    String mediaId, [
    Map<String, dynamic>? extras,
  ]) => _androidAutoBrowser.prepareFromId(mediaId);

  @override
  Future<void> playFromMediaId(
    String mediaId, [
    Map<String, dynamic>? extras,
  ]) async {
    await _androidAutoBrowser.playFromMediaId(mediaId);
  }

  // Audio service lifecycle

  void _openMediaSession() {
    if (!_mediaSessionStopped) return;
    _mediaSessionStopped = false;
    _androidAutoBrowser.notifyResumptionChanged();
  }

  @override
  Future<void> onTaskRemoved() async {
    // Android may discard the UI task while the media service is still in
    // use. Keep active playback and a pending track handoff alive. A paused
    // player, including a load paused by the user, can release the service.
    if (shouldContinuePlayback) {
      unawaited(savePlaybackPosition());
      return;
    }
    try {
      await stop();
      if (isMobilePlatform) {
        final session = await AudioSession.instance;
        await session.setActive(false);
      }
    } catch (e, stackTrace) {
      logger.log('Error in onTaskRemoved', error: e, stackTrace: stackTrace);
    }
    await super.onTaskRemoved();
  }

  @override
  Future<void> play() async {
    if (_forwardRemote('play')) return;
    await _playLocal();
  }

  Future<void> _playLocal() async {
    if (_currentLoadingIndex >= 0) {
      _queuePlayWhenReady = true;
      _emitLoadingState(queueIndex: _currentLoadingIndex);
      return;
    }
    _openMediaSession();
    _emitSyncEvent('play');
    try {
      if (audioPlayer.audioSource == null ||
          (audioPlayer.processingState == ProcessingState.idle &&
              _restoredEntryId != null)) {
        if (_restoredEntryId != null &&
            _restoredEntryId == mediaItem.valueOrNull?.id &&
            _hasCurrentQueueIndex) {
          await _playFromQueue(_currentQueueIndex);
          return;
        }
        final recentSong = latestResumableSong();
        if (recentSong != null) {
          await playResumableSong(recentSong);
          return;
        }
      }
      // Do NOT await play(): its future only completes when playback pauses/
      // stops/finishes (just_audio semantics), which would defer the resume
      // below until the song ended - losing the whole session.
      unawaited(
        audioPlayer.play().catchError((Object e, StackTrace stackTrace) {
          logger.log(
            'Error starting playback',
            error: e,
            stackTrace: stackTrace,
          );
          _lastError = e.toString();
        }),
      );
      if (audioPlayer.processingState == ProcessingState.ready) {
        listeningStatsService.resumeListeningSession(currentSong: currentSong);
      }
    } catch (e, stackTrace) {
      logger.log('Error in play()', error: e, stackTrace: stackTrace);
      _lastError = e.toString();
    }
  }

  @override
  Future<void> pause() async {
    if (_forwardRemote('pause')) return;
    await _pauseLocal();
  }

  Future<void> _pauseLocal() async {
    _autoplayCandidate = null;
    if (_currentLoadingIndex >= 0) {
      _queuePlayWhenReady = false;
      if (_recoveringRevision != _currentLoadingTransitionId) {
        _emitLoadingState(queueIndex: _currentLoadingIndex);
        return;
      }
      // Cancel a pending refresh immediately. A quick Play must not be
      // swallowed by the old request or allow it to replace a newer source.
      final entry = currentSong;
      if (entry != null) {
        _restoredEntryId = _queueEntryIds.ensureId(entry);
        _restoredPosition = _recovery.resumePosition(
          entry,
          audioPlayer.position,
        );
      }
      _currentLoadingIndex = -1;
      _currentLoadingTransitionId = -1;
      _recoveringRevision = null;
    }
    _finishCrossfadeNow();
    try {
      listeningStatsService.recordListeningSessionProgress(
        wasPlaying: audioPlayer.playing,
      );
      unawaited(listeningStatsService.flush());
      unawaited(savePlaybackPosition());
      await audioPlayer.pause();
    } catch (e, stackTrace) {
      logger.log('Error in pause()', error: e, stackTrace: stackTrace);
    }
    _emitSyncEvent('pause');
  }

  Future<void> setVolume(double value) async {
    try {
      final volume = value.clamp(0.0, 1.0);
      _userVolume.add(volume);
      // During a crossfade the ramp applies the new volume on its next tick.
      if (_fadingOutPlayer != null) return;
      await audioPlayer.setVolume(volume);
    } catch (e, stackTrace) {
      logger.log('Error in setVolume()', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> stop() async {
    _mediaSessionStopped = true;
    _bufferWatch?.cancel();
    _recovery.reset();
    _songTransitionCounter++;
    _resetPreloadingState();
    unawaited(_clearPlaybackPosition());
    // A guest stopping playback leaves the session.
    final onFollowerStopped = _onRemoteFollowerStopped;
    if (onFollowerStopped != null) {
      _onRemoteFollowerStopped = null;
      scheduleMicrotask(onFollowerStopped);
    }
    _debounceTimer?.cancel();
    _completionEventPending = false;
    _completionHandlerLoadStarted = false;
    _currentLoadingIndex = -1;
    _currentLoadingTransitionId = -1;
    _queuePlayWhenReady = false;
    _lastError = null;
    _consecutiveErrors = 0;
    _abortCrossfade();
    // Publish idle without transport controls, even if the player takes time
    // to unload. Android also queries the recent root when removing the card.
    playbackState.add(PlaybackState());
    _androidAutoBrowser.notifyResumptionChanged();
    try {
      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: audioPlayer.playing,
      );
      await audioPlayer.stop();
    } catch (e, stackTrace) {
      logger.log('Error in stop()', error: e, stackTrace: stackTrace);
    }
  }

  /// Returns unplayed manually added songs after the current queue index.
  List<Map> _getUnplayedManualSongs() {
    return _queueList
        .skip(_currentQueueIndex >= 0 ? _currentQueueIndex + 1 : 0)
        .where(
          (song) =>
              song['isManuallyAdded'] == true && song['isAutoPicked'] != true,
        )
        .toList();
  }

  void _resetPreloadingState() {
    _autoplayCandidate = null;
    _activePreloadCount = 0;
    _preloadingYtIds.clear();
    _preloadedYtIds.clear();
  }

  @override
  Future<void> setSpeed(double speed) async {
    final active = audioPlayer;
    for (final player in _allPlayers) {
      if (!identical(player, active)) unawaited(player.setSpeed(speed));
    }
    await active.setSpeed(speed);
    _updatePlaybackState();
  }

  @override
  Future<void> seek(Duration position) async {
    if (_forwardRemote('seek', position: position)) return;
    await _seekLocal(position);
  }

  Future<void> _seekLocal(Duration position) async {
    _finishCrossfadeNow();
    try {
      listeningStatsService.recordListeningSessionProgress(
        wasPlaying: audioPlayer.playing,
      );
      final entry = currentSong;
      await audioPlayer.seek(position);
      if (entry != null && identical(entry, currentSong)) {
        _recovery.remember(entry, position);
      }
      unawaited(listeningStatsService.flush());
    } catch (e, stackTrace) {
      logger.log('Error in seek()', error: e, stackTrace: stackTrace);
    }
    _emitSyncEvent('seek');
  }

  @override
  Future<void> fastForward() {
    final target = audioPlayer.position + const Duration(seconds: 15);
    final trackDuration = audioPlayer.duration;
    final clamped = (trackDuration != null && target > trackDuration)
        ? trackDuration
        : target;
    return seek(clamped);
  }

  @override
  Future<void> rewind() {
    final target = audioPlayer.position - const Duration(seconds: 15);
    final clamped = target < Duration.zero ? Duration.zero : target;
    return seek(clamped);
  }

  Future<bool> _resolveOfflineAndSetPaths(Map songData) async {
    try {
      songData['ytid'] ??= songData['id'];
      final ytid = songData['ytid']?.toString();
      if (ytid != null && ytid.isNotEmpty) {
        final offlineSong = getOfflineSongByYtid(ytid);
        if (offlineSong.isNotEmpty) {
          final audioPath = offlineSong['audioPath']?.toString();
          if (audioPath != null && audioPath.isNotEmpty) {
            final f = File(audioPath);
            if (await f.exists()) {
              songData['audioPath'] = audioPath;
              if (offlineSong['artworkPath'] != null) {
                songData['artworkPath'] = offlineSong['artworkPath'];
              }
              return true;
            }
          }
        }
      }
    } catch (e, st) {
      logger.log(
        'Error while checking offline songs',
        error: e,
        stackTrace: st,
      );
    }

    // Fallback: prefer an existing local `audioPath` on the passed song
    // object if the file exists.
    try {
      final path = songData['audioPath']?.toString();
      if (path != null && path.isNotEmpty) {
        final f = File(path);
        if (await f.exists()) return true;
      }
    } catch (_) {}

    return false;
  }

  /// Check if the given transitionId is stale (outdated by a newer request).
  bool _isStaleTransition(int? transitionId) {
    return transitionId != null && transitionId != _currentLoadingTransitionId;
  }

  Future<void> _pauseForTrackChange() => _pausingForTrackChange ??=
      _pausePlayingSources().whenComplete(() => _pausingForTrackChange = null);

  Future<void> _pausePlayingSources() async {
    for (final player in _allPlayers) {
      if (!player.playing) continue;
      listeningStatsService.recordListeningSessionProgress(wasPlaying: true);
      try {
        await player.pause();
      } catch (error) {
        logger.log('Could not pause the previous track', error: error);
        await player.stop();
      }
    }
  }

  Future<bool> playSong(
    Map song, {
    String? mediaId,
    int? transitionId,
    bool playWhenReady = true,
  }) async {
    try {
      if (_isStaleTransition(transitionId)) return false;
      if (isAppBlockedByUpdate.value) {
        logger.log('Playback blocked: app update required');
        return false;
      }

      final songData = cloneMap(song);
      songData['ytid'] ??= songData['id'];

      if (songData['ytid'] == null || songData['ytid'].toString().isEmpty) {
        logger.log('Invalid song data: missing ytid');
        return false;
      }

      _lastError = null;
      if (transitionId == null) _emitLoadingState();
      final ytid = songData['ytid']?.toString();
      Future<List<Map<String, int>>>? sponsorBlockFuture;
      // Locate the stream while the previous source is pausing. The player
      // must still finish pausing before it can load the new source.
      final (_, playback) = await (
        _pauseForTrackChange(),
        _resolvePlaybackSource(
          songData,
          onOnline: () {
            if (sponsorBlockSupport.value &&
                !_syncSessionActive &&
                ytid != null) {
              sponsorBlockFuture = getSkipSegments(ytid);
            }
          },
        ),
      ).wait;

      // Abort if a newer song was requested while we were fetching the stream URL.
      // This is the primary guard against the race condition where a slow streaming
      // load overrides a song the user already switched to.
      if (_isStaleTransition(transitionId)) {
        logger.log(
          'Song load superseded by newer request, aborting: ${songData['ytid']}',
        );
        return false;
      }

      if (playback == null) {
        _lastError = 'Failed to get song URL';
        return false;
      }

      // Offline playback uses locally cached skip segments in buildAudioSource.
      final skipSegments =
          await sponsorBlockFuture ?? const <Map<String, int>>[];

      final audioSource = await buildAudioSource(
        songData,
        playback.songUrl,
        playback.isOffline,
        preloadedSegments: skipSegments,
      );

      // Check again after building the audio source (SponsorBlock fetch can also be slow).
      if (_isStaleTransition(transitionId)) {
        logger.log(
          'Song load superseded after building audio source, aborting: ${songData['ytid']}',
        );
        return false;
      }

      if (audioSource == null) {
        logger.log('Failed to build audio source for ${songData['ytid']}');
        _lastError = 'Failed to build audio source';
        return false;
      }

      return await _setAudioSourceAndPlay(
        songData,
        audioSource,
        playback.isOffline,
        mediaId: mediaId,
        transitionId: transitionId,
        playWhenReady: playWhenReady,
      );
    } catch (e, stackTrace) {
      if (_isStaleTransition(transitionId)) return false;
      logger.log('Error playing song', error: e, stackTrace: stackTrace);
      _lastError = e.toString();
      return false;
    }
  }

  Future<_PlaybackSource?> _resolvePlaybackSource(
    Map songData, {
    void Function()? onOnline,
  }) async {
    final isOffline = await _resolveOfflineAndSetPaths(songData);
    if (!isOffline && offlineMode.value) {
      logger.log(
        'Offline mode enabled and no local file found for ${songData['ytid']}',
      );
      return null;
    }

    if (!isOffline) onOnline?.call();
    final songUrl = await _getPlaybackUrl(songData, isOffline);

    if (songUrl == null || songUrl.isEmpty) {
      if (!isOffline) {
        logger.log('Failed to get song URL for ${songData['ytid']}');
        return null;
      }

      // If offline mode is enabled, do NOT fall back to online streams.
      // This prevents network requests while the user explicitly requested
      // offline-only operation.
      try {
        if (offlineMode.value) {
          logger.log(
            'Offline mode enabled and offline file missing for ${songData['ytid']}. Not falling back to online.',
          );
          return null;
        }
      } catch (_) {
        // If offlineMode isn't accessible, fail rather than fallback to online
        logger.log('Could not check offline mode, failing playback');
        return null;
      }

      logger.log(
        'Offline file missing for ${songData['ytid']}, switching to online',
      );

      onOnline?.call();
      final onlineUrl = await resolveStream(
        songData['ytid'],
        songData['isLive'] ?? false,
      );

      if (onlineUrl == null || onlineUrl.isEmpty) {
        logger.log('Failed to get song URL for ${songData['ytid']}');
        return null;
      }

      return _PlaybackSource(songUrl: onlineUrl, isOffline: false);
    }

    return _PlaybackSource(songUrl: songUrl, isOffline: isOffline);
  }

  Future<String?> _getPlaybackUrl(Map song, bool isOffline) async {
    if (isOffline) {
      return _getOfflineSongUrl(song);
    }

    return resolveStream(song['ytid'], song['isLive'] ?? false);
  }

  Future<String?> _getOfflineSongUrl(Map song) async {
    song['ytid'] ??= song['id'];
    final ytid = song['ytid']?.toString();
    final audioPath = song['audioPath']?.toString();

    if (audioPath != null && audioPath.isNotEmpty) {
      final file = File(audioPath);
      if (await file.exists()) {
        return audioPath;
      }
    }

    if (ytid != null && ytid.isNotEmpty) {
      final dynamicPath = FilePaths.getAudioPath(ytid);
      if (await File(dynamicPath).exists()) {
        song['audioPath'] = dynamicPath;
        return dynamicPath;
      }
    }

    final offlineSong = userOfflineSongs.value.firstWhere(
      (s) => s['ytid'] == song['ytid'],
      orElse: () => <String, dynamic>{},
    );

    if (offlineSong.isNotEmpty && offlineSong['audioPath'] != null) {
      final fallbackPath = offlineSong['audioPath']?.toString();
      if (fallbackPath != null && fallbackPath.isNotEmpty) {
        final fallbackFile = File(fallbackPath);
        if (await fallbackFile.exists()) {
          song['audioPath'] = fallbackPath;
          return fallbackPath;
        }
      }
    }

    logger.log(
      'Offline audio file not found for: ${song['ytid']} ($audioPath)',
    );
    return null;
  }

  Future<bool> _setAudioSourceAndPlay(
    Map song,
    AudioSource audioSource,
    bool isOffline, {
    String? mediaId,
    bool allowOnlineRetry = true,
    int? transitionId,
    bool playWhenReady = true,
  }) async {
    try {
      // Final staleness check before we touch the audio player.
      // If another song was requested between the URL fetch and here, abort.
      if (_isStaleTransition(transitionId)) {
        return false;
      }

      // Snapshot the pre-swap playing state now: by the time we're committed
      // to this transition (below), audioPlayer.playing reflects the new
      // source, not whatever session we're about to finish.
      final wasPlayingBeforeSwap = audioPlayer.playing;

      final player = audioPlayer;
      final canResume =
          mediaId != null &&
          mediaId == _restoredEntryId &&
          audioSource is UriAudioSource &&
          !_syncSessionActive;
      final resumePosition = canResume ? _restoredPosition : null;
      final loadedDuration = await player
          .setAudioSource(audioSource, initialPosition: resumePosition)
          .timeout(_songTransitionTimeout);

      // The newer transition owns both players once this load is superseded.
      if (_isStaleTransition(transitionId) || !identical(player, audioPlayer)) {
        return false;
      }
      final loadedTag = player.sequenceState.currentSource?.tag;
      if (loadedTag is! MediaItem ||
          loadedTag.extras?['ytid']?.toString() != song['ytid']?.toString()) {
        _lastError = 'The player did not load the requested song';
        return false;
      }
      mediaItem.add(
        mediaId == null ? loadedTag : loadedTag.copyWith(id: mediaId),
      );

      _restoredEntryId = null;
      _restoredPosition = null;
      _lastSavedPosition = null;
      if (_hasCurrentQueueIndex) {
        _recovery.remember(
          _queueList[_currentQueueIndex],
          resumePosition ?? Duration.zero,
        );
      }
      final resolvedDuration = loadedDuration ?? audioPlayer.duration;
      if (resolvedDuration != null && _playerSourceMatchesCurrentSong()) {
        _updateCurrentMediaItemWithDuration(
          resolvedDuration,
          preserveLongerKnown: _currentPlayerSourceIsClipped(),
        );
      }

      // Finish the old session and start the new one as one atomic pair, only
      // after every abort path above is cleared. Finishing before the staleness
      // re-check let a stale transition kill a newer transition's session.
      // Do this before awaiting play() so Wrapped starts counting from the
      // first moments of the new track, not after the async handoff.
      listeningStatsService
        ..finishListeningSession(
          countCurrentTick: true,
          wasPlaying: wasPlayingBeforeSwap,
        )
        ..startListeningSession(
          song,
          duration: audioPlayer.duration,
          isPlaying:
              audioPlayer.playing &&
              audioPlayer.processingState == ProcessingState.ready,
        );
      final startPlayback = transitionId == null
          ? playWhenReady
          : _queuePlayWhenReady;
      final playbackRevision = _songTransitionCounter;
      if (startPlayback)
        unawaited(
          player.play().catchError((Object e, StackTrace stackTrace) {
            if (playbackRevision != _songTransitionCounter ||
                !identical(player, audioPlayer)) {
              return;
            }
            logger.log(
              'Error starting playback',
              error: e,
              stackTrace: stackTrace,
            );
            _lastError = e.toString();
          }),
        );
      unawaited(updateRecentlyPlayed(song['ytid'], songFallback: song));

      _updatePlaybackState();

      Future.delayed(const Duration(seconds: 2), _preloadUpcomingSongs);

      return true;
    } catch (e, stackTrace) {
      if (_isStaleTransition(transitionId)) return false;
      logger.log(
        'Error setting audio source',
        error: e,
        stackTrace: stackTrace,
      );

      if (isOffline) {
        // If offline mode is explicitly enabled, do not attempt any online
        // fallback — respect the user's offline-only preference.
        try {
          if (offlineMode.value) {
            return false;
          }
        } catch (_) {
          // If offlineMode isn't accessible, fallthrough to attempt fallback.
        }

        return _attemptOfflineFallback(
          song,
          mediaId: mediaId,
          transitionId: transitionId,
          playWhenReady: playWhenReady,
        );
      }

      if (allowOnlineRetry) {
        if (offlineMode.value) {
          _lastError = e.toString();
          return false;
        }
        return _retryPlayWithFreshUrl(
          song,
          mediaId: mediaId,
          transitionId: transitionId,
          playWhenReady: playWhenReady,
          invalidateCache: true,
        );
      }

      _lastError = e.toString();
      return false;
    }
  }

  Future<bool> _retryPlayWithFreshUrl(
    Map song, {
    String? mediaId,
    int? transitionId,
    bool playWhenReady = true,
    bool invalidateCache = false,
  }) async {
    final songId = (song['ytid'] ?? song['id'])?.toString();
    if (songId == null || songId.isEmpty) return false;

    if (invalidateCache) await invalidateSongStreamCache(songId);

    final freshUrl = await resolveStream(songId, song['isLive'] ?? false);
    if (freshUrl == null || freshUrl.isEmpty) return false;

    final freshSource = await buildAudioSource(song, freshUrl, false);
    if (freshSource == null) return false;

    return _setAudioSourceAndPlay(
      song,
      freshSource,
      false,
      mediaId: mediaId,
      allowOnlineRetry: false,
      transitionId: transitionId,
      playWhenReady: playWhenReady,
    );
  }

  Future<bool> _attemptOfflineFallback(
    Map song, {
    String? mediaId,
    int? transitionId,
    bool playWhenReady = true,
  }) async {
    if (offlineMode.value) return false;
    return _retryPlayWithFreshUrl(
      song,
      mediaId: mediaId,
      transitionId: transitionId,
      playWhenReady: playWhenReady,
    );
  }

  Future<void> playNext(Map song) async {
    await addToQueue(song, playNext: true);
  }

  Future<void> playPlaylistSong({
    Map<dynamic, dynamic>? playlist,
    required int songIndex,
    bool? shuffle,
  }) async {
    try {
      if (playlist != null && playlist['list'] != null) {
        final songs = [
          for (final song in (playlist['list'] as List).whereType<Map>())
            {...song, 'queueSourceTitle':playlist['title']},
        ];
        await addPlaylistToQueue(
          songs,
          replace: true,
          startIndex: songIndex,
          shuffle: shuffle,
        );
        if (!isFollowingRemote &&
            isCurrentSongLoaded &&
            songIndex >= 0 &&
            songIndex < songs.length) {
          final selected = songs[songIndex];
          final selectedId = selected['ytid'] ?? selected['id'];
          if (selectedId != null &&
              currentSong?['ytid']?.toString() == selectedId.toString()) {
            unawaited(HomePlaybackHistory.record(playlist, selected));
          }
        }
      }
    } catch (e, stackTrace) {
      logger.log('Error playing playlist', error: e, stackTrace: stackTrace);
    }
  }

  /// Play a radio stream directly without queue management
  Future<bool> playRadioStream({
    required String id,
    required String name,
    required String streamUrl,
    required String image,
    String? genre,
  }) async {
    try {
      // Create a song-like map for the radio stream
      final radioSong = {
        'id': id,
        'ytid': id, // Use radio ID as ytid for compatibility
        'title': name,
        'artist': genre ?? 'Radio Station',
        'album': 'Live Stream',
        'highResImage': image,
        'lowResImage': image,
        'duration': null, // Radio streams are live
        'isLive': true,
      };

      // Radio cannot be shared in a Listen Together session.
      if (isFollowingRemote) return false;

      _abortCrossfade();
      _lastError = null;
      final wasPlayingBeforeSwap = audioPlayer.playing;
      if (audioPlayer.playing) {
        listeningStatsService.recordListeningSessionProgress(
          wasPlaying: audioPlayer.playing,
        );
        await audioPlayer.pause();
      }

      // Update media item and queue for mini player visibility
      final mediaItem = mapToMediaItem(radioSong);
      this.mediaItem.add(mediaItem);
      queue.add([mediaItem]);

      // Build audio source from stream URL
      final audioSource = await buildAudioSource(
        radioSong,
        streamUrl,
        false, // Radio streams are always online
      );

      if (audioSource == null) {
        logger.log('Failed to build audio source for radio stream: $id');
        _lastError = 'Failed to load radio stream';
        return false;
      }

      // Play the radio stream
      await audioPlayer
          .setAudioSource(audioSource)
          .timeout(_songTransitionTimeout);

      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: wasPlayingBeforeSwap,
      );

      await audioPlayer.play().catchError((Object e, StackTrace stackTrace) {
        logger.log(
          'Error starting radio playback',
          error: e,
          stackTrace: stackTrace,
        );
        _lastError = e.toString();
      });

      _updatePlaybackState();
      return true;
    } catch (e, stackTrace) {
      logger.log(
        'Error playing radio stream',
        error: e,
        stackTrace: stackTrace,
      );
      _lastError = e.toString();
      return false;
    }
  }

  Future<AudioSource?> buildAudioSource(
    Map song,
    String songUrl,
    bool isOffline, {
    List<Map<String, int>>? preloadedSegments,
  }) async {
    try {
      final tag = mapToMediaItem(song);

      if (isOffline) {
        final fileSource = AudioSource.file(songUrl, tag: tag);

        // Clipped sources report clip-relative positions, which would break
        // position sync, so SponsorBlock is off during Listen Together.
        if (sponsorBlockSupport.value && !_syncSessionActive) {
          return _applyOfflineSponsorBlock(fileSource, song['ytid']) ??
              fileSource;
        }

        return fileSource;
      }

      final uri = Uri.parse(songUrl);
      final needsClientHeaders =
          song['isLive'] != true && uri.host.endsWith('googlevideo.com');
      final audioSource = AudioSource.uri(
        uri,
        headers: needsClientHeaders
            ? streamPlaybackHeaders(song['ytid']?.toString())
            : null,
        tag: tag,
      );

      if (!sponsorBlockSupport.value || _syncSessionActive) {
        return audioSource;
      }

      if (preloadedSegments != null) {
        return preloadedSegments.isEmpty
            ? audioSource
            : _buildSkippedAudioSource(audioSource, preloadedSegments);
      }

      final spbAudioSource = await checkIfSponsorBlockIsAvailable(
        audioSource,
        song['ytid'],
      );
      return spbAudioSource ?? audioSource;
    } catch (e, stackTrace) {
      logger.log(
        'Error building audio source',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  AudioSource? _applyOfflineSponsorBlock(
    UriAudioSource audioSource,
    String songId,
  ) {
    final segments = getCachedSponsorBlockSegments(songId);
    if (segments != null) {
      return segments.isEmpty
          ? null
          : _buildSkippedAudioSource(audioSource, segments);
    }
    // Nothing stored yet, e.g. a song downloaded before this existed: look it
    // up now so the next playback of it skips offline too.
    if (!offlineMode.value) unawaited(cacheSponsorBlockSegments(songId));
    return null;
  }

  Future<AudioSource?> checkIfSponsorBlockIsAvailable(
    UriAudioSource audioSource,
    String songId,
  ) async {
    try {
      final segments = await getSkipSegments(songId);
      if (segments.isEmpty) return null;
      return _buildSkippedAudioSource(audioSource, segments);
    } catch (e, stackTrace) {
      logger.log(
        'Error checking sponsor block',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  static AudioSource? _buildSkippedAudioSource(
    UriAudioSource source,
    List<Map<String, int>> segments,
  ) {
    segments.sort((a, b) => (a['start'] ?? 0).compareTo(b['start'] ?? 0));
    final children = <AudioSource>[];
    var lastEnd = 0;
    for (final segment in segments) {
      final start = segment['start'] ?? 0;
      final end = segment['end'] ?? 0;
      if (start > lastEnd) {
        children.add(
          ClippingAudioSource(
            child: source,
            start: Duration(seconds: lastEnd),
            end: Duration(seconds: start),
            tag: source.tag,
          ),
        );
      }
      if (end > lastEnd) lastEnd = end;
    }
    children.add(
      ClippingAudioSource(
        child: source,
        start: Duration(seconds: lastEnd),
        tag: source.tag,
      ),
    );
    if (children.length == 1) return children.first;
    // ignore: deprecated_member_use
    return ConcatenatingAudioSource(children: children);
  }

  Future<void> skipToSong(int newIndex) async {
    try {
      if (newIndex < 0 || newIndex >= _queueList.length) {
        logger.log('Invalid song index: $newIndex');
        return;
      }
      await _playFromQueue(newIndex);
    } catch (e, stackTrace) {
      logger.log('Error skipping to song', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> skipToQueueItem(int index) => skipToSong(index);

  @override
  /// Moves to the next song. [automatic] is true when a song ended or failed
  /// by itself: only then does the Autoplay setting decide whether a similar
  /// song follows. A press of Next always plays one, like Spotify.
  Future<void> skipToNext({
    bool playWhenReady = true,
    bool automatic = false,
  }) async {
    if (_forwardRemote('next')) return;
    try {
      if (_currentQueueIndex < _queueList.length - 1) {
        await _playFromQueue(
          _currentQueueIndex + 1,
          playWhenReady: playWhenReady,
        );
      } else if (repeatNotifier.value == AudioServiceRepeatMode.all &&
          _queueList.isNotEmpty) {
        await _playFromQueue(0, playWhenReady: playWhenReady);
      } else if (automatic
          ? playNextSongAutomatically.value && _currentLoadingIndex == -1
          : _canSuggestNext) {
        await _advanceAutoplay(
          playWhenReady: playWhenReady,
          automatic: automatic,
        );
      } else {
        if (audioPlayer.processingState != ProcessingState.completed) {
          await stop();
        }
      }

      _cleanupOldPreloadedSongs();
    } catch (e, stackTrace) {
      logger.log(
        'Error skipping to next song',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Future<void> skipToPrevious({bool playWhenReady = true}) async {
    if (_forwardRemote('previous')) return;
    try {
      if (_currentQueueIndex > 0) {
        await _playFromQueue(
          _currentQueueIndex - 1,
          playWhenReady: playWhenReady,
        );
      } else if (_historyList.isNotEmpty) {
        final lastSong = cloneMap(_historyList.removeLast());
        _queueList.insert(0, lastSong);
        _currentQueueIndex = 0;
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
        _updateQueueMediaItems();
        await _playFromQueue(0, playWhenReady: playWhenReady);
      }

      _cleanupOldPreloadedSongs();
    } catch (e, stackTrace) {
      logger.log(
        'Error skipping to previous song',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> playAgain() async {
    try {
      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: audioPlayer.playing,
      );
      await audioPlayer.seek(Duration.zero);
      _emitSyncEvent('seek');
      final song = currentSong;
      if (song != null) {
        listeningStatsService.startListeningSession(
          song,
          duration: audioPlayer.duration,
          isPlaying:
              audioPlayer.playing &&
              audioPlayer.processingState == ProcessingState.ready,
        );
        unawaited(updateRecentlyPlayed(song['ytid'], songFallback: song));
      }
    } catch (e, stackTrace) {
      logger.log('Error playing again', error: e, stackTrace: stackTrace);
    }
  }

  void _enableShuffle(
    List<Map> unplayedManualSongs,
    Set<String> manualSongIds,
  ) {
    _originalQueueList
      ..clear()
      ..addAll(cloneMaps(_queueList));
    _rebuildOriginalQueueEntryIndex();

    _shuffleQueueList(unplayedManualSongs, manualSongIds);
  }

  /// Shuffles the whole queue, keeping the current song first and any
  /// unplayed manually added songs right after it.
  void _shuffleQueueList(
    List<Map> unplayedManualSongs,
    Set<String> manualSongIds,
  ) {
    final currentSong = _queueList[_currentQueueIndex];
    final shuffledQueue = shuffleQueueOrder(
      songs: _queueList,
      currentSong: currentSong,
      unplayedManualSongs: unplayedManualSongs,
      manualSongIds: manualSongIds,
      queueEntryIds: _queueEntryIds,
    );
    _queueList
      ..clear()
      ..addAll(shuffledQueue.songs);
    _currentQueueIndex = shuffledQueue.currentIndex;
    _updateQueueMediaItems();
  }

  void _disableShuffle(
    List<Map> unplayedManualSongs,
    Set<String> manualSongIds,
  ) {
    if (_originalQueueList.isEmpty ||
        _currentQueueIndex < 0 ||
        _currentQueueIndex >= _queueList.length)
      return;

    final currentSong = _queueList[_currentQueueIndex];
    final restoredQueue = restoreQueueOrder(
      originalSongs: _originalQueueList,
      currentSong: currentSong,
      unplayedManualSongs: unplayedManualSongs,
      manualSongIds: manualSongIds,
      queueEntryIds: _queueEntryIds,
    );
    _queueList
      ..clear()
      ..addAll(restoredQueue.songs);
    _currentQueueIndex = restoredQueue.currentIndex;

    _originalQueueList.clear();
    _originalQueueEntriesById.clear();
    _updateQueueMediaItems();
  }

  /// Reshuffles the queue on every call. Leaves the saved original order
  /// untouched so turning shuffle mode off still restores it.
  Future<void> shuffleQueue() async {
    try {
      if (_queueList.length < 2 ||
          _currentQueueIndex < 0 ||
          _currentQueueIndex >= _queueList.length) {
        return;
      }

      _hydrateQueueEntryIds();
      final unplayedManualSongs = _getUnplayedManualSongs();
      final manualSongIds = unplayedManualSongs
          .map(_queueEntryIds.ensureId)
          .toSet();
      _shuffleQueueList(unplayedManualSongs, manualSongIds);

      _cleanupOldPreloadedSongs();
      _preloadUpcomingSongs();
      _updatePlaybackState(force: true);
    } catch (e, stackTrace) {
      logger.log('Error shuffling queue', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    try {
      final shuffleEnabled = shuffleMode != AudioServiceShuffleMode.none;
      final wasShuffled = shuffleNotifier.value;

      shuffleNotifier.value = shuffleEnabled;
      unawaited(Hive.box('settings').put('shuffleEnabled', shuffleEnabled));
      await audioPlayer.setShuffleModeEnabled(shuffleEnabled);

      if (_queueList.isEmpty) return;

      // Can't shuffle if current queue index is invalid
      if (!_hasCurrentQueueIndex) return;

      if (shuffleEnabled != wasShuffled) {
        _hydrateQueueEntryIds();
        final (unplayedManualSongs, manualSongIds) = _getManualSongData();

        if (shuffleEnabled) {
          _enableShuffle(unplayedManualSongs, manualSongIds);
        } else {
          _disableShuffle(unplayedManualSongs, manualSongIds);
        }
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error setting shuffle mode',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  (List<Map>, Set<String>) _getManualSongData() {
    final unplayedManualSongs = _getUnplayedManualSongs();
    final manualSongIds = unplayedManualSongs
        .map(_queueEntryIds.ensureId)
        .toSet();
    return (unplayedManualSongs, manualSongIds);
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    try {
      repeatNotifier.value = repeatMode;
      unawaited(Hive.box('settings').put('repeatMode', repeatMode.index));

      // Always set loop mode to off - we handle all repeating through _handleSongCompletion
      // This ensures ProcessingState.completed is always fired for proper song transitions
      await audioPlayer.setLoopMode(LoopMode.off);
    } catch (e, stackTrace) {
      logger.log('Error setting repeat mode', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> setSleepTimer(Duration duration) async {
    try {
      _sleepTimer?.cancel();
      sleepTimerExpired = false;
      sleepTimerNotifier.value = duration;

      _sleepTimer = Timer(duration, () async {
        sleepTimerExpired = true;
        await stop();
        sleepTimerNotifier.value = null;
      });
    } catch (e, stackTrace) {
      logger.log('Error setting sleep timer', error: e, stackTrace: stackTrace);
    }
  }

  void cancelSleepTimer() {
    try {
      _sleepTimer?.cancel();
      _sleepTimer = null;
      sleepTimerExpired = false;
      sleepTimerEndOfSong = false;
      sleepTimerNotifier.value = Duration.zero;
    } catch (e, stackTrace) {
      logger.log(
        'Error canceling sleep timer',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> setSleepTimerEndOfSong() async {
    try {
      _sleepTimer?.cancel();
      sleepTimerExpired = false;
      sleepTimerEndOfSong = true;
      sleepTimerNotifier.value = const Duration(milliseconds: -1);
    } catch (e, stackTrace) {
      logger.log(
        'Error setting sleep timer end of song',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Listen Together
  //
  // The handler only provides hooks; ListenTogetherService owns the session.
  // Outside a session every hook below is a no-op.
  // ---------------------------------------------------------------------------

  /// Sends a guest's action to the host. Returns true when it was forwarded,
  /// in which case it must not also be applied locally.
  bool _forwardRemote(String type, {Duration? position, Map? song}) {
    final sink = _remoteCommandSink;
    if (sink == null) return false;
    try {
      sink(type, position: position, song: song);
    } catch (e, stackTrace) {
      logger.log(
        'Error forwarding remote command',
        error: e,
        stackTrace: stackTrace,
      );
    }
    return true;
  }

  void _emitSyncEvent(String event) {
    if (_syncSessionActive && !_syncEventsController.isClosed) {
      _syncEventsController.add(event);
    }
  }

  /// Starts session mode. Pass [followerCommandSink] for a guest.
  Future<void> beginSyncSession({
    RemoteCommandSink? followerCommandSink,
    void Function()? onFollowerStopped,
  }) async {
    _abortCrossfade();
    _syncSessionActive = true;
    _remoteCommandSink = followerCommandSink;
    _onRemoteFollowerStopped = onFollowerStopped;

    // Host: a SponsorBlock-clipped song reports clip-relative positions, so
    // reload it unclipped at the same point in the track.
    if (followerCommandSink == null) {
      final source = audioPlayer.audioSource;
      // ignore: deprecated_member_use
      if (source is ConcatenatingAudioSource || source is ClippingAudioSource) {
        await _reloadCurrentSongUnclipped();
      }
    }
  }

  void endSyncSession() {
    _syncSessionActive = false;
    _remoteCommandSink = null;
    _onRemoteFollowerStopped = null;
  }

  Future<void> _reloadCurrentSongUnclipped() async {
    if (!_hasCurrentQueueIndex) return;
    try {
      final clip = audioPlayer.sequenceState.currentSource;
      final clipStart = clip is ClippingAudioSource
          ? clip.start ?? Duration.zero
          : Duration.zero;
      final absolutePosition = clipStart + audioPlayer.position;
      final wasPlaying = audioPlayer.playing;
      await _playFromQueue(
        _currentQueueIndex,
        playWhenReady: wasPlaying,
        fromSync: true,
      );
      if (isCurrentSongLoaded) {
        await audioPlayer.seek(absolutePosition);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error reloading song for Listen Together',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// Guest: replaces the queue with the host's song and loads it paused.
  /// Returns whether it is loaded and ready to be positioned.
  Future<bool> syncLoadSong(Map song, {bool playWhenReady = false}) async {
    final ytid = song['ytid']?.toString();
    if (ytid == null || ytid.isEmpty) return false;
    try {
      _queueList.clear();
      _originalQueueList.clear();
      _originalQueueEntriesById.clear();
      _queueList.add(_queueEntryIds.createSong(song));
      _currentQueueIndex = 0;
      _currentLoadingIndex = -1;
      _currentLoadingTransitionId = -1;
      _resetPreloadingState();
      _updateQueueMediaItems(publishCurrentItem: false);
      await _playFromQueue(0, playWhenReady: playWhenReady, fromSync: true);
      return isCurrentSongLoaded && currentSong?['ytid']?.toString() == ytid;
    } catch (e, stackTrace) {
      logger.log(
        'Error loading Listen Together song',
        error: e,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  /// Guest-side playback control used by the session (never forwarded).
  Future<void> syncPlay() async {
    // With nothing loaded, play() would start the last-played song and ask
    // the host to switch to it. The session loads the host's song instead.
    if (audioPlayer.audioSource == null) return;
    await _playLocal();
  }

  Future<void> syncPause() => _pauseLocal();
  Future<void> syncSeek(Duration position) => _seekLocal(position);

  // ---------------------------------------------------------------------------
  // Crossfade
  //
  // Flow: ~15s before the fade point the next queue song is loaded (paused,
  // silent) into the standby player. At the fade point the standby player
  // starts, becomes the active player (queue index, media item, stats and
  // all streams switch to it at once) and the volumes are ramped. When the
  // ramp ends the old player is stopped. If anything is not ready in time
  // the crossfade is simply skipped and the normal song-completion path
  // runs exactly as it does with crossfade off.
  // ---------------------------------------------------------------------------

  void _stopQuietly(AudioPlayer player) {
    unawaited(
      player.stop().catchError((Object e, StackTrace stackTrace) {
        logger.log(
          'Error stopping secondary player',
          error: e,
          stackTrace: stackTrace,
        );
      }),
    );
  }

  void _onCrossfadeSettingChanged() {
    if (crossfadeSeconds.value <= 0) {
      _cancelCrossfadePreparation();
    }
  }

  /// Ends a running crossfade and drops any pre-loaded next song.
  void _abortCrossfade() {
    _finishCrossfadeNow();
    _cancelCrossfadePreparation();
  }

  /// Completes a running fade immediately: the incoming (now active) song
  /// keeps playing at full volume and the outgoing song is stopped.
  void _finishCrossfadeNow() {
    _crossfadeRampTimer?.cancel();
    _crossfadeRampTimer = null;
    final outgoing = _fadingOutPlayer;
    if (outgoing == null) return;
    _fadingOutPlayer = null;
    if (!identical(outgoing, audioPlayer)) {
      _stopQuietly(outgoing);
    }
    unawaited(audioPlayer.setVolume(_userVolume.value));
  }

  void _cancelCrossfadePreparation() {
    final hadWork = _crossfadePrepKey != null || _preparedCrossfade != null;
    _crossfadeToken++;
    _crossfadePrepKey = null;
    _preparedCrossfade = null;
    if (!hadWork) return;
    final standby = _standbyPlayer;
    if (!identical(standby, _fadingOutPlayer)) {
      _stopQuietly(standby);
    }
  }

  /// The queue entry a crossfade would move to right now, or null when a
  /// crossfade must not happen (the normal transition is used instead).
  _CrossfadeTarget? _crossfadeTarget() {
    if (!audioPlayer.playing ||
        audioPlayer.processingState != ProcessingState.ready) {
      return null;
    }
    if (_currentLoadingIndex >= 0 || _completionEventPending) return null;
    // Guests load each song fresh, so crossfade is off during Listen Together.
    if (_syncSessionActive) return null;
    if (sleepTimerEndOfSong || sleepTimerExpired) return null;
    if (isAppBlockedByUpdate.value) return null;
    if (repeatNotifier.value == AudioServiceRepeatMode.one) return null;
    if (!_hasCurrentQueueIndex) return null;
    // Also excludes radio streams, which are not part of the queue.
    if (!_playerSourceMatchesCurrentSong()) return null;

    final current = _queueList[_currentQueueIndex];
    if (current['isLive'] == true) return null;

    // SponsorBlock splits a song into clips: only fade on the last clip.
    final sequenceState = audioPlayer.sequenceState;
    final clipCount = sequenceState.sequence.length;
    if (clipCount > 1 && sequenceState.currentIndex != clipCount - 1) {
      return null;
    }

    final int nextIndex;
    if (_currentQueueIndex < _queueList.length - 1) {
      nextIndex = _currentQueueIndex + 1;
    } else if (repeatNotifier.value == AudioServiceRepeatMode.all &&
        _queueList.length > 1) {
      nextIndex = 0;
    } else {
      return null;
    }

    final next = _queueList[nextIndex];
    if (next['isLive'] == true) return null;
    next['ytid'] ??= next['id'];
    final nextYtid = next['ytid']?.toString();
    if (nextYtid == null || nextYtid.isEmpty) return null;

    final currentId = _queueEntryIds.ensureId(current);
    final nextId = _queueEntryIds.ensureId(next);
    return _CrossfadeTarget(
      index: nextIndex,
      key: '$currentId>$nextId',
      song: next,
    );
  }

  void _onCrossfadePositionTick(Duration position) {
    try {
      final fadeSeconds = crossfadeSeconds.value;
      if (fadeSeconds <= 0 || !isMobilePlatform) {
        if (_crossfadePrepKey != null) _cancelCrossfadePreparation();
        return;
      }
      if (_fadingOutPlayer != null) return;

      // A short pause or buffering hiccup is not a reason to throw away the
      // pre-loaded next song: just wait for playback to resume.
      final player = audioPlayer;
      if (!player.playing || player.processingState != ProcessingState.ready) {
        return;
      }

      final target = _crossfadeTarget();
      final duration = audioPlayer.duration;
      final fade = Duration(seconds: fadeSeconds);
      if (target == null ||
          duration == null ||
          duration < fade + _crossfadeLeadTime) {
        if (_crossfadePrepKey != null) _cancelCrossfadePreparation();
        return;
      }

      final remaining = duration - position;

      if (target.key != _crossfadePrepKey) {
        if (remaining <= fade + _crossfadeLeadTime &&
            remaining > _crossfadeMinPrepWindow) {
          _startCrossfadePreparation(target);
        }
        return;
      }

      final prepared = _preparedCrossfade;
      if (prepared == null || prepared.key != target.key) {
        return; // Still loading, or loading failed: normal transition.
      }

      if (remaining <= fade) {
        final effectiveFade = remaining < fade ? remaining : fade;
        // Too late for an audible fade: let the normal completion run.
        if (effectiveFade < _crossfadeMinFade) return;
        _startCrossfade(prepared, target, effectiveFade);
      }
    } catch (e, stackTrace) {
      logger.log('Crossfade tick error', error: e, stackTrace: stackTrace);
    }
  }

  void _startCrossfadePreparation(_CrossfadeTarget target) {
    _cancelCrossfadePreparation();
    final token = ++_crossfadeToken;
    _crossfadePrepKey = target.key;
    unawaited(_prepareCrossfade(target, token));
  }

  Future<void> _prepareCrossfade(_CrossfadeTarget target, int token) async {
    final standby = _standbyPlayer;
    try {
      final songData = cloneMap(target.song);
      final playback = await _resolvePlaybackSource(songData);
      if (token != _crossfadeToken) return;
      if (playback == null) {
        logger.log('Crossfade: no stream for ${songData['ytid']}, skipping');
        return;
      }

      final source = await buildAudioSource(
        songData,
        playback.songUrl,
        playback.isOffline,
      );
      if (token != _crossfadeToken) return;
      if (source == null) {
        logger.log('Crossfade: could not build source, skipping');
        return;
      }

      // Everything below touches the standby player, so it only runs while
      // this preparation is still current (checked synchronously above).
      unawaited(standby.setVolume(0));
      unawaited(standby.setSpeed(audioPlayer.speed));
      unawaited(standby.setLoopMode(LoopMode.off));
      unawaited(standby.setShuffleModeEnabled(shuffleNotifier.value));
      await standby.setAudioSource(source).timeout(_crossfadeLoadTimeout);
      if (token != _crossfadeToken) return;

      final equalizer = _equalizers[standby];
      if (equalizer != null && !_configuredEqualizers.contains(equalizer)) {
        await _applySavedEqualizerSettings(equalizer);
        if (token != _crossfadeToken) return;
      }

      _preparedCrossfade = _PreparedCrossfade(
        token: token,
        key: target.key,
        player: standby,
        song: songData,
      );
    } catch (e, stackTrace) {
      if (token != _crossfadeToken) return; // Cancelled meanwhile.
      // Keep _crossfadePrepKey so this pair is not retried; the normal
      // transition handles it.
      logger.log(
        'Crossfade preparation failed, using normal transition',
        error: e,
        stackTrace: stackTrace,
      );
      _stopQuietly(standby);
    }
  }

  void _startCrossfade(
    _PreparedCrossfade prepared,
    _CrossfadeTarget target,
    Duration fade,
  ) {
    final incoming = prepared.player;
    final outgoing = audioPlayer;
    if (prepared.token != _crossfadeToken ||
        identical(incoming, outgoing) ||
        incoming.audioSource == null ||
        incoming.processingState == ProcessingState.idle ||
        incoming.processingState == ProcessingState.completed) {
      logger.log('Crossfade: prepared player not usable, skipping');
      _cancelCrossfadePreparation();
      // Block retrying this pair; the normal transition takes over.
      _crossfadePrepKey = target.key;
      return;
    }

    // From here on everything runs synchronously, so no user action can
    // interleave with the hand-over.
    _crossfadeToken++;
    _crossfadePrepKey = null;
    _preparedCrossfade = null;
    _fadingOutPlayer = outgoing;

    // Close out the outgoing song like a normal completion would.
    listeningStatsService.finishListeningSession(
      countCurrentTick: true,
      wasPlaying: true,
    );
    if (_hasCurrentQueueIndex) {
      _addToHistory(_queueList[_currentQueueIndex]);
    }

    _songTransitionCounter++;
    _bufferWatch?.cancel();
    _recovery.reset();
    _lastError = null;
    _lastSavedPosition = null;
    _currentQueueIndex = target.index;
    mediaItem.add(_getMediaItemForQueue(_queueList[target.index]));

    unawaited(incoming.setVolume(0));
    unawaited(incoming.setSpeed(outgoing.speed));
    _activePlayer.add(incoming);
    unawaited(
      incoming.play().catchError((Object e, StackTrace stackTrace) {
        logger.log(
          'Error starting crossfade playback',
          error: e,
          stackTrace: stackTrace,
        );
        _lastError = e.toString();
      }),
    );

    final incomingDuration = incoming.duration;
    if (incomingDuration != null && _playerSourceMatchesCurrentSong()) {
      _updateCurrentMediaItemWithDuration(
        incomingDuration,
        preserveLongerKnown: _currentPlayerSourceIsClipped(),
      );
    }

    final song = prepared.song;
    listeningStatsService.startListeningSession(
      song,
      duration: incoming.duration,
      isPlaying:
          incoming.playing && incoming.processingState == ProcessingState.ready,
    );
    unawaited(updateRecentlyPlayed(song['ytid'], songFallback: song));

    _consecutiveErrors = 0;
    _updatePlaybackState(force: true);
    _preloadUpcomingSongs();
    _cleanupOldPreloadedSongs();
    unawaited(_ensureEqualizerConfigured());

    final stopwatch = Stopwatch()..start();
    final fadeMs = fade.inMilliseconds;
    _crossfadeRampTimer?.cancel();
    _crossfadeRampTimer = Timer.periodic(_crossfadeTick, (timer) {
      if (!identical(_fadingOutPlayer, outgoing)) {
        timer.cancel();
        return;
      }
      // Paused (by the user, a call, unplugged headphones...) or replaced:
      // end the fade instead of resuming two songs later.
      if (!identical(audioPlayer, incoming) || !incoming.playing) {
        _finishCrossfadeNow();
        return;
      }
      final t = (stopwatch.elapsedMilliseconds / fadeMs).clamp(0.0, 1.0);
      final volume = _userVolume.value;
      // Equal-power curve keeps loudness steady through the middle.
      unawaited(incoming.setVolume(volume * math.sin(t * math.pi / 2)));
      unawaited(outgoing.setVolume(volume * math.cos(t * math.pi / 2)));
      if (t >= 1.0) {
        _finishCrossfadeNow();
      }
    });
  }

  @override
  Future<void> customAction(String name, [Map<String, dynamic>? extras]) async {
    try {
      switch (name) {
        case 'clearQueue':
          clearQueue();
          break;
        case 'addToQueue':
          if (extras?['song'] != null) {
            await addToQueue(
              extras!['song'] as Map,
              playNext: extras['playNext'] ?? false,
            );
          }
          break;
        case 'removeFromQueue':
          if (extras?['index'] != null) {
            await removeFromQueue(extras!['index'] as int);
          }
          break;
        case 'reorderQueue':
          if (extras?['oldIndex'] != null && extras?['newIndex'] != null) {
            await reorderQueue(
              extras!['oldIndex'] as int,
              extras['newIndex'] as int,
            );
          }
          break;
        default:
          await super.customAction(name, extras);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error in customAction: $name',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }
}

class _PlaybackSource {
  const _PlaybackSource({required this.songUrl, required this.isOffline});

  final String songUrl;
  final bool isOffline;
}

class _CrossfadeTarget {
  const _CrossfadeTarget({
    required this.index,
    required this.key,
    required this.song,
  });

  final int index;

  /// "currentEntryId>nextEntryId": changes whenever the queue order does.
  final String key;
  final Map song;
}

class _PreparedCrossfade {
  const _PreparedCrossfade({
    required this.token,
    required this.key,
    required this.player,
    required this.song,
  });

  final int token;
  final String key;
  final AudioPlayer player;
  final Map song;
}
