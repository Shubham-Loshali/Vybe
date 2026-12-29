import 'dart:async';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vybe/constants/app_constants.dart';
import 'package:vybe/extensions/l10n.dart';
import 'package:vybe/main.dart';
import 'package:vybe/services/artist_service.dart';
import 'package:vybe/services/cloud_sync_service.dart';
import 'package:vybe/services/collaborative_playlist_service.dart';
import 'package:vybe/services/common_services.dart';
import 'package:vybe/services/data_manager.dart';
import 'package:vybe/services/playlist_download_service.dart';
import 'package:vybe/services/playlist_sharing.dart';
import 'package:vybe/services/playlists_manager.dart';
import 'package:vybe/services/settings_manager.dart';
import 'package:vybe/utilities/account_name.dart';
import 'package:vybe/utilities/app_utils.dart';
import 'package:vybe/utilities/artwork_color_extractor.dart';
import 'package:vybe/utilities/async_loader.dart';
import 'package:vybe/utilities/collaborative_playlist_dialogs.dart';
import 'package:vybe/utilities/flutter_toast.dart';
import 'package:vybe/utilities/mediaitem.dart';
import 'package:vybe/utilities/playlist_dialogs.dart';
import 'package:vybe/utilities/playlist_utils.dart';
import 'package:vybe/utilities/song_filtering.dart';
import 'package:vybe/utilities/sort_utils.dart';
import 'package:vybe/widgets/edit_playlist_dialog.dart';
import 'package:vybe/widgets/media_actions_sheet.dart';
import 'package:vybe/widgets/mini_player_bottom_space.dart';
import 'package:vybe/widgets/playlist_cover.dart';
import 'package:vybe/widgets/playlist_page/add_songs_sheet.dart';
import 'package:vybe/widgets/playlist_page/add_to_playlist_button.dart';
import 'package:vybe/widgets/playlist_page/download_button.dart';
import 'package:vybe/widgets/playlist_page/empty_playlist_state.dart';
import 'package:vybe/widgets/playlist_page/like_button.dart';
import 'package:vybe/widgets/playlist_page/playlist_action_buttons.dart';
import 'package:vybe/widgets/playlist_page/playlist_detail_header.dart';
import 'package:vybe/widgets/playlist_page/search_bar_section.dart';
import 'package:vybe/widgets/recommended_songs_section.dart';
import 'package:vybe/widgets/song_artwork.dart';
import 'package:vybe/widgets/song_bar.dart';
import 'package:vybe/widgets/spinner.dart';

enum PlaylistSortType { default_, title, artist, dateAdded }

class PlaylistPage extends StatefulWidget {
  const PlaylistPage({
    super.key,
    this.playlistId,
    this.playlistData,
    this.cubeIcon = FluentIcons.text_bullet_list_24_filled,
    this.isArtist = false,
  });

  final String? playlistId;
  final dynamic playlistData;
  final IconData cubeIcon;
  final bool isArtist;

  @override
  _PlaylistPageState createState() => _PlaylistPageState();
}

class _PlaylistPageState extends State<PlaylistPage> {
  dynamic _playlist;

  /// Canonical (storage) order; `_playlist['list']` is always derived from it.
  List<dynamic> _originalPlaylistList = [];

  bool _isInitializingPlaylist = true;

  /// Playlist-seeded recommendations for eligible online custom playlists.
  Future<List>? _recommendedSongsFuture;

  /// Ytids added during this visit, removed from the fetched recommendations immediately.
  final Set<String> _addedRecommendedSongIds = {};

  /// Maximum recommendations rendered at once to bound artwork loads per frame.
  static const _visibleRecommendedSongsCount = 5;

  String? get _resolvedPlaylistId =>
      (_playlist?['ytid'] ?? _playlist?['id'])?.toString() ??
      widget.playlistData?['ytid']?.toString() ??
      widget.playlistId;

  // Sorting
  late PlaylistSortType _sortType = PlaylistSortType.values.firstWhere(
    (e) => e.name == playlistSortSetting,
    orElse: () => PlaylistSortType.default_,
  );

  // Search
  final ValueNotifier<String> _searchQueryNotifier = ValueNotifier('');
  late final TextEditingController _searchController;
  late final FocusNode _searchFocusNode;

  List _getSourceList(String searchQuery) {
    final list = _playlist?['list'] as List? ?? [];
    return filterSongsByQuery(list, searchQuery);
  }

  bool get _isArtistCatalogFailed =>
      widget.isArtist && _playlist?['catalogStatus'] == 'failed';

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController();
    _searchFocusNode = FocusNode();
    userCustomPlaylists.addListener(_onCustomPlaylistsChanged);
    userPlaylistFolders.addListener(_onCustomPlaylistsChanged);
    _initializePlaylist();
  }

  @override
  void dispose() {
    userCustomPlaylists.removeListener(_onCustomPlaylistsChanged);
    userPlaylistFolders.removeListener(_onCustomPlaylistsChanged);
    _searchController.dispose();
    _searchFocusNode.dispose();
    _searchQueryNotifier.dispose();
    super.dispose();
  }

  void _onCustomPlaylistsChanged() {
    final resolvedId = _resolvedPlaylistId;
    if (resolvedId == null || !mounted) return;
    for (final p in storedCustomPlaylists) {
      if ((p['ytid'] ?? p['id'])?.toString() == resolvedId) {
        if (mounted) {
          setState(() {
            _playlist = p;
            _adoptPlaylist(p);
          });
        }
        break;
      }
    }
  }

  Future<void> _initializePlaylist() async {
    try {
      final initialPlaylist = widget.playlistData;
      final resolvedId =
          initialPlaylist?['ytid']?.toString() ?? widget.playlistId;

      if (initialPlaylist != null) {
        _playlist = initialPlaylist;
        final playlistList = _playlist?['list'] as List?;
        final shouldFetchInitialPlaylist =
            playlistList == null || (!widget.isArtist && playlistList.isEmpty);
        if (shouldFetchInitialPlaylist && resolvedId != null) {
          _playlist =
              await getPlaylistInfoForWidget(
                resolvedId,
                isArtist: widget.isArtist,
                artistName: initialPlaylist?['title']?.toString(),
                artistImage: initialPlaylist?['image']?.toString(),
                sourceSongId: initialPlaylist?['sourceSongId']?.toString(),
                sourceVideoAuthor: initialPlaylist?['videoAuthor']?.toString(),
                preferredVerified: initialPlaylist?['isVerifiedArtist'] == true,
              ) ??
              initialPlaylist;
        }
      } else {
        _playlist = await getPlaylistInfoForWidget(
          resolvedId,
          isArtist: widget.isArtist,
          artistName: initialPlaylist?['title']?.toString(),
          artistImage: initialPlaylist?['image']?.toString(),
          sourceSongId: initialPlaylist?['sourceSongId']?.toString(),
          sourceVideoAuthor: initialPlaylist?['videoAuthor']?.toString(),
          preferredVerified: initialPlaylist?['isVerifiedArtist'] == true,
        );
      }

      if (_playlist != null && _playlist['list'] != null) {
        _adoptPlaylist(_playlist);
        // Play and the first rows start instantly once these are ready.
        prefetchSongStreamUrls(_originalPlaylistList, limit: 2);
      }
      _maybeLoadRecommendations();
    } catch (e, stackTrace) {
      logger.log(
        'Error initializing playlist:',
        error: e,
        stackTrace: stackTrace,
      );
      if (mounted) {
        showToast(context, context.l10n!.error);
      }
    } finally {
      _isInitializingPlaylist = false;
      if (mounted) {
        setState(() {});
      }
    }
  }

  bool get _custom => _playlist?['source'] == 'user-created';
  bool get _shared => _playlist?['isCollaborative'] == true;
  bool get _english => Localizations.localeOf(context).languageCode == 'en';
  bool _editing = false;
  bool _searching = false;
  Color _tint = const Color(0xff006b79);
  String? _coverKey;

  String get _playlistTitle => widget.isArtist
      ? normalizeArtistDisplayTitle(_playlist['title']?.toString() ?? '')
      : _playlist['title']?.toString() ?? '';

  Map get _cover => {..._playlist as Map, 'list': _originalPlaylistList};

  void _refreshTint() {
    final cover = _cover;
    final custom = cover['image']?.toString().trim();
    final uri = custom != null && custom.isNotEmpty && custom != 'null'
        ? custom
        : PlaylistCover.songArtwork(cover).expand((art) => art).firstOrNull;
    if (_coverKey == uri) return;
    _coverKey = uri;
    _tint = const Color(0xff006b79);
    if (uri == null) return;
    ArtworkColorExtractor.extractDominantColor(uri).then((value) {
      if (mounted &&
          _coverKey == uri &&
          value != ArtworkColorExtractor.defaultGradientColor) {
        setState(() => _tint = value);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_isInitializingPlaylist)
      return const Scaffold(body: Center(child: Spinner()));
    if (_playlist == null)
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(context.l10n!.error)),
      );
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final base = theme.scaffoldBackgroundColor;
    final edge = Color.alphaBlend(
      _tint.withValues(alpha: dark ? .35 : .12),
      base,
    );
    return Scaffold(
      body: CustomScrollView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        slivers: [
          PlaylistDetailBar(
            title: _playlistTitle,
            playlist: _cover,
            tint: _tint,
            edgeColor: edge,
            onBack: () =>
                Navigator.pop(context, widget.playlistData == _playlist),
            onMore:
                _custom ||
                    !offlineMode.value ||
                    _originalPlaylistList.isNotEmpty
                ? _showOptions
                : null,
            icon: widget.cubeIcon,
            isArtist: widget.isArtist,
          ),
          SliverToBoxAdapter(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [edge, base],
                  stops: const [0, .85],
                ),
              ),
              child: _buildHeaderSection(),
            ),
          ),
          if (_originalPlaylistList.isEmpty)
            EmptyPlaylistState(
              message: _isArtistCatalogFailed
                  ? context.l10n!.error
                  : context.l10n!.noSongsInPlaylist,
            )
          else if (_editing)
            _editList()
          else
            ValueListenableBuilder<String>(
              valueListenable: _searchQueryNotifier,
              builder: (context, query, _) {
                final songs = _getSourceList(query);
                if (songs.isEmpty)
                  return SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(context.l10n!.searchNoResults),
                    ),
                  );
                return SliverPadding(
                  padding: const EdgeInsetsDirectional.only(start: 16, end: 8),
                  sliver: SliverList.builder(
                    itemCount: songs.length,
                    itemBuilder: (context, index) =>
                        _buildSongListItem(songs[index], index, _custom, songs),
                  ),
                );
              },
            ),
          if (!_editing && !_searching)
            SliverPadding(
              padding: commonSingleChildScrollViewPadding,
              sliver: _buildRecommendedSongsSliver(),
            ),
          const SliverMiniPlayerBottomSpace(),
        ],
      ),
    );
  }

  Widget _editList() {
    Widget row(BuildContext context, int index) {
      final song = _originalPlaylistList[index] as Map;
      return Material(
        key: ObjectKey(song),
        color: Theme.of(context).scaffoldBackgroundColor,
        child: Row(
          children: [
            IconButton(
              tooltip: context.l10n!.removeFromPlaylist,
              icon: const Icon(Icons.remove_circle_outline),
              onPressed: () => _removeSong(song),
            ),
            SongArtworkWidget(
              metadata: mapToMediaItem(song),
              size: 44,
              borderRadius: 4,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      song['title']?.toString() ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      song['artist']?.toString() ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ),
            if (!_shared)
              ReorderableDragStartListener(
                index: index,
                child: const SizedBox.square(
                  dimension: 52,
                  child: Icon(Icons.drag_handle),
                ),
              ),
          ],
        ),
      );
    }

    if (_shared)
      return SliverList.builder(
        itemCount: _originalPlaylistList.length,
        itemBuilder: row,
      );
    return SliverReorderableList(
      itemCount: _originalPlaylistList.length,
      itemBuilder: row,
      onReorderItem: (from, to) {
        final id = _resolvedPlaylistId;
        if (id == null || from == to) return;
        final songs = List.of(_originalPlaylistList);
        songs.insert(to, songs.removeAt(from));
        final updated = updateStoredCustomPlaylist(id, {'list': songs});
        if (updated == null) {
          showToast(context, context.l10n!.error);
          return;
        }
        if (_sortType != PlaylistSortType.default_)
          _sortBy(PlaylistSortType.default_);
        unawaited(syncOfflinePlaylistMetadata(updated));
      },
    );
  }

  Widget _buildRecommendedSongsSliver() {
    final future = _recommendedSongsFuture;
    if (future == null) return const SliverToBoxAdapter();

    return SliverToBoxAdapter(
      child: AsyncLoader<List<dynamic>>(
        future: future,
        // Keep the section hidden when recommendations fail or are empty.
        loadingWidget: const SizedBox.shrink(),
        errorBuilder: (_, __, ___) => const SizedBox.shrink(),
        builder: (context, data) {
          // Cap rendered rows to limit simultaneous artwork loads; do not refetch or backfill.
          final visibleSongs = data
              .where(
                (song) => !_addedRecommendedSongIds.contains(
                  song['ytid']?.toString(),
                ),
              )
              .take(_visibleRecommendedSongsCount)
              .toList();
          if (visibleSongs.isEmpty) return const SizedBox.shrink();

          return Padding(
            padding: const EdgeInsets.only(top: 8),
            child: RecommendedSongsSection(
              title: context.l10n!.recommendedSongs,
              songs: visibleSongs,
              listKeyPrefix: 'playlist_recommended',
              onAddSong: _handleAddRecommendedSong,
            ),
          );
        },
      ),
    );
  }

  /// Adds a recommendation directly to the current playlist with one tap.
  Future<void> _handleAddRecommendedSong(Map song) async {
    final playlistId = _resolvedPlaylistId;
    if (playlistId == null) return;

    final result = await addSongInCustomPlaylist(context, playlistId, song);
    if (!mounted) return;
    showToast(context, result);

    if (result == context.l10n!.songAdded) {
      setState(() {
        _addedRecommendedSongIds.add(song['ytid']?.toString() ?? '');
      });
    }
  }

  void _setSearch(bool open) {
    setState(() {
      _editing = false;
      _searching = open;
      if (!open) {
        _searchFocusNode.unfocus();
        _searchController.clear();
        _searchQueryNotifier.value = '';
      }
    });
    if (open) _searchFocusNode.requestFocus();
  }

  void _sortBy(PlaylistSortType type) {
    setState(() {
      _sortType = type;
      playlistSortSetting = type.name;
      _applySort();
    });
    unawaited(
      addOrUpdateData<String>('settings', 'playlistSortType', type.name),
    );
  }

  String get _sortLabel => _english
      ? 'Sort'
      : Localizations.localeOf(context).languageCode == 'hi'
      ? 'क्रम'
      : _getSortTypeDisplayText(_sortType);

  void _chooseSort() {
    showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheet) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final type in PlaylistSortType.values)
                ListTile(
                  title: Text(_getSortTypeDisplayText(type)),
                  selected: _sortType == type,
                  trailing: _sortType == type ? const Icon(Icons.check) : null,
                  onTap: () {
                    Navigator.pop(sheet);
                    _sortBy(type);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _addSongs() {
    final id = _resolvedPlaylistId;
    if (id == null) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      useRootNavigator: true,
      showDragHandle: true,
      builder: (sheet) => FractionallySizedBox(
        heightFactor: .88,
        child: AddSongsSheet(
          playlistId: id,
          title: _playlistTitle,
          tracks: _originalPlaylistList,
        ),
      ),
    );
  }

  void _showOptions() {
    final l10n = context.l10n!;
    showMediaActions(
      context: context,
      artwork: PlaylistCover(playlist: _cover, size: 46),
      title: _playlistTitle,
      subtitle: _summary,
      actions: [
        if (_custom) ...[
          MediaActionRow(Icons.share_outlined, l10n.share, _share),
          MediaActionRow(Icons.edit_outlined, l10n.editPlaylist, _editDetails),
          if (!offlineMode.value || _shared)
            MediaActionRow(
              Icons.group_add_outlined,
              _shared ? 'Collaborator Settings & Invite' : 'Make Collaborative',
              _collaborate,
            ),
        ] else if (!offlineMode.value)
          MediaActionRow(Icons.sync, l10n.update, _handleSyncPlaylist),
        if (_originalPlaylistList.isNotEmpty) ...[
          if (!offlineMode.value)
            MediaActionRow(
              Icons.add_circle_outline,
              l10n.addToPlaylist,
              () => showAddToPlaylistDialog(
                context,
                songs: List.of(_playlist['list'] as List),
              ),
            ),
          MediaActionRow(Icons.search, l10n.search, () => _setSearch(true)),
          if (_originalPlaylistList.length > 1)
            MediaActionRow(Icons.swap_vert, _sortLabel, _chooseSort),
        ],
        if (_custom &&
            _resolvedPlaylistId != null &&
            (!offlineMode.value || !_shared))
          MediaActionRow(Icons.add, l10n.add, _addSongs),
      ],
    );
  }

  Future<void> _collaborate() async {
    if (_shared) {
      showCollaborativePlaylistShareDialog(context, _playlist);
      return;
    }
    final id = _resolvedPlaylistId;
    if (id == null) return;
    final result = await CollaborativePlaylistService.instance
        .makePlaylistCollaborative(id);
    if (!mounted) return;
    showToast(context, result.message);
    if (result.success) {
      _onCustomPlaylistsChanged();
      if (_shared) showCollaborativePlaylistShareDialog(context, _playlist);
    }
  }

  String get _summary {
    final count = _originalPlaylistList.length;
    final duration = playlistLength(_originalPlaylistList);
    return [
      if (widget.isArtist)
        context.l10n!.artist
      else if (_playlist['isAlbum'] == true)
        context.l10n!.album,
      if (!_english)
        '$count ${context.l10n!.songs}'
      else if (count == 1)
        '1 song'
      else
        '$count songs',
      if (duration != null) duration,
    ].join(' • ');
  }

  String? get _owner {
    final value =
        (_playlist['ownerName'] ?? _playlist['author'] ?? _playlist['artist'])
            ?.toString()
            .trim();
    if (value != null && value.isNotEmpty && value != 'null') return value;
    if (!_custom) return null;
    if (_shared) return context.l10n!.playlist;
    return accountDisplayName(CloudSyncService.instance.currentUser.value) ??
        (_english ? 'You' : context.l10n!.library);
  }

  Widget _buildHeaderSection() {
    final count = _originalPlaylistList.length;
    final l10n = context.l10n!;
    final owner = _owner;
    final theme = Theme.of(context);
    final color = theme.colorScheme;
    final canAdd =
        _custom &&
        _resolvedPlaylistId != null &&
        (!offlineMode.value || !_shared);
    final leading = <Widget>[
      if (!_custom && _resolvedPlaylistId != null && !offlineMode.value)
        PlaylistLikeButton(
          playlistId: _resolvedPlaylistId!,
          playlistData: () => _playlist,
        ),
      if (count > 0) _buildDownloadButton(),
      if (_custom)
        IconButton(
          icon: const Icon(Icons.share_outlined),
          tooltip: l10n.share,
          onPressed: _share,
        ),
      if (!_custom && !offlineMode.value) ...[
        PlaylistAddToPlaylistButton(resolvePlaylist: () async => _playlist),
        IconButton(
          icon: const Icon(Icons.sync),
          tooltip: l10n.update,
          onPressed: _handleSyncPlaylist,
        ),
      ],
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: commonSingleChildScrollViewPadding,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _playlistTitle,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                  letterSpacing: -.6,
                  height: 1.15,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              if (owner != null)
                Row(
                  children: [
                    if (_custom && (!offlineMode.value || _shared))
                      IconButton(
                        tooltip: _shared
                            ? 'Collaborator Settings & Invite'
                            : 'Make Collaborative',
                        style: IconButton.styleFrom(
                          minimumSize: const Size(30, 38),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          padding: EdgeInsets.zero,
                          alignment: AlignmentDirectional.centerStart,
                        ),
                        onPressed: _collaborate,
                        icon: const Icon(Icons.add_circle_outline, size: 23),
                      ),
                    if (!_custom || (offlineMode.value && !_shared))
                      const SizedBox(height: 38),
                    CircleAvatar(
                      radius: 11,
                      backgroundColor: const Color(0xffff8a49),
                      child: Text(
                        owner.characters.first.toUpperCase(),
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          color: Colors.black,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        owner,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                )
              else
                const SizedBox(height: 10),
              if (_shared)
                InkWell(
                  onTap: _collaborate,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      'Collaborative • ${((_playlist['collaborators'] as List?) ?? []).length} members',
                      style: TextStyle(
                        color: color.primary,
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ),
              Row(
                children: [
                  Icon(
                    _shared
                        ? Icons.people_outline
                        : _custom
                        ? Icons.lock_outline
                        : Icons.public,
                    color: color.onSurfaceVariant,
                    size: 15,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _summary,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: color.onSurfaceVariant,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(6, 4, 16, 2),
          child: count > 0
              ? PlaylistActionButtons(
                  compact: true,
                  leading: leading,
                  onPlay: () => audioHandler.playPlaylistSong(
                    playlist: _playlist,
                    songIndex: 0,
                    shuffle: false,
                  ),
                  onShuffle: () => audioHandler.playPlaylistSong(
                    playlist: _playlist,
                    songIndex: 0,
                    shuffle: true,
                  ),
                )
              : Row(children: leading),
        ),
        if (canAdd || count > 0)
          SingleChildScrollView(
            padding: commonSingleChildScrollViewPadding,
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                if (canAdd && !_editing)
                  PlaylistPill(Icons.add, l10n.add, _addSongs),
                if (_custom && count > 0)
                  PlaylistPill(
                    _editing ? Icons.check : Icons.format_list_bulleted,
                    _editing
                        ? MaterialLocalizations.of(context).okButtonLabel
                        : _english
                        ? 'Edit'
                        : l10n.editPlaylist,
                    () {
                      final edit = !_editing;
                      if (_searching) _setSearch(false);
                      setState(() => _editing = edit);
                    },
                    selected: _editing,
                  ),
                if (_custom && !_editing)
                  PlaylistPill(
                    Icons.edit_outlined,
                    _english ? 'Name & details' : l10n.playlistName,
                    _editDetails,
                  ),
                if (!_editing && count > 1)
                  PlaylistPill(
                    Icons.swap_vert,
                    _sortType == PlaylistSortType.default_
                        ? _sortLabel
                        : _getSortTypeDisplayText(_sortType),
                    _chooseSort,
                    selected: _sortType != PlaylistSortType.default_,
                  ),
                if (!_editing && count > 0)
                  PlaylistPill(
                    Icons.search,
                    l10n.search,
                    () => _setSearch(!_searching),
                    selected: _searching,
                  ),
              ],
            ),
          ),
        if (_searching)
          Padding(
            padding: commonSingleChildScrollViewPadding,
            child: Row(
              children: [
                Expanded(
                  child: SearchBarSection(
                    controller: _searchController,
                    focusNode: _searchFocusNode,
                    onSearchChanged: (value) =>
                        _searchQueryNotifier.value = value,
                    labelText: l10n.search,
                  ),
                ),
                IconButton(
                  onPressed: () => _setSearch(false),
                  tooltip: l10n.cancel,
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
        const SizedBox(height: 6),
      ],
    );
  }

  Future<void> _share() async {
    try {
      final encodedPlaylist = PlaylistSharingService.encodePlaylist(_playlist);
      final url = 'vybe://playlist/custom/$encodedPlaylist';
      await Clipboard.setData(ClipboardData(text: url));
      if (mounted) {
        showToast(context, context.l10n!.linkCopied);
      }
    } catch (e, stackTrace) {
      logger.log('Error sharing playlist', error: e, stackTrace: stackTrace);
      if (mounted) {
        showToast(context, context.l10n!.error);
      }
    }
  }

  Future<void> _editDetails() async {
    final result = await showDialog<Map?>(
      context: context,
      builder: (context) => EditPlaylistDialog(playlistData: _playlist),
    );

    if (result == null || !mounted) return;
    final playlistId = _resolvedPlaylistId;
    if (playlistId == null || playlistId.isEmpty || playlistId == 'null') {
      showToast(context, context.l10n!.error);
      return;
    }
    final updated =
        updateStoredCustomPlaylist(playlistId, result) ??
        {..._playlist, ...result, 'ytid': playlistId};
    unawaited(syncOfflinePlaylistMetadata(updated));
    setState(() => _adoptPlaylist(updated));
    showToast(context, context.l10n!.playlistUpdated);
  }

  Widget _buildDownloadButton() {
    final playlistId = _playlist?['ytid']?.toString() ?? widget.playlistId;
    if (playlistId == null || playlistId.isEmpty) {
      return const SizedBox.shrink();
    }

    return PlaylistDownloadButton(
      playlistId: playlistId,
      songs: _playlist?['list'] as List? ?? const [],
      resolvePlaylist: () async => _playlist,
    );
  }

  void _handleSyncPlaylist() async {
    final playlistId = _playlist?['ytid']?.toString();
    if (playlistId == null || playlistId.isEmpty) return;

    if (offlineMode.value &&
        offlinePlaylistService.isPlaylistDownloaded(playlistId)) {
      if (mounted) {
        showToast(context, context.l10n!.removeOffline);
      }
      return;
    }

    // Artists/releases aren't built-in playlists; refresh by dropping their cache entry.
    final isCachedPage = widget.isArtist || playlistId.startsWith('MPRE');
    final updated = widget.isArtist
        ? await getPlaylistInfoForWidget(
            playlistId,
            isArtist: true,
            artistName: _playlist?['title']?.toString(),
            artistImage: _playlist?['image']?.toString(),
            preferredVerified: _playlist?['isVerifiedArtist'] == true,
            forceRefresh: true,
          )
        : isCachedPage
        ? await getPlaylistInfoForWidget(playlistId, forceRefresh: true)
        : await updatePlaylistList(context, playlistId);
    if (updated?['catalogStatus'] == 'failed') {
      if (mounted) showToast(context, context.l10n!.error);
      return;
    }
    if (updated != null && mounted) {
      setState(() => _adoptPlaylist(updated));
      if (isCachedPage) {
        showToast(context, context.l10n!.playlistUpdated);
      }
    }
  }

  /// Removes [song] from the canonical list (and storage), then re-derives the view.
  void _removeSong(Map song) {
    final songId = (song['ytid'] ?? song['id'])?.toString();
    final exactIndex = _originalPlaylistList.indexWhere(
      (candidate) => identical(candidate, song),
    );
    final canonicalIndex = exactIndex >= 0
        ? exactIndex
        : _originalPlaylistList.indexWhere(
            (s) => s is Map && (s['ytid'] ?? s['id'])?.toString() == songId,
          );
    if (canonicalIndex == -1) return;

    // Persist in canonical order, never the sorted view order.
    final canonicalPlaylist = {..._playlist, 'list': _originalPlaylistList};
    if (!removeSongFromPlaylist(
      canonicalPlaylist,
      song,
      removeOneAtIndex: canonicalIndex,
    )) {
      return;
    }
    _updateSongsListOnRemove(
      canonicalPlaylist['list'] as List,
      canonicalIndex,
      song,
    );
  }

  void _updateSongsListOnRemove(
    List<dynamic> updatedSongs,
    int indexToRestore,
    Map songToRemove,
  ) {
    _originalPlaylistList = updatedSongs;
    if (updatedSongs.isEmpty) _editing = false;
    _refreshTint();
    _applySort();
    final playlistId = (_playlist['ytid'] ?? _playlist['id'])?.toString();
    if (playlistId == null) {
      if (mounted) setState(() {});
      return;
    }
    if (mounted) {
      setState(() {});
      showToastWithButton(
        context,
        context.l10n!.songRemoved,
        context.l10n!.undo.toUpperCase(),
        () async {
          if (!mounted) return;
          final result = await addSongInCustomPlaylist(
            context,
            playlistId,
            songToRemove,
            indexToInsert: indexToRestore,
          );
          if (mounted && result != context.l10n!.songAdded) {
            showToast(context, result);
          }
        },
      );
    } else {
      logger.log(
        '(_updateSongsListOnRemove): Widget not mounted, cannot show undo toast.',
      );
    }
  }

  String _getSortTypeDisplayText(PlaylistSortType type) {
    switch (type) {
      case PlaylistSortType.default_:
        return context.l10n!.default_;
      case PlaylistSortType.title:
        return context.l10n!.name;
      case PlaylistSortType.artist:
        return context.l10n!.artist;
      case PlaylistSortType.dateAdded:
        return context.l10n!.dateAdded;
    }
  }

  /// Loads recommendations only for non-empty online user-created playlists.
  void _maybeLoadRecommendations() {
    final isUserCreated = _playlist?['source'] == 'user-created';
    final songs = _playlist?['list'] as List? ?? const [];
    final playlistId = _resolvedPlaylistId;

    if (isUserCreated &&
        !offlineMode.value &&
        songs.isNotEmpty &&
        playlistId != null) {
      _recommendedSongsFuture = getRecommendedSongsForPlaylist(
        playlistId,
        songs,
      );
    } else {
      _recommendedSongsFuture = null;
    }
  }

  /// Copy source, snapshot its canonical order and apply the current sort.
  /// Prevents sorting changes from affecting shared cached playlist data.
  void _adoptPlaylist(dynamic source) {
    if (source is! Map) {
      _playlist = source;
      _originalPlaylistList = <dynamic>[];
      return;
    }
    _playlist = Map<String, dynamic>.from(source);
    final list = source['list'];
    _originalPlaylistList = list is List
        ? List<dynamic>.from(list)
        : <dynamic>[];
    // Older cached albums contain plain tracks without a link back to the
    // release. Enrich copies, keeping the shared playlist/cache untouched.
    if (source['isAlbum'] == true && _resolvedPlaylistId != null) {
      _originalPlaylistList = [
        for (final song in _originalPlaylistList.whereType<Map>())
          {'albumId': _resolvedPlaylistId, 'album': _playlistTitle, ...song},
      ];
    }
    _applySort();
    _refreshTint();
  }

  /// Rebuilds the displayed list from the canonical list for [_sortType].
  void _applySort() {
    if (_playlist is! Map || _playlist['list'] == null) return;

    _playlist['list'] = switch (_sortType) {
      PlaylistSortType.default_ => List<dynamic>.of(_originalPlaylistList),
      PlaylistSortType.title => sortSongsByKey(_originalPlaylistList, 'title'),
      PlaylistSortType.artist => sortSongsByKey(
        _originalPlaylistList,
        'artist',
      ),
      PlaylistSortType.dateAdded => sortSongsNewestFirst(_originalPlaylistList),
    };
  }

  Widget _buildSongListItem(
    Map song,
    int index,
    bool isRemovable,
    List sourceList,
  ) {
    final totalItems = sourceList.length;
    final borderRadius = getItemBorderRadius(index, totalItems);
    final isUserCreatedPlaylist = _playlist?['source'] == 'user-created';
    final playlistId = isUserCreatedPlaylist ? _resolvedPlaylistId : null;
    final songId = (song['ytid'] ?? song['id'])?.toString();
    final isSearching = _searchQueryNotifier.value.isNotEmpty;
    final fullIndex = isSearching && songId != null
        ? PlaylistUtils.findSongIndexByYtid(_playlist, songId)
        : index;

    if (isSearching && fullIndex == -1) {
      logger.log('Warning: Song $songId not found in full playlist');
    }

    return SongBar(
      song,
      true,
      key: listItemKey('playlist_song', index, song),
      artworkSize: 46,
      barPadding: const EdgeInsets.symmetric(vertical: 7),
      onRemove: isRemovable ? () => _removeSong(song) : null,
      onPlay: () {
        audioHandler.playPlaylistSong(
          playlist: _playlist,
          songIndex: fullIndex != -1 ? fullIndex : index,
        );
      },
      borderRadius: borderRadius,
      playlistId: playlistId,
      onRenamed: () => setState(() {}),
    );
  }
}
