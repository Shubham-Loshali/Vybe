import 'package:material_ui/material_ui.dart';
import 'package:vybe/extensions/l10n.dart';
import 'package:vybe/main.dart';
import 'package:vybe/services/common_services.dart';
import 'package:vybe/services/playlist_download_service.dart';
import 'package:vybe/services/settings_manager.dart';
import 'package:vybe/utilities/song_filtering.dart';
import 'package:vybe/widgets/mini_player_bottom_space.dart';
import 'package:vybe/widgets/playlist_page/add_songs_sheet.dart';
import 'package:vybe/widgets/song_bar.dart';

class LikedSongsPage extends StatefulWidget {
  const LikedSongsPage({super.key});
  @override
  State<LikedSongsPage> createState() => _LikedSongsPageState();
}

class _LikedSongsPageState extends State<LikedSongsPage> {
  String query = '';
  String? tag;
  String order = 'Recently added';
  bool selecting = false, filtering = false;
  final picked = <String>{};
  String id(Map song) => (song['ytid'] ?? song['id']).toString();
  Iterable<String> tags(Map song) sync* {
    for (final field in ['mood', 'genre', 'language']) {
      final value = song[field] ?? song['${field}s'];
      if (value == null) continue;
      for (final part
          in (value is List ? value : value.toString().split(','))) {
        final text = part.toString().trim();
        if (text.isNotEmpty && text.length < 28) yield text;
      }
    }
  }

  Map playlist(List<Map> songs) => {
    'title': context.l10n!.likedSongs,
    'source': 'user-created',
    'isLikedSongs': true,
    'list': songs,
  };
  Future<void> download(List<Map> songs) async {
    final l = context.l10n!;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l.download),
        content: Text(
          '${songs.length} ${l.songs.toLowerCase()} • ${l.likedSongs}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l.download),
          ),
        ],
      ),
    );
    if (!mounted || ok != true) return;
    await offlinePlaylistService.downloadPlaylist(context, {
      ...playlist(songs),
      'ytid': 'vybe-liked',
    });
  }

  Widget chip(
    String label,
    IconData icon,
    VoidCallback tap, {
    bool active = false,
  }) {
    final c = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(right: 7),
      child: ActionChip(
        backgroundColor: active
            ? const Color(0xff3158c8)
            : c.onSurface.withValues(alpha: .1),
        side: BorderSide.none,
        shape: const StadiumBorder(),
        avatar: Icon(
          icon,
          size: 17,
          color: active ? Colors.white : c.onSurface,
        ),
        label: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: active ? Colors.white : c.onSurface,
          ),
        ),
        onPressed: tap,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n!;
    final c = Theme.of(context).colorScheme;
    return Scaffold(
      body: AnimatedBuilder(
        animation: Listenable.merge([
          userLikedSongsList,
          userOfflineSongs,
          offlineMode,
          shuffleNotifier,
        ]),
        builder: (context, _) {
          final all = userLikedSongsList.value.whereType<Map>().toList();
          final options = {
            'Downloaded',
            'Not downloaded',
            ...all.expand(tags).take(100),
          };
          final visible = filterSongsByQuery(all, query)
              .whereType<Map>()
              .where(
                (s) => switch (tag) {
                  null => true,
                  'Downloaded' => isSongAlreadyOffline(id(s)),
                  'Not downloaded' => !isSongAlreadyOffline(id(s)),
                  _ => tags(s).contains(tag),
                },
              )
              .toList();
          if (order == 'Oldest first') {
            final reversed = visible.reversed.toList();
            visible.setAll(0, reversed);
          }
          if (order == 'Title' || order == 'Artist') {
            String field(Map s) =>
                s[order.toLowerCase()]?.toString().toLowerCase() ?? '';
            visible.sort((a, b) => field(a).compareTo(field(b)));
          }
          final chosen = visible.where((s) => picked.contains(id(s))).toList();
          final entries = selecting ? chosen : visible;
          final source = playlist(entries);
          void play(int index, {bool? shuffle}) =>
              audioHandler.playPlaylistSong(
                playlist: source,
                songIndex: index,
                shuffle: shuffle,
              );
          void toggle(Map s) => setState(() {
            if (!picked.add(id(s))) picked.remove(id(s));
          });
          return CustomScrollView(
            slivers: [
              SliverToBoxAdapter(
                child: Container(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [const Color(0xff294bc1), c.surface],
                    ),
                  ),
                  child: SafeArea(
                    bottom: false,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        IconButton(
                          style: IconButton.styleFrom(
                            backgroundColor: Colors.black26,
                            foregroundColor: Colors.white,
                          ),
                          onPressed: () => Navigator.maybePop(context),
                          icon: const Icon(Icons.arrow_back),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          onChanged: (q) => setState(() => query = q.trim()),
                          style: const TextStyle(color: Colors.white),
                          decoration: InputDecoration(
                            isDense: true,
                            filled: true,
                            fillColor: Colors.white.withValues(alpha: .13),
                            prefixIcon: const Icon(
                              Icons.search,
                              color: Colors.white70,
                            ),
                            hintText: 'Find in playlist',
                            hintStyle: const TextStyle(
                              fontWeight: FontWeight.w600,
                              color: Colors.white70,
                              fontSize: 14,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(5),
                              borderSide: BorderSide.none,
                            ),
                          ),
                        ),
                        const SizedBox(height: 46),
                        Text(
                          l.likedSongs,
                          style: const TextStyle(
                            fontSize: 27,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -.7,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '${visible.length} ${l.songs.toLowerCase()}',
                          style: TextStyle(color: c.onSurfaceVariant),
                        ),
                        Row(
                          children: [
                            IconButton(
                              tooltip: l.download,
                              onPressed: all.isEmpty || offlineMode.value
                                  ? null
                                  : () => download(all),
                              icon: const Icon(
                                Icons.download_for_offline_outlined,
                              ),
                            ),
                            const Spacer(),
                            IconButton(
                              tooltip: l.shuffle,
                              onPressed: entries.isEmpty
                                  ? null
                                  : () => play(
                                      0,
                                      shuffle: !shuffleNotifier.value,
                                    ),
                              icon: Icon(
                                Icons.shuffle,
                                color: shuffleNotifier.value
                                    ? const Color(0xff1ed760)
                                    : null,
                              ),
                            ),
                            IconButton.filled(
                              style: IconButton.styleFrom(
                                backgroundColor: const Color(0xff1ed760),
                                foregroundColor: Colors.black,
                              ),
                              tooltip: l.play,
                              onPressed: entries.isEmpty ? null : () => play(0),
                              icon: const Icon(Icons.play_arrow, size: 32),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 6, 0, 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            if (!selecting) ...[
                              chip(
                                l.add,
                                Icons.add,
                                () => showModalBottomSheet<void>(
                                  context: context,
                                  isScrollControlled: true,
                                  useSafeArea: true,
                                  builder: (_) => FractionallySizedBox(
                                    heightFactor: .84,
                                    child: AddSongsSheet(
                                      title: l.likedSongs,
                                      tracks: all,
                                    ),
                                  ),
                                ),
                              ),
                              chip(
                                'Filter',
                                Icons.tune,
                                () => setState(() {
                                  filtering = !filtering;
                                  if (!filtering) tag = null;
                                }),
                                active: filtering,
                              ),
                              chip('Sort', Icons.swap_vert, () async {
                                final choice =
                                    await showModalBottomSheet<String>(
                                      context: context,
                                      builder: (ctx) => SafeArea(
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            for (final label in [
                                              'Recently added',
                                              'Oldest first',
                                              'Title',
                                              'Artist',
                                            ])
                                              ListTile(
                                                title: Text(label),
                                                trailing: order == label
                                                    ? const Icon(Icons.check)
                                                    : null,
                                                onTap: () =>
                                                    Navigator.pop(ctx, label),
                                              ),
                                          ],
                                        ),
                                      ),
                                    );
                                if (mounted && choice != null)
                                  setState(() => order = choice);
                              }, active: order != 'Recently added'),
                            ],
                            chip(
                              selecting ? l.cancel : 'Select',
                              selecting ? Icons.close : Icons.checklist,
                              () => setState(() {
                                selecting = !selecting;
                                picked.clear();
                              }),
                              active: selecting,
                            ),
                            if (selecting) ...[
                              chip(
                                'All',
                                Icons.select_all,
                                () => setState(() {
                                  if (chosen.length == visible.length) {
                                    picked.clear();
                                  } else {
                                    picked.addAll(visible.map(id));
                                  }
                                }),
                              ),
                              if (chosen.isNotEmpty)
                                chip(
                                  '${l.addToQueue} (${chosen.length})',
                                  Icons.queue_music,
                                  () async {
                                    await audioHandler.addPlaylistToQueue(
                                      chosen,
                                    );
                                    if (mounted)
                                      setState(() {
                                        selecting = false;
                                        picked.clear();
                                      });
                                  },
                                ),
                            ],
                          ],
                        ),
                      ),
                      if (filtering && !selecting)
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              for (final opt in options)
                                chip(
                                  opt,
                                  tag == opt ? Icons.check : Icons.music_note,
                                  () => setState(
                                    () => tag = tag == opt ? null : opt,
                                  ),
                                  active: tag == opt,
                                ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (visible.isEmpty)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Center(
                      child: Text(
                        all.isEmpty ? l.playlistEmpty : l.searchNoResults,
                      ),
                    ),
                  ),
                ),
              SliverList.builder(
                itemCount: visible.length,
                itemBuilder: (_, i) {
                  final song = visible[i];
                  final bar = SongBar(
                    song,
                    true,
                    key: ValueKey(id(song)),
                    isFromLikedSongs: true,
                    artworkSize: 46,
                    barPadding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 6,
                    ),
                    onPlay: () => play(i),
                  );
                  if (!selecting) return bar;
                  return InkWell(
                    onTap: () => toggle(song),
                    child: Row(
                      children: [
                        Checkbox(
                          value: picked.contains(id(song)),
                          onChanged: (_) => toggle(song),
                        ),
                        Expanded(child: IgnorePointer(child: bar)),
                      ],
                    ),
                  );
                },
              ),
              const SliverMiniPlayerBottomSpace(),
            ],
          );
        },
      ),
    );
  }
}
