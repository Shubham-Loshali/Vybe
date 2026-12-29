import 'package:audio_service/audio_service.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rxdart/rxdart.dart';
import 'package:vybe/main.dart';
import 'package:vybe/models/full_player_state.dart';
import 'package:vybe/models/position_data.dart';
import 'package:vybe/screens/listen_together_page.dart';
import 'package:vybe/screens/now_playing_page.dart';
import 'package:vybe/services/listen_together_service.dart';
import 'package:vybe/utilities/artwork_color_extractor.dart';
import 'package:vybe/utilities/player_colors.dart';
import 'package:vybe/widgets/marquee.dart';
import 'package:vybe/widgets/player_item.dart';
import 'package:vybe/widgets/song_artwork.dart';
import 'package:vybe/widgets/spotify_connect_sheet.dart';

class MiniPlayer extends StatefulWidget {
  const MiniPlayer({super.key});

  static const double playerHeight = 72;
  static const double _borderRadius = 8;
  static const double _artworkSize = 52;
  static const double _artworkRadius = 6;

  @override
  State<MiniPlayer> createState() => _MiniPlayerState();
}

class _MiniPlayerState extends State<MiniPlayer> {
  late final _items = watchPlayerItem(audioHandler);
  // Clearing the player detaches its controls. Recreate the combined stream
  // from current values on each attachment, including after a failed load.
  late final Stream<FullPlayerState> _fullPlayerStateStream = Rx.defer(
    () => Rx.combineLatest3(
      audioHandler.playbackStateStream.startWith(
        audioHandler.playbackState.value,
      ),
      audioHandler.queue.distinct(),
      audioHandler.positionDataStream.startWith(
        audioHandler.currentPositionData,
      ),
      (PlaybackState state, List<MediaItem> queue, PositionData pos) =>
          FullPlayerState(playbackState: state, queue: queue, position: pos),
    ).throttleTime(const Duration(milliseconds: 120), trailing: true),
    reusable: true,
  );

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return AnimatedSize(
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
      child: StreamBuilder<PlayerItem>(
        stream: _items,
        initialData: playerItem(audioHandler),
        builder: (context, mediaSnapshot) {
          final metadata = mediaSnapshot.data?.item;
          if (metadata == null) return const SizedBox.shrink();

          return StreamBuilder<FullPlayerState>(
            stream: _fullPlayerStateStream,
            builder: (context, stateSnapshot) {
              final state =
                  stateSnapshot.data ??
                  FullPlayerState(
                    playbackState: audioHandler.playbackState.value,
                    queue: audioHandler.queue.value,
                    position: audioHandler.currentPositionData,
                  );

              // Includes autoplay, so a single searched song can still skip
              // ahead to a similar one.
              final hasNext = audioHandler.canSkipToNext;

              return _MiniPlayerBody(
                colorScheme: colorScheme,
                metadata: metadata,
                state: state,
                hasNext: hasNext,
                pending: mediaSnapshot.data!.pending,
              );
            },
          );
        },
      ),
    );
  }
}

class _MiniPlayerBody extends StatefulWidget {
  const _MiniPlayerBody({
    required this.colorScheme,
    required this.metadata,
    required this.state,
    required this.hasNext,
    required this.pending,
  });

  final ColorScheme colorScheme;
  final MediaItem metadata;
  final FullPlayerState state;
  final bool hasNext;
  final bool pending;

  @override
  State<_MiniPlayerBody> createState() => _MiniPlayerBodyState();
}

class _MiniPlayerBodyState extends State<_MiniPlayerBody>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animationController;
  late final Animation<double> _scaleAnimation;
  Color? _tint;
  String? _tintArtwork;

  void _updateTint() {
    final uri = widget.metadata.artUri?.toString();
    if (uri == _tintArtwork) return;
    _tintArtwork = uri;
    _tint = null;
    if (uri == null) return;
    ArtworkColorExtractor.extractDominantColor(uri).then((color) {
      if (mounted && _tintArtwork == uri) setState(() => _tint = color);
    });
  }

  @override
  void didUpdateWidget(covariant _MiniPlayerBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updateTint();
  }

  @override
  void initState() {
    super.initState();
    _updateTint();
    _animationController = AnimationController(
      duration: const Duration(milliseconds: 100),
      vsync: this,
    );
    _scaleAnimation = Tween<double>(begin: 1, end: 0.98).animate(
      CurvedAnimation(parent: _animationController, curve: Curves.easeInOut),
    );
  }

  @override
  void dispose() {
    _animationController.dispose();
    super.dispose();
  }

  static const double _dragThresholdForNavigation = 10;

  void _handleVerticalDrag(DragUpdateDetails details) {
    if ((details.primaryDelta ?? 0) < -_dragThresholdForNavigation) {
      _navigateToNowPlaying();
    }
  }

  bool _openingPlayer = false;
  Future<void> _navigateToNowPlaying() async {
    if (_openingPlayer) return;
    _openingPlayer = true;
    try {
      await Navigator.of(context).push(_createSlideTransition());
    } finally {
      _openingPlayer = false;
    }
  }

  PageRoute<void> _createSlideTransition() {
    return PageRouteBuilder<void>(
      pageBuilder: (context, animation, _) => const NowPlayingPage(),
      reverseTransitionDuration: const Duration(milliseconds: 250),
      transitionsBuilder: (context, animation, secondaryAnimation, child) {
        final tween = Tween(
          begin: const Offset(0, 1),
          end: Offset.zero,
        ).chain(CurveTween(curve: Curves.easeInOut));
        return SlideTransition(position: animation.drive(tween), child: child);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = widget.colorScheme;
    final metadata = widget.metadata;
    final state = widget.state;

    final totalDuration = state.position.duration > Duration.zero
        ? state.position.duration
        : (metadata.duration ?? Duration.zero);
    final progress = totalDuration.inMilliseconds == 0
        ? 0.0
        : (state.position.position.inMilliseconds /
                  totalDuration.inMilliseconds)
              .clamp(0.0, 1.0);

    return ValueListenableBuilder<ListenTogetherSession?>(
      valueListenable: ListenTogetherService.instance.session,
      builder: (context, session, _) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (session != null) ...[
              _SpotifyJamPill(session: session),
              const SizedBox(height: 4),
            ],
            AnimatedBuilder(
              animation: _scaleAnimation,
              builder: (context, child) {
                return Transform.scale(
                  scale: _scaleAnimation.value,
                  child: GestureDetector(
                    onTapDown: (_) => _animationController.forward(),
                    onTapUp: (_) => _animationController.reverse(),
                    onTapCancel: () => _animationController.reverse(),
                    onVerticalDragUpdate: _handleVerticalDrag,
                    onTap: _navigateToNowPlaying,
                    child: Container(
                      height: MiniPlayer.playerHeight,
                      decoration: BoxDecoration(
                        color: session != null
                            ? const Color(0xFF430D34)
                            : miniPlayerSurface(
                                _tint ?? colorScheme.surfaceContainerHigh,
                              ),
                        borderRadius: BorderRadius.circular(
                          MiniPlayer._borderRadius,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.35),
                            blurRadius: 10,
                            offset: const Offset(0, 3),
                          ),
                        ],
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(
                          MiniPlayer._borderRadius,
                        ),
                        child: Stack(
                          alignment: Alignment.bottomCenter,
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                              child: Row(
                                children: [
                                  _ArtworkWidget(metadata: metadata),
                                  Expanded(
                                    child: KeyedSubtree(
                                      key: ValueKey(
                                        '${metadata.extras?['ytid']}|${metadata.title}|${metadata.artist}',
                                      ),
                                      child: _MetadataWidget(
                                        title: metadata.title,
                                        artist: metadata.artist,
                                        colorScheme: colorScheme,
                                      ),
                                    ),
                                  ),
                                  _ControlsWidget(
                                    colorScheme: colorScheme,
                                    playbackState: state.playbackState,
                                    hasNext: widget.hasNext,
                                    progress: progress,
                                  ),
                                ],
                              ),
                            ),
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              child: LinearProgressIndicator(
                                value: widget.pending ? null : progress,
                                minHeight: 2.5,
                                backgroundColor: Colors.white.withValues(
                                  alpha: 0.2,
                                ),
                                valueColor: const AlwaysStoppedAnimation<Color>(
                                  Colors.white,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ],
        );
      },
    );
  }
}

class _ArtworkWidget extends StatelessWidget {
  const _ArtworkWidget({required this.metadata});
  final MediaItem metadata;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 12),
      child: Hero(
        tag: 'now_playing_artwork',
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(MiniPlayer._artworkRadius),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.1),
                blurRadius: 4,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: SongArtworkWidget(
            metadata: metadata,
            size: MiniPlayer._artworkSize,
            errorWidgetIconSize: 24,
            borderRadius: MiniPlayer._artworkRadius,
          ),
        ),
      ),
    );
  }
}

class _MetadataWidget extends StatelessWidget {
  const _MetadataWidget({
    required this.title,
    required this.artist,
    required this.colorScheme,
  });

  final String title;
  final String? artist;
  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MarqueeWidget(
            manualScrollEnabled: false,
            animationDuration: const Duration(seconds: 8),
            backDuration: const Duration(seconds: 2),
            pauseDuration: const Duration(seconds: 2),
            child: Text(
              title,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                letterSpacing: 0,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (artist != null && artist!.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              artist!,
              style: const TextStyle(
                color: Color(0xFFD9D9D9),
                fontSize: 12,
                fontWeight: FontWeight.w400,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ],
      ),
    );
  }
}

class _ControlsWidget extends StatelessWidget {
  const _ControlsWidget({
    required this.colorScheme,
    required this.playbackState,
    required this.hasNext,
    required this.progress,
  });

  final ColorScheme colorScheme;
  final PlaybackState playbackState;
  final bool hasNext;
  final double progress;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ValueListenableBuilder<ListenTogetherSession?>(
          valueListenable: ListenTogetherService.instance.session,
          builder: (context, session, _) {
            final inSession = session != null;
            return IconButton(
              tooltip: inSession ? 'In Jam: ${session.code}' : 'Connect & Jam',
              onPressed: () => showSpotifyConnectSheet(context),
              splashColor: Colors.transparent,
              highlightColor: Colors.transparent,
              icon: Icon(
                FluentIcons.phone_desktop_24_regular,
                color: inSession ? const Color(0xFF1DB954) : Colors.white70,
                size: 20,
              ),
              visualDensity: VisualDensity.compact,
            );
          },
        ),
        _CircularPlayButton(
          colorScheme: colorScheme,
          playbackState: playbackState,
          progress: progress,
        ),
        if (hasNext) ...[
          IconButton(
            onPressed: audioHandler.skipToNext,
            splashColor: Colors.transparent,
            highlightColor: Colors.transparent,
            icon: const Icon(
              FluentIcons.next_24_filled,
              color: Colors.white,
              size: 24,
            ),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ],
    );
  }
}

class _SpotifyJamPill extends StatelessWidget {
  const _SpotifyJamPill({required this.session});

  final ListenTogetherSession session;

  @override
  Widget build(BuildContext context) {
    final host = session.hostName.trim();
    final initial = host.isNotEmpty ? host.characters.first.toUpperCase() : '?';

    return GestureDetector(
      onTap: () => openListenTogetherPage(context),
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: const Color(0xFF5D1248),
          borderRadius: BorderRadius.circular(MiniPlayer._borderRadius),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.3),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '${session.hostName}’s Jam',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.2,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 8),
            Container(
              width: 22,
              height: 22,
              decoration: const BoxDecoration(
                color: Color(0xFFFFB4D6),
                shape: BoxShape.circle,
              ),
              alignment: Alignment.center,
              child: Text(
                initial,
                style: const TextStyle(
                  color: Color(0xFF4C0838),
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CircularPlayButton extends StatelessWidget {
  const _CircularPlayButton({
    required this.colorScheme,
    required this.playbackState,
    required this.progress,
  });

  final ColorScheme colorScheme;
  final PlaybackState playbackState;
  final double progress;

  @override
  Widget build(BuildContext context) {
    // No spinner while loading: the loading state already says whether the
    // song is about to play, so show pause right away, like Spotify.
    final isPlaying = playbackState.playing;
    final isCompleted =
        playbackState.processingState == AudioProcessingState.completed;

    return IconButton(
      onPressed: isCompleted
          ? () => audioHandler.playAgain()
          : (isPlaying ? audioHandler.pause : audioHandler.play),
      splashColor: Colors.transparent,
      highlightColor: Colors.transparent,
      icon: Icon(
        isCompleted
            ? FluentIcons.arrow_counterclockwise_24_filled
            : (isPlaying
                  ? FluentIcons.pause_24_filled
                  : FluentIcons.play_24_filled),
        color: Colors.white,
        size: 26,
      ),
      visualDensity: VisualDensity.compact,
    );
  }
}
