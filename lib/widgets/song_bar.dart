import 'dart:async';
import 'dart:io';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vybe/extensions/l10n.dart';
import 'package:vybe/main.dart';
import 'package:vybe/services/common_services.dart';
import 'package:vybe/services/playlists_manager.dart';
import 'package:vybe/utilities/artwork_provider.dart';
import 'package:vybe/utilities/flutter_toast.dart';
import 'package:vybe/utilities/formatter.dart';
import 'package:vybe/widgets/no_artwork_cube.dart';
import 'package:vybe/widgets/rename_song_dialog.dart';
import 'package:vybe/widgets/song_actions_sheet.dart';
import 'package:vybe/widgets/spotify_download_icon.dart';

class SongBar extends StatefulWidget {
  const SongBar(
    this.song,
    this.clearPlaylist, {
    this.backgroundColor,
    this.showMusicDuration = false,
    this.artworkSize = 52,
    this.onPlay,
    this.isRecentSong,
    this.onRemove,
    this.borderRadius = BorderRadius.zero,
    this.isFromLikedSongs = false,
    this.showQueueActions = true,
    this.showPlayTime = false,
    this.playlistId,
    this.onRenamed,
    this.rank,
    this.playCount,
    this.barPadding,
    this.onAdd,
    this.typeLabel,
    this.showLikeButton = false,
    super.key,
  });

  /// Shown before the artist, as in "Song • Artist" in search results.
  final String? typeLabel;

  /// Adds a like toggle after the menu: an outlined plus, or a filled green
  /// check once the song is in Liked Songs.
  final bool showLikeButton;

  final dynamic song;
  final bool clearPlaylist;
  final Color? backgroundColor;
  final VoidCallback? onRemove;
  final VoidCallback? onPlay;
  final bool? isRecentSong;
  final bool showMusicDuration;
  final double artworkSize;
  final bool showPlayTime;
  final BorderRadius borderRadius;
  final bool isFromLikedSongs;
  final bool showQueueActions;
  final String? playlistId;
  final VoidCallback? onRenamed;
  final EdgeInsetsGeometry? barPadding;
  final int? rank;

  /// Play count to show next to the artist, e.g. `1.2B`. Presentation only,
  /// like [rank]: it belongs to where the song is listed, not to the song.
  final String? playCount;

  /// Replaces the trailing overflow menu with an add button when set.
  final VoidCallback? onAdd;

  @override
  State<SongBar> createState() => _SongBarState();
}

class _SongBarState extends State<SongBar> {
  late final ValueNotifier<bool> _songLikeStatus;
  late final ValueNotifier<bool> _songOfflineStatus;
  late final ValueNotifier<bool> _songDownloadStatus;
  late String _songTitle;
  late String _songArtist;
  late String? _artworkPath;
  late String _lowResImageUrl;
  late String _ytid;

  @override
  void initState() {
    super.initState();

    _readSong();

    // Initialize ValueNotifiers only once
    _songLikeStatus = ValueNotifier(isSongAlreadyLiked(_ytid));
    final isOffline = isSongAlreadyOffline(_ytid);
    _songOfflineStatus = ValueNotifier(isOffline);
    _songDownloadStatus = ValueNotifier(false);
    userLikedSongsList.addListener(_syncLikeStatus);
    userOfflineSongs.addListener(_syncOfflineStatus);
  }

  void _readSong() {
    _songTitle = widget.song['title'] ?? '';
    _songArtist = widget.song['artist']?.toString() ?? '';
    _artworkPath = _firstNonEmptyString([
      widget.song['artworkPath'],
      widget.song['artWorkPath'],
    ]);
    _lowResImageUrl =
        _firstNonEmptyString([
          widget.song['lowResImage'],
          widget.song['image'],
          widget.song['highResImage'],
        ]) ??
        '';
    _ytid = (widget.song['ytid'] ?? widget.song['id'])?.toString() ?? '';
  }

  void _syncLikeStatus() {
    final newStatus = isSongAlreadyLiked(_ytid);
    if (_songLikeStatus.value != newStatus) {
      _songLikeStatus.value = newStatus;
    }
  }

  void _syncOfflineStatus() {
    final newStatus = isSongAlreadyOffline(_ytid);
    if (_songOfflineStatus.value != newStatus) {
      _songOfflineStatus.value = newStatus;
    }
  }

  @override
  void didUpdateWidget(SongBar oldWidget) {
    super.didUpdateWidget(oldWidget);

    final previousId = _ytid;
    _readSong();
    _syncLikeStatus();
    _syncOfflineStatus();
    if (previousId != _ytid) _songDownloadStatus.value = false;
  }

  @override
  void dispose() {
    userLikedSongsList.removeListener(_syncLikeStatus);
    userOfflineSongs.removeListener(_syncOfflineStatus);
    _songLikeStatus.dispose();
    _songOfflineStatus.dispose();
    _songDownloadStatus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    // Either the local listening count, or a play count supplied by the
    // caller. Never read off the song itself: the same map travels into the
    // queue, where the artist page counter has no meaning.
    final plays = widget.showPlayTime
        ? _listeningCountLabel()
        : widget.playCount;

    return Material(
      color: widget.backgroundColor ?? Colors.transparent,
      borderRadius: widget.borderRadius,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        // Start the lookup as soon as the finger touches the row, a moment
        // before the tap completes.
        onTapDown: widget.onAdd == null
            ? (_) => prefetchSongStreamUrls([widget.song], limit: 1)
            : null,
        onTap: _handleSongTap,
        onLongPress: widget.onAdd == null ? _openActions : null,
        child: Padding(
          padding:
              widget.barPadding ??
              const EdgeInsetsDirectional.symmetric(vertical: 8),
          child: Row(
            children: [
              if (widget.rank != null) ...[
                SizedBox(
                  width: 28,
                  child: Text(
                    '${widget.rank}',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: colorScheme.primary,
                      fontSize: 14,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
              ],

              _buildAlbumArt(colorScheme),
              SizedBox(width: widget.artworkSize < 52 ? 11 : 14),

              Expanded(
                child: _SongInfo(
                  title: _songTitle,
                  artist: widget.typeLabel == null
                      ? _songArtist
                      : '${widget.typeLabel} • $_songArtist',
                  addedByName: widget.song is Map
                      ? widget.song['addedByName']?.toString()
                      : null,
                  plays: plays,
                  colorScheme: colorScheme,
                  offlineStatus: _songOfflineStatus,
                ),
              ),
              if (widget.showMusicDuration && widget.song['duration'] != null)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Text(
                    formatDuration(widget.song['duration']),
                    style: TextStyle(
                      color: colorScheme.onSurfaceVariant,
                      fontSize: 13,
                    ),
                  ),
                ),

              if (widget.onAdd != null)
                IconButton(
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    FluentIcons.add_circle_24_regular,
                    color: colorScheme.primary,
                  ),
                  tooltip: context.l10n!.addToPlaylist,
                  onPressed: widget.onAdd,
                )
              else
                IconButton(
                  onPressed: _openActions,
                  tooltip: context.l10n!.moreOptions,
                  icon: Icon(
                    FluentIcons.more_vertical_24_regular,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              if (widget.showLikeButton)
                ValueListenableBuilder<bool>(
                  valueListenable: _songLikeStatus,
                  builder: (context, liked, _) => IconButton(
                    tooltip: liked
                        ? context.l10n!.removeFromLikedSongs
                        : context.l10n!.addToLikedSongs,
                    icon: Icon(
                      liked
                          ? FluentIcons.checkmark_circle_24_filled
                          : FluentIcons.add_circle_24_regular,
                      color: liked
                          ? colorScheme.primary
                          : colorScheme.onSurfaceVariant,
                    ),
                    onPressed: () => toggleSongLike(context, widget.song),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  String? _listeningCountLabel() {
    final count = widget.song['listeningCount'];
    final plays = count is int
        ? count
        : int.tryParse(count?.toString() ?? '') ?? 0;
    return plays > 0 ? '$plays' : null;
  }

  void _handleSongTap() {
    if (widget.onPlay != null) {
      widget.onPlay!();
      return;
    }

    audioHandler.addPlaylistToQueue(
      [widget.song],
      replace: true,
      startIndex: 0,
    );
  }

  Widget _buildAlbumArt(ColorScheme colorScheme) {
    final size = widget.artworkSize;
    final isDurationAvailable =
        widget.showMusicDuration && widget.song['duration'] != null;

    return ValueListenableBuilder<bool>(
      valueListenable: _songDownloadStatus,
      builder: (context, isDownloading, _) => Stack(
        alignment: Alignment.center,
        children: [
          _ArtworkDisplay(
            lowResImageUrl: _lowResImageUrl,
            artworkPath: _artworkPath,
            size: size,
            isDurationAvailable: isDurationAvailable,
            colorScheme: colorScheme,
            offlineStatus: _songOfflineStatus,
            likeStatus: _songLikeStatus,
            duration: widget.song['duration'],
          ),
          if (isDownloading)
            Positioned.fill(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: ColoredBox(
                  color: colorScheme.scrim.withValues(alpha: 0.42),
                  child: Center(
                    child: Material(
                      color: colorScheme.primaryContainer,
                      elevation: 2,
                      shape: const CircleBorder(),
                      child: Padding(
                        padding: const EdgeInsets.all(7),
                        child: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.5,
                            color: colorScheme.onPrimaryContainer,
                            backgroundColor: colorScheme.primaryContainer,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  void _handleRenameSong(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => RenameSongDialog(
        currentTitle: _songTitle,
        currentArtist: _songArtist,
        onRename: (newTitle, newArtist) {
          _renameSong(newTitle, newArtist, context);
        },
      ),
    );
  }

  Future<void> _renameSong(
    String newTitle,
    String newArtist,
    BuildContext context,
  ) async {
    try {
      if (widget.isFromLikedSongs) {
        await renameSongInLikedSongs(_ytid, newTitle, newArtist);
        widget.song['title'] = newTitle;
        widget.song['artist'] = newArtist;
        if (context.mounted) {
          setState(() {
            _songTitle = newTitle;
            _songArtist = newArtist;
          });
          showToast(context, context.l10n!.settingChangedMsg);
        }
      } else if (widget.playlistId != null) {
        await renameSongInPlaylist(
          widget.playlistId,
          _ytid,
          newTitle,
          newArtist,
        );
        widget.song['title'] = newTitle;
        widget.song['artist'] = newArtist;
        if (context.mounted) {
          setState(() {
            _songTitle = newTitle;
            _songArtist = newArtist;
          });
          showToast(context, context.l10n!.settingChangedMsg);
          widget.onRenamed?.call();
        }
      }
    } catch (e, stackTrace) {
      logger.log('Error renaming song', error: e, stackTrace: stackTrace);
      if (context.mounted) {
        showToast(context, context.l10n!.error);
      }
    }
  }

  void _openActions() {
    final id = _ytid;
    showSongActions(
      context,
      song: widget.song,
      showQueueActions: widget.showQueueActions,
      isRecentSong: widget.isRecentSong == true,
      onRemove: widget.onRemove,
      onRename: (widget.isFromLikedSongs || widget.playlistId != null)
          ? () => _handleRenameSong(context)
          : null,
      onDownloading: (loading) {
        if (mounted && id == _ytid) _songDownloadStatus.value = loading;
      },
    );
  }
}

class _SongInfo extends StatelessWidget {
  const _SongInfo({
    required this.title,
    required this.artist,
    this.addedByName,
    this.plays,
    required this.colorScheme,
    required this.offlineStatus,
  });

  final ValueListenable<bool> offlineStatus;
  final String title;
  final String artist;
  final String? addedByName;
  final String? plays;
  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontWeight: FontWeight.w600,
            fontSize: 16,
            color: colorScheme.onSurface,
          ),
        ),
        const SizedBox(height: 2),
        Row(
          children: [
            ValueListenableBuilder<bool>(
              valueListenable: offlineStatus,
              builder: (_, isOffline, __) =>
                  isOffline ? const DownloadedBadge() : const SizedBox.shrink(),
            ),
            Flexible(
              child: Text(
                artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: FontWeight.w400,
                  fontSize: 14,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            if (addedByName != null && addedByName!.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  '•',
                  style: TextStyle(
                    fontSize: 13,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              const Icon(
                FluentIcons.person_20_regular,
                size: 12,
                color: Color(0xFF1DB954),
              ),
              const SizedBox(width: 3),
              Flexible(
                child: Text(
                  addedByName!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: Color(0xFF1DB954),
                  ),
                ),
              ),
            ],
            if (plays != null && plays!.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  '•',
                  style: TextStyle(
                    fontSize: 13,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              Icon(
                FluentIcons.headphones_20_filled,
                size: 12,
                color: colorScheme.primary,
              ),
              const SizedBox(width: 3),
              Text(
                plays!,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: colorScheme.primary,
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

String? _firstNonEmptyString(Iterable<Object?> values) {
  for (final value in values) {
    final stringValue = value?.toString().trim();
    if (stringValue != null && stringValue.isNotEmpty) return stringValue;
  }
  return null;
}

class _OfflineArtwork extends StatelessWidget {
  const _OfflineArtwork({
    required this.artworkPath,
    required this.size,
    required this.colorScheme,
  });

  final String artworkPath;
  final double size;
  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: Stack(
          children: [
            Image.file(
              File(artworkPath),
              width: size,
              height: size,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) =>
                  NullArtworkWidget(iconSize: 30, size: size),
            ),
          ],
        ),
      ),
    );
  }
}

class _OnlineArtwork extends StatelessWidget {
  const _OnlineArtwork({
    required this.lowResImageUrl,
    required this.size,
    required this.isDurationAvailable,
    required this.colorScheme,
    required this.duration,
    required this.isOffline,
    required this.isLiked,
  });

  final String lowResImageUrl;
  final double size;
  final bool isDurationAvailable;
  final ColorScheme colorScheme;
  final dynamic duration;
  final bool isOffline;
  final bool isLiked;

  @override
  Widget build(BuildContext context) {
    if (lowResImageUrl.isEmpty || lowResImageUrl == 'null') {
      return NullArtworkWidget(iconSize: 24, size: size);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: ColoredBox(
        color: colorScheme.surfaceContainerHigh,
        child: Image(
          image: ResizeImage.resizeIfNeeded(256, null, ArtworkProvider.get(lowResImageUrl)),
          width: size,
          height: size,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => NullArtworkWidget(iconSize: 24, size: size),
        ),
      ),
    );
  }
}

class _ArtworkDisplay extends StatelessWidget {
  const _ArtworkDisplay({
    required this.lowResImageUrl,
    required this.artworkPath,
    required this.size,
    required this.isDurationAvailable,
    required this.colorScheme,
    required this.offlineStatus,
    required this.likeStatus,
    required this.duration,
  });

  final String lowResImageUrl;
  final String? artworkPath;
  final double size;
  final bool isDurationAvailable;
  final ColorScheme colorScheme;
  final ValueListenable<bool> offlineStatus;
  final ValueListenable<bool> likeStatus;
  final dynamic duration;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: offlineStatus,
      builder: (_, isOffline, __) {
        if (isOffline && artworkPath != null) {
          return _OfflineArtwork(
            artworkPath: artworkPath!,
            size: size,
            colorScheme: colorScheme,
          );
        }

        return ValueListenableBuilder<bool>(
          valueListenable: likeStatus,
          builder: (_, isLiked, __) {
            return _OnlineArtwork(
              lowResImageUrl: lowResImageUrl,
              size: size,
              isDurationAvailable: isDurationAvailable,
              colorScheme: colorScheme,
              duration: duration,
              isOffline: isOffline,
              isLiked: isLiked,
            );
          },
        );
      },
    );
  }
}
