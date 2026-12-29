import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vybe/extensions/l10n.dart';
import 'package:vybe/main.dart';
import 'package:vybe/screens/listen_together_page.dart';
import 'package:vybe/services/playlists_manager.dart';
import 'package:vybe/utilities/artwork_color_extractor.dart';
import 'package:vybe/utilities/collaborative_playlist_dialogs.dart';
import 'package:vybe/utilities/flutter_toast.dart';
import 'package:vybe/utilities/mediaitem.dart';
import 'package:vybe/widgets/media_actions_sheet.dart';
import 'package:vybe/widgets/now_playing/bottom_actions_row.dart';
import 'package:vybe/widgets/now_playing/now_playing_controls.dart';
import 'package:vybe/widgets/now_playing/spotify_bottom_row.dart';
import 'package:vybe/widgets/now_playing/spotify_lyrics_card.dart';
import 'package:vybe/widgets/player_item.dart';
import 'package:vybe/widgets/queue_list_view.dart';
import 'package:vybe/widgets/song_actions_sheet.dart';
import 'package:vybe/widgets/song_artwork.dart';

class NowPlayingPage extends StatefulWidget {
  const NowPlayingPage({super.key});

  @override
  State<NowPlayingPage> createState() => _NowPlayingPageState();
}

class _NowPlayingPageState extends State<NowPlayingPage> {
  Color _dominantColor = ArtworkColorExtractor.defaultGradientColor;
  String? _lastArtworkUri;
  late final _items = watchPlayerItem(audioHandler);

  void _updateDominantColor(String? artworkUri) {
    if (artworkUri == _lastArtworkUri) return;
    _lastArtworkUri = artworkUri;
    if (artworkUri == null) {
      _dominantColor = ArtworkColorExtractor.defaultGradientColor;
      return;
    }
    ArtworkColorExtractor.extractDominantColor(artworkUri).then((color) {
      if (mounted && _lastArtworkUri == artworkUri && color != _dominantColor) {
        setState(() => _dominantColor = color);
      }
    });
  }

  void _openSongOptionsSheet(BuildContext context, MediaItem metadata) {
    showSongActions(
      context,
      song: mediaItemToMap(metadata),
      item: metadata,
      fromPlayer: true,
      extraActions: [
        MediaActionRow(
          FluentIcons.timer_24_regular,
          context.l10n!.sleepTimer,
          () => showSleepTimerDialog(context),
        ),
        MediaActionRow(
          FluentIcons.phone_desktop_24_regular,
          'Listen Together (Jam)',
          () => openListenTogetherPage(context),
          highlight: true,
        ),
        MediaActionRow(
          FluentIcons.person_add_24_regular,
          'Invite Playlist Collaborators',
          () => _inviteCollaborators(context),
        ),
        MediaActionRow(FluentIcons.copy_24_regular, 'Copy song info', () async {
          final artist = metadata.artist?.trim() ?? '';
          final text = artist.isEmpty
              ? metadata.title
              : '$artist - ${metadata.title}';
          await Clipboard.setData(ClipboardData(text: text));
          if (context.mounted) showToast(context, context.l10n!.songInfoCopied);
        }),
      ],
    );
  }

  void _inviteCollaborators(BuildContext context) {
    final collabPlaylists = userCustomPlaylists.value
        .where((p) => p['isCollaborative'] == true)
        .toList();
    if (collabPlaylists.length == 1) {
      showCollaborativePlaylistShareDialog(context, collabPlaylists.first);
    } else if (collabPlaylists.isNotEmpty) {
      showModalBottomSheet(
        context: context,
        backgroundColor: const Color(0xFF242424),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (bCtx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text(
                  'Select Collaborative Playlist',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 16,
                  ),
                ),
              ),
              ...collabPlaylists.map(
                (p) => ListTile(
                  leading: const Icon(
                    FluentIcons.people_team_24_filled,
                    color: Color(0xFF1DB954),
                  ),
                  title: Text(
                    p['title']?.toString() ?? 'Playlist',
                    style: const TextStyle(color: Colors.white),
                  ),
                  onTap: () {
                    Navigator.pop(bCtx);
                    showCollaborativePlaylistShareDialog(context, p);
                  },
                ),
              ),
            ],
          ),
        ),
      );
    } else {
      showJoinCollaborativePlaylistDialog(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final isLargeScreen = size.width > 800 && size.height > 600;
    final screenWidth = size.width;
    final baseIconSize = screenWidth < 360
        ? 36.0
        : screenWidth < 400
        ? 40.0
        : 44.0;
    final miniIconSize = screenWidth < 360 ? 18.0 : 22.0;

    return StreamBuilder<PlayerItem>(
      stream: _items,
      initialData: playerItem(audioHandler),
      builder: (context, snapshot) {
        final metadata = snapshot.data?.item;
        if (metadata != null) {
          _updateDominantColor(metadata.artUri?.toString());
        }

        return Scaffold(
          backgroundColor: const Color(0xFF121212),
          body: AnimatedContainer(
            duration: const Duration(milliseconds: 600),
            curve: Curves.easeOutCubic,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  _dominantColor,
                  Color.alphaBlend(
                    _dominantColor.withValues(alpha: 0.35),
                    const Color(0xFF121212),
                  ),
                  const Color(0xFF121212),
                ],
                stops: const [0.0, 0.45, 1.0],
              ),
            ),
            child: SafeArea(
              child: metadata == null
                  ? _emptyPlayer(context)
                  : Column(
                      children: [
                        _buildAppBar(context, metadata),
                        Expanded(
                          child: isLargeScreen
                              ? _DesktopLayout(
                                  metadata: metadata,
                                  pending: snapshot.data!.pending,
                                  size: size,
                                  adjustedIconSize: baseIconSize,
                                  adjustedMiniIconSize: miniIconSize,
                                  dominantColor: _dominantColor,
                                )
                              : _MobileLayout(
                                  metadata: metadata,
                                  pending: snapshot.data!.pending,
                                  size: size,
                                  adjustedIconSize: baseIconSize,
                                  adjustedMiniIconSize: miniIconSize,
                                  dominantColor: _dominantColor,
                                ),
                        ),
                      ],
                    ),
            ),
          ),
        );
      },
    );
  }

  Widget _emptyPlayer(BuildContext context) {
    return Stack(
      children: [
        Center(
          child: StreamBuilder<AudioProcessingState>(
            stream: audioHandler.playbackState
                .map((s) => s.processingState)
                .distinct(),
            initialData: audioHandler.playbackState.value.processingState,
            builder: (context, snapshot) {
              if (snapshot.data == AudioProcessingState.loading ||
                  snapshot.data == AudioProcessingState.buffering) {
                return const CircularProgressIndicator(color: Colors.white);
              }
              return Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  snapshot.data == AudioProcessingState.error
                      ? context.l10n!.error
                      : context.l10n!.noSongsInQueue,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white),
                ),
              );
            },
          ),
        ),
        _collapseButton(context),
      ],
    );
  }

  Widget _collapseButton(BuildContext context) => IconButton(
    tooltip: context.l10n!.back,
    iconSize: 26,
    icon: const Icon(FluentIcons.chevron_down_24_regular, color: Colors.white),
    style: IconButton.styleFrom(
      backgroundColor: Colors.transparent,
      splashFactory: NoSplash.splashFactory,
    ),
    onPressed: () => Navigator.maybePop(context),
  );

  Widget _buildAppBar(BuildContext context, MediaItem metadata) {
    final albumTitle = metadata.album?.trim();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          _collapseButton(context),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  (albumTitle != null && albumTitle.isNotEmpty)
                      ? 'PLAYING FROM ALBUM'
                      : 'PLAYING SONG',
                  style: const TextStyle(
                    color: Color(0xFFB3B3B3),
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.2,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                Text(
                  (albumTitle != null && albumTitle.isNotEmpty)
                      ? albumTitle
                      : metadata.title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: context.l10n!.moreOptions,
            iconSize: 24,
            icon: const Icon(
              FluentIcons.more_vertical_24_regular,
              color: Colors.white,
            ),
            style: IconButton.styleFrom(
              backgroundColor: Colors.transparent,
              splashFactory: NoSplash.splashFactory,
            ),
            onPressed: () => _openSongOptionsSheet(context, metadata),
          ),
        ],
      ),
    );
  }
}

class _DesktopLayout extends StatelessWidget {
  const _DesktopLayout({
    required this.metadata,
    required this.size,
    required this.pending,
    required this.adjustedIconSize,
    required this.adjustedMiniIconSize,
    required this.dominantColor,
  });

  final MediaItem metadata;
  final Size size;
  final bool pending;
  final double adjustedIconSize;
  final double adjustedMiniIconSize;
  final Color dominantColor;

  @override
  Widget build(BuildContext context) {
    final isLive = metadata.extras?['isLive'] ?? false;
    final imageSize = min(size.height * 0.4, 360).toDouble();

    return Row(
      children: [
        Expanded(
          flex: 6,
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 16),
            child: Column(
              children: [
                Center(
                  child: Container(
                    width: imageSize,
                    height: imageSize,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.45),
                          blurRadius: 32,
                          offset: const Offset(0, 12),
                        ),
                      ],
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: SongArtworkWidget(
                        metadata: metadata,
                        size: imageSize,
                        errorWidgetIconSize: 64,
                        borderRadius: 8,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                if (!isLive)
                  NowPlayingControls(
                    pending: pending,
                    size: size,
                    audioId: metadata.extras?['ytid'],
                    adjustedIconSize: adjustedIconSize,
                    adjustedMiniIconSize: adjustedMiniIconSize,
                    metadata: metadata,
                  ),
                SpotifyBottomRow(metadata: metadata),
                if (!isLive && !pending)
                  SpotifyLyricsCard(
                    metadata: metadata,
                    dominantColor: dominantColor,
                  ),
              ],
            ),
          ),
        ),
        const Expanded(flex: 4, child: QueueWidget()),
      ],
    );
  }
}

class _MobileLayout extends StatelessWidget {
  const _MobileLayout({
    required this.metadata,
    required this.size,
    required this.pending,
    required this.adjustedIconSize,
    required this.adjustedMiniIconSize,
    required this.dominantColor,
  });

  final MediaItem metadata;
  final Size size;
  final bool pending;
  final double adjustedIconSize;
  final double adjustedMiniIconSize;
  final Color dominantColor;

  @override
  Widget build(BuildContext context) {
    final isLandscape = size.width > size.height;

    if (isLandscape) {
      return _buildLandscapeLayout(context);
    }
    return _buildPortraitLayout(context);
  }

  Widget _buildPortraitLayout(BuildContext context) {
    final isLive = metadata.extras?['isLive'] ?? false;
    final screenWidth = size.width;
    final screenHeight = size.height;
    final albumArtSize = min(screenWidth - 48, screenHeight * 0.40);

    return SingleChildScrollView(
      physics: const BouncingScrollPhysics(),
      child: Column(
        children: [
          const SizedBox(height: 12),
          Center(
            child: Container(
              width: albumArtSize,
              height: albumArtSize,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.40),
                    blurRadius: 28,
                    offset: const Offset(0, 10),
                    spreadRadius: 2,
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SongArtworkWidget(
                  metadata: metadata,
                  size: albumArtSize,
                  errorWidgetIconSize: 48,
                  borderRadius: 8,
                ),
              ),
            ),
          ),
          const SizedBox(height: 20),
          if (!isLive)
            NowPlayingControls(
              pending: pending,
              size: size,
              audioId: metadata.extras?['ytid'],
              adjustedIconSize: adjustedIconSize,
              adjustedMiniIconSize: adjustedMiniIconSize,
              metadata: metadata,
            ),
          SpotifyBottomRow(metadata: metadata),
          if (!isLive && !pending)
            SpotifyLyricsCard(metadata: metadata, dominantColor: dominantColor),
          const SizedBox(height: 36),
        ],
      ),
    );
  }

  Widget _buildLandscapeLayout(BuildContext context) {
    final isLive = metadata.extras?['isLive'] ?? false;
    final albumArtSize = min(size.height * 0.55, size.width * 0.35);

    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 4,
            child: Center(
              child: Container(
                width: albumArtSize,
                height: albumArtSize,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.40),
                      blurRadius: 24,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: SongArtworkWidget(
                    metadata: metadata,
                    size: albumArtSize,
                    errorWidgetIconSize: 40,
                    borderRadius: 8,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 20),
          Expanded(
            flex: 5,
            child: Column(
              children: [
                if (!isLive)
                  NowPlayingControls(
                    pending: pending,
                    size: size,
                    audioId: metadata.extras?['ytid'],
                    adjustedIconSize: adjustedIconSize,
                    adjustedMiniIconSize: adjustedMiniIconSize,
                    metadata: metadata,
                  ),
                SpotifyBottomRow(metadata: metadata),
                if (!isLive && !pending)
                  SpotifyLyricsCard(
                    metadata: metadata,
                    dominantColor: dominantColor,
                  ),
                const SizedBox(height: 20),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
