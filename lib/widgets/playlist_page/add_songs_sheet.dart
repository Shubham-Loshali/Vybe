import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:vybe/extensions/l10n.dart';
import 'package:vybe/services/common_services.dart';
import 'package:vybe/services/playlists_manager.dart';
import 'package:vybe/services/settings_manager.dart';
import 'package:vybe/utilities/flutter_toast.dart';
import 'package:vybe/utilities/song_filtering.dart';
import 'package:vybe/widgets/song_bar.dart';

/// Pick songs for the open playlist without having to select it again.
class AddSongsSheet extends StatefulWidget {
  const AddSongsSheet({
    super.key,
    this.playlistId,
    required this.title,
    required this.tracks,
  });
  final String? playlistId;
  final String title;
  final List tracks;
  @override
  State<AddSongsSheet> createState() => _AddSongsSheetState();
}

class _AddSongsSheetState extends State<AddSongsSheet> {
  String? _id(Map song) => (song['ytid'] ?? song['id'])?.toString();
  late final _added = widget.tracks.whereType<Map>().map(_id).toSet();
  final _adding = <String>{};
  Timer? _debounce;
  String _query = '';
  List _matches = [];
  int _revision = 0;
  bool _busy = false;

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  void _search(String text) {
    final request = ++_revision;
    _debounce?.cancel();
    setState(() {
      _query = text.trim();
      _matches = [];
      _busy = _query.isNotEmpty && !offlineMode.value;
    });
    if (!_busy) return;
    _debounce = Timer(const Duration(milliseconds: 320), () async {
      try {
        final results = await fetchSongsList(_query);
        if (mounted && request == _revision) setState(() => _matches = results);
      } catch (_) {
        if (mounted && request == _revision)
          showToast(context, context.l10n!.error);
      } finally {
        if (mounted && request == _revision) setState(() => _busy = false);
      }
    });
  }

  Future<void> _add(Map song) async {
    final id = _id(song);
    if (id == null || _added.contains(id) || !_adding.add(id)) return;
    setState(() {});
    try {
      if (widget.playlistId == null) {
        await updateSongLikeStatus(id, true, songData: song);
        if (!mounted) return;
        if (isSongAlreadyLiked(id)) {
          _added.add(id);
        } else {
          showToast(context, context.l10n!.error);
        }
        return;
      }
      final message = await addSongInCustomPlaylist(
        context,
        widget.playlistId!,
        Map.of(song),
      );
      if (!mounted) return;
      if (message == context.l10n!.songAdded ||
          message == context.l10n!.songAlreadyInPlaylist) {
        _added.add(id);
      } else {
        showToast(context, message);
      }
    } catch (_) {
      if (mounted) showToast(context, context.l10n!.error);
    } finally {
      if (mounted) setState(() => _adding.remove(id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final local = filterSongsByQuery([
      ...userRecentlyPlayed.value,
      ...userLikedSongsList.value,
      ...userOfflineSongs.value,
    ], _query);
    final seen = <String>{};
    final songs = [...local, ..._matches].whereType<Map>().where((song) {
      final id = _id(song);
      return id != null && id.isNotEmpty && seen.add(id);
    }).toList();
    final l10n = context.l10n!;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: Column(
          children: [
            ListTile(
              title: Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              trailing: IconButton(
                tooltip: MaterialLocalizations.of(context).closeButtonLabel,
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                onChanged: _search,
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  hintText: l10n.search,
                ),
              ),
            ),
            if (_busy) const LinearProgressIndicator(minHeight: 2),
            Expanded(
              child: songs.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text(
                          _busy
                              ? ''
                              : _query.isEmpty
                              ? l10n.searchPlaceholder
                              : l10n.searchNoResults,
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.all(12),
                      itemCount: songs.length,
                      itemBuilder: (context, index) {
                        final song = songs[index];
                        final id = _id(song);
                        if (_added.contains(id) || _adding.contains(id)) {
                          return ListTile(
                            title: Text(
                              song['title']?.toString() ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              song['artist']?.toString() ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: _adding.contains(id)
                                ? const SizedBox.square(
                                    dimension: 20,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(
                                    Icons.check_circle,
                                    color: Color(0xff1ed760),
                                  ),
                          );
                        }
                        return SongBar(
                          song,
                          false,
                          key: ValueKey(id),
                          artworkSize: 44,
                          onAdd: () => _add(song),
                          onPlay: () => _add(song),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
