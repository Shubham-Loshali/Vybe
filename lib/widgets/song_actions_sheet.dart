import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';
import 'package:vybe/extensions/l10n.dart';
import 'package:vybe/main.dart';
import 'package:vybe/services/common_services.dart';
import 'package:vybe/services/playlist_download_service.dart';
import 'package:vybe/services/router_service.dart';
import 'package:vybe/services/settings_manager.dart';
import 'package:vybe/utilities/flutter_toast.dart';
import 'package:vybe/utilities/mediaitem.dart';
import 'package:vybe/utilities/playlist_dialogs.dart';
import 'package:vybe/widgets/media_actions_sheet.dart';
import 'package:vybe/widgets/queue_list_view.dart';
import 'package:vybe/widgets/song_artwork.dart';

Future<void> shareSong(BuildContext context, MediaItem item) async {
  final artist = item.artist?.trim() ?? '';
  final id = item.extras?['ytid']?.toString();
  final text = [
    'Listening to ${item.title}',
    if (artist.isNotEmpty) 'by $artist',
    'on Vybe',
  ].join(' ');
  final box = context.findRenderObject();
  try {
    await SharePlus.instance.share(
      ShareParams(
        text: id == null || id.isEmpty || item.extras?['isLive'] == true
            ? text
            : '$text: https://youtu.be/$id',
        subject: '${item.title} - Vybe',
        sharePositionOrigin: box is RenderBox && box.hasSize
            ? box.localToGlobal(Offset.zero) & box.size
            : null,
      ),
    );
  } catch (_) {
    if (context.mounted) showToast(context, context.l10n!.error);
  }
}

Future<void> toggleSongLike(BuildContext context, Map song) async {
  final id = (song['ytid'] ?? song['id'])?.toString();
  if (id == null || id.isEmpty) return;
  final liked = !isSongAlreadyLiked(id);
  final l10n = context.l10n!;
  showToast(
    context,
    liked ? l10n.addedToLikedSongs : l10n.removedFromLikedSongs,
    duration: const Duration(seconds: 1),
  );
  try {
    await updateSongLikeStatus(id, liked, songData: song);
  } catch (e) {
    logger.log('Error updating song like status', error: e);
    if (context.mounted) showToast(context, l10n.error);
  }
}

Future<void> showSongActions(
  BuildContext context, {
  required Map song,
  MediaItem? item,
  bool showQueueActions = true,
  bool isRecentSong = false,
  VoidCallback? onRemove,
  VoidCallback? onRename,
  ValueChanged<bool>? onDownloading,
  bool fromPlayer = false,
  List<MediaActionRow> extraActions = const [],
}) async {
  final l10n = context.l10n!;
  final id = (song['ytid'] ?? song['id'])?.toString() ?? '';
  final track = item ?? mapToMediaItem({...song, 'ytid': id});
  final isSong = track.extras?['isLive'] != true && id.isNotEmpty;
  final online = !offlineMode.value;
  final downloaded = isSongAlreadyOffline(id);
  final liked = isSongAlreadyLiked(id);
  final artist = track.artist?.trim() ?? '';
  final artistId = song['artistId']?.toString().trim() ?? '';
  final album = track.album?.trim() ?? '';
  final albumId =
      (song['albumId'] ?? song['albumYtid'])?.toString().trim() ?? '';

  void navigate(String path, {Object? extra}) {
    final router = GoRouter.of(context);
    if (fromPlayer) Navigator.of(context).pop();
    unawaited(router.push(path, extra: extra));
  }

  Future<void> enqueue({bool next = false}) async {
    if (next) {
      await audioHandler.playNext(song);
    } else {
      await audioHandler.addToQueue(song);
    }
    if (context.mounted) showToast(context, l10n.addedToQueue);
  }

  Future<void> toggleDownload() async {
    try {
      if (!downloaded) onDownloading?.call(true);
      final success = downloaded
          ? await OfflinePlaylistService().removeSongFromOfflineAndResync(id)
          : await makeSongOffline(song);
      if (context.mounted) {
        showToast(
          context,
          !success
              ? l10n.error
              : downloaded
              ? l10n.songRemovedFromOffline
              : l10n.songAddedToOffline,
        );
      }
    } catch (error) {
      logger.log('Error toggling offline status', error: error);
      if (context.mounted) showToast(context, l10n.error);
    } finally {
      onDownloading?.call(false);
    }
  }

  final english = Localizations.localeOf(context).languageCode == 'en';
  await showMediaActions(
    context: context,
    title: track.title,
    subtitle: [
      artist,
      if (album.isNotEmpty && album != 'null' && album != artist) album,
    ].where((v) => v.isNotEmpty).join(' • '),
    artwork: SongArtworkWidget(metadata: track, size: 46, borderRadius: 4),
    actions: [
      MediaActionRow(
        Icons.share_outlined,
        l10n.share,
        () => shareSong(context, track),
      ),
      if (online && isSong) ...[
        MediaActionRow(
          Icons.favorite,
          liked ? l10n.removeFromLikedSongs : l10n.addToLikedSongs,
          () => toggleSongLike(context, song),
          likedSongs: true,
        ),
        MediaActionRow(
          Icons.add_circle_outline,
          l10n.addToPlaylist,
          () => showAddToPlaylistDialog(context, song: song),
        ),
      ],
      if (onRemove != null)
        MediaActionRow(
          Icons.remove_circle_outline,
          l10n.removeFromPlaylist,
          onRemove,
        ),
      if (showQueueActions && isSong) ...[
        MediaActionRow(Icons.playlist_add, l10n.addToQueue, enqueue),
        MediaActionRow(
          Icons.queue_music,
          english ? 'Go to Queue' : l10n.queue,
          () {
            showQueueSheet(context);
          },
        ),
      ],
      if (online && isSong && albumId.isNotEmpty && albumId != 'null')
        MediaActionRow(
          Icons.album_outlined,
          english ? 'Go to album' : l10n.album,
          () => navigate(NavigationManager.albumPath(context, albumId)),
        ),
      if (online && isSong && (artist.isNotEmpty || artistId.isNotEmpty))
        MediaActionRow(Icons.person_outline, l10n.goToArtist, () {
          final lookup = artistId.isEmpty ? artist : artistId;
          navigate(
            NavigationManager.artistPath(context, lookup),
            extra: {
              'title': artist,
              'ytid': lookup,
              'sourceSongId': id,
              'videoAuthor': song['videoAuthor'],
              'source': 'youtube-artist',
              'isArtist': true,
            },
          );
        }),
      if (showQueueActions && isSong)
        MediaActionRow(
          Icons.playlist_play,
          l10n.playNext,
          () => enqueue(next: true),
        ),
      if (isSong && (online || downloaded))
        MediaActionRow(
          downloaded ? Icons.download_done : Icons.arrow_circle_down_outlined,
          downloaded ? l10n.removeOffline : l10n.makeOffline,
          toggleDownload,
          highlight: downloaded,
        ),
      if (onRename != null)
        MediaActionRow(Icons.edit_outlined, l10n.renameSong, onRename),
      if (isRecentSong)
        MediaActionRow(Icons.history, l10n.removeFromRecentlyPlayed, () async {
          await removeFromRecentlyPlayed(id);
        }),
      ...extraActions,
    ],
  );
}
