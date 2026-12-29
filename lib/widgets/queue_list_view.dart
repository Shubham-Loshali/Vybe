import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vybe/extensions/l10n.dart';
import 'package:vybe/main.dart';
import 'package:vybe/services/data_manager.dart';
import 'package:vybe/services/settings_manager.dart';
import 'package:vybe/utilities/flutter_toast.dart';
import 'package:vybe/widgets/confirmation_dialog.dart';
import 'package:vybe/widgets/now_playing/bottom_actions_row.dart'
    show showSleepTimerDialog;
import 'package:vybe/widgets/playlist_artwork.dart';

Future<void> showQueueSheet(BuildContext context) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  backgroundColor: Theme.of(context).brightness == Brightness.dark
      ? const Color(0xff202020)
      : Theme.of(context).colorScheme.surface,
  shape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
  ),
  builder: (_) => const FractionallySizedBox(
    heightFactor: .72,
    child: SafeArea(top: false, child: QueueWidget(isBottomSheet: true)),
  ),
);

class QueueWidget extends StatefulWidget {
  const QueueWidget({super.key, this.isBottomSheet = false});

  final bool isBottomSheet;

  @override
  State<QueueWidget> createState() => _QueueWidgetState();
}

class _QueueWidgetState extends State<QueueWidget> {
  List<Map> _queue = [];
  late StreamSubscription<List<Map>> _subscription;
  late StreamSubscription<MediaItem?> _mediaSubscription;
  bool _history = false;
  bool _isDismissing = false;
  bool _hasScrolledToInitial = false;
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _subscription = audioHandler.queueAsMapStream.listen((queue) {
      if (mounted && !_isDismissing) {
        setState(() {
          _queue = List<Map>.from(queue);
        });
        if (!_hasScrolledToInitial && queue.isNotEmpty) {
          _hasScrolledToInitial = true;
          if (!widget.isBottomSheet) _scrollToCurrentSong();
        }
      }
    });
    // listen to mediaItem changes UI reflects current song accurately.
    _mediaSubscription = audioHandler.mediaItem
        .distinct((prev, next) => prev?.id == next?.id)
        .listen((_) {
          if (mounted && !_isDismissing) setState(() {});
        });
  }

  void _scrollToCurrentSong() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      final currentIndex = audioHandler.currentQueueIndex;
      if (currentIndex <= 0) return;
      const estimatedItemHeight = 68.0;
      const topPadding = 4.0;
      final targetOffset = currentIndex * estimatedItemHeight + topPadding;
      final clampedOffset = targetOffset.clamp(
        0.0,
        _scrollController.position.maxScrollExtent,
      );
      _scrollController.animateTo(
        clampedOffset,
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  void dispose() {
    _subscription.cancel();
    _mediaSubscription.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final currentIndex = audioHandler.currentQueueIndex;

    if (widget.isBottomSheet) {
      final valid = currentIndex >= 0 && currentIndex < _queue.length;
      final current = valid ? _queue[currentIndex] : null;
      final offset = valid && !_history ? currentIndex + 1 : 0;
      final l = context.l10n!;
      return Column(
        children: [
          Container(
            margin: const EdgeInsets.symmetric(vertical: 10),
            width: 34,
            height: 4,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(4),
              color: colorScheme.onSurface.withValues(alpha: .32),
            ),
          ),
          Expanded(
            child: _queue.isEmpty
                ? Center(child: Text(l.noSongsInQueue))
                : _buildList(
                    context,
                    colorScheme,
                    currentIndex,
                    closeOnTap: true,
                    offset: offset,
                    header: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      l.queue,
                                      style: const TextStyle(
                                        fontSize: 20,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                    Text(
                                      current?['queueSourceTitle']
                                              ?.toString() ??
                                          '${_queue.length} ${l.songs.toLowerCase()}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: colorScheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (currentIndex > 0)
                                IconButton(
                                  tooltip: l.recentlyPlayed,
                                  isSelected: _history,
                                  onPressed: () =>
                                      setState(() => _history = !_history),
                                  icon: const Icon(Icons.history),
                                ),
                              IconButton(
                                tooltip: l.clearQueue,
                                onPressed: () => _confirmClearQueue(context),
                                icon: const Icon(Icons.playlist_remove),
                              ),
                            ],
                          ),
                          if (current != null)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              child: Row(
                                children: [
                                  _ArtworkThumbnail(
                                    song: current,
                                    size: 48,
                                    radius: 4,
                                    colorScheme: colorScheme,
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          current['title']?.toString() ?? '',
                                          style: TextStyle(
                                            fontSize: 16,
                                            fontWeight: FontWeight.w600,
                                            color: colorScheme.primary,
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        Text(
                                          current['artist']?.toString() ?? '',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: colorScheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  StreamBuilder<PlaybackState>(
                                    stream: audioHandler.playbackState,
                                    initialData:
                                        audioHandler.playbackState.value,
                                    builder: (_, snap) {
                                      final playing =
                                          snap.data?.playing ?? false;
                                      return IconButton.filled(
                                        tooltip: playing ? l.pause : l.play,
                                        style: IconButton.styleFrom(
                                          backgroundColor:
                                              colorScheme.onSurface,
                                          foregroundColor: colorScheme.surface,
                                        ),
                                        onPressed: playing
                                            ? audioHandler.pause
                                            : audioHandler.play,
                                        icon: Icon(
                                          playing
                                              ? Icons.pause
                                              : Icons.play_arrow,
                                        ),
                                      );
                                    },
                                  ),
                                ],
                              ),
                            ),
                          ValueListenableBuilder(
                            valueListenable: shuffleNotifier,
                            builder: (_, shuffle, __) => Text(
                              _history
                                  ? 'Full queue'
                                  : shuffle
                                  ? 'Shuffling from'
                                  : 'Up next',
                              style: TextStyle(
                                color: colorScheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
          ),
          if (_queue.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 6, 24, 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Flexible(
                    child: ValueListenableBuilder(
                      valueListenable: shuffleNotifier,
                      builder: (_, enabled, __) => _control(
                        l.shuffle,
                        Icons.shuffle,
                        enabled,
                        () => audioHandler.setShuffleMode(
                          enabled
                              ? AudioServiceShuffleMode.none
                              : AudioServiceShuffleMode.all,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: ValueListenableBuilder(
                      valueListenable: sleepTimerNotifier,
                      builder: (_, duration, __) => _control(
                        'Timer',
                        Icons.timer_outlined,
                        duration != null && duration != Duration.zero,
                        () => showSleepTimerDialog(context),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      );
    }

    return Column(
      children: [
        _buildHeader(context, colorScheme, textTheme, compact: false),
        Divider(
          height: 1,
          thickness: 1,
          color: colorScheme.outlineVariant.withValues(alpha: 0.5),
          indent: 8,
          endIndent: 8,
        ),
        Expanded(
          child: _queue.isEmpty
              ? _buildEmptyState(context, colorScheme, textTheme)
              : _buildList(context, colorScheme, currentIndex),
        ),
      ],
    );
  }

  Future<void> _shuffleQueue() async {
    await audioHandler.shuffleQueue();
    if (mounted && _scrollController.hasClients) {
      unawaited(
        _scrollController.animateTo(
          0,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        ),
      );
    }
  }

  void _confirmClearQueue(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (_) => ConfirmationDialog(
        confirmationMessage: context.l10n!.clearQueueQuestion,
        submitMessage: context.l10n!.clear,
        isDangerous: true,
        onCancel: () => Navigator.pop(context),
        onSubmit: () {
          Navigator.pop(context);
          audioHandler.clearQueue();
          if (widget.isBottomSheet) Navigator.pop(context);
        },
      ),
    );
  }

  Widget _buildHeader(
    BuildContext context,
    ColorScheme colorScheme,
    TextTheme textTheme, {
    required bool compact,
  }) {
    return Padding(
      padding: compact
          ? const EdgeInsets.only(left: 10, right: 8, bottom: 12)
          : const EdgeInsets.fromLTRB(8, 8, 8, 16),
      child: Row(
        children: [
          Container(
            padding: EdgeInsets.all(compact ? 8 : 10),
            decoration: BoxDecoration(
              color: colorScheme.primaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              FluentIcons.apps_list_24_regular,
              color: colorScheme.onPrimaryContainer,
              size: compact ? 20.0 : 22.0,
            ),
          ),
          SizedBox(width: compact ? 12 : 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  context.l10n!.queue,
                  style: compact
                      ? TextStyle(
                          color: colorScheme.onSurface,
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                        )
                      : textTheme.titleMedium?.copyWith(
                          color: colorScheme.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                ),
                if (_queue.isNotEmpty)
                  Text(
                    '${_queue.length} ${context.l10n!.songs.toLowerCase()}',
                    style: compact
                        ? TextStyle(
                            color: colorScheme.onSurfaceVariant,
                            fontSize: 13,
                          )
                        : textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                  ),
              ],
            ),
          ),
          if (_queue.length > 1)
            IconButton.filledTonal(
              onPressed: _shuffleQueue,
              icon: const Icon(FluentIcons.arrow_shuffle_24_filled, size: 18),
              tooltip: context.l10n!.shuffle,
              visualDensity: VisualDensity.compact,
            ),
          if (_queue.isNotEmpty) ...[
            const SizedBox(width: 8),
            FilledButton.tonalIcon(
              onPressed: () => _confirmClearQueue(context),
              icon: const Icon(FluentIcons.dismiss_24_regular, size: 18),
              label: Text(context.l10n!.clear),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                visualDensity: VisualDensity.compact,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _control(
    String title,
    IconData icon,
    bool active,
    VoidCallback action,
  ) {
    final colors = Theme.of(context).colorScheme;
    return FilledButton.tonal(
      style: FilledButton.styleFrom(
        minimumSize: const Size(120, 54),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
        backgroundColor: colors.onSurface.withValues(alpha: .10),
        foregroundColor: active ? colors.primary : colors.onSurface,
      ),
      onPressed: action,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 21),
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(
    BuildContext context,
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHighest,
                shape: BoxShape.circle,
              ),
              child: Icon(
                FluentIcons.music_note_1_24_regular,
                color: colorScheme.onSurfaceVariant,
                size: 40,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              context.l10n!.noSongsInQueue,
              style: textTheme.titleMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  String _queueEntryKey(Map song, int index) {
    final entryId = song['queueEntryId']?.toString() ?? song['ytid'];
    return song['queueEntryId']?.toString() ?? '${entryId}_$index';
  }

  Widget _buildList(
    BuildContext context,
    ColorScheme colorScheme,
    int currentIndex, {
    bool closeOnTap = false,
    int offset = 0,
    Widget? header,
  }) {
    return ReorderableListView.builder(
      header: header,
      scrollController: _scrollController,
      buildDefaultDragHandles: false,
      padding: const EdgeInsets.only(top: 4, bottom: 24, left: 8, right: 8),
      footer: AutoplaySuggestions(
        // Reload when the song changes or the queue grows or shrinks, since
        // queued songs are left out of the suggestions.
        key: ValueKey('${audioHandler.mediaItem.value?.id}_${_queue.length}'),
        closeOnTap: closeOnTap,
      ),
      itemCount: _queue.length - offset,
      onReorderItem: (from, to) {
        final oldIndex = from + offset;
        final newIndex = to + offset;
        final movingId =
            _queue[oldIndex]['queueEntryId']?.toString() ??
            'legacy_${_queue[oldIndex]['ytid']}_$oldIndex';

        setState(() {
          final item = _queue.removeAt(oldIndex);
          var insertIndex = newIndex;
          if (insertIndex < 0) insertIndex = 0;
          if (insertIndex > _queue.length) insertIndex = _queue.length;
          _queue.insert(insertIndex, item);
        });

        final actualIndex = _queue.indexWhere(
          (item) => item['queueEntryId']?.toString() == movingId,
        );
        audioHandler.reorderQueueById(movingId, actualIndex);
      },
      proxyDecorator: (child, index, animation) => Material(
        elevation: 8,
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        shadowColor: colorScheme.shadow.withValues(alpha: 0.35),
        child: child,
      ),
      itemBuilder: (context, visibleIndex) {
        final index = visibleIndex + offset;
        final song = _queue[index];
        final isCurrentSong = index == currentIndex;
        final queueEntryId = _queueEntryKey(song, index);
        return QueueTile(
          key: ValueKey(queueEntryId),
          song: song,
          index: visibleIndex,
          queueEntryId: queueEntryId,
          isCurrentSong: isCurrentSong,
          colorScheme: colorScheme,
          onTap: () {
            audioHandler.skipToSong(index);
            if (closeOnTap) Navigator.pop(context);
          },
          confirmDismiss: (_) async {
            _isDismissing = true;
            return true;
          },
          onDismissed: () {
            final actualIndex = _queue.indexWhere(
              (item) =>
                  _queueEntryKey(item, _queue.indexOf(item)) == queueEntryId,
            );
            if (actualIndex == -1) {
              _isDismissing = false;
              return;
            }
            setState(() {
              _isDismissing = false;
              _queue.removeAt(actualIndex);
            });
            audioHandler.removeFromQueue(actualIndex);
          },
        );
      },
    );
  }
}

class QueueTile extends StatelessWidget {
  const QueueTile({
    super.key,
    required this.song,
    required this.index,
    required this.queueEntryId,
    required this.isCurrentSong,
    required this.colorScheme,
    required this.onTap,
    required this.onDismissed,
    this.confirmDismiss,
  });

  final Map song;
  final int index;
  final String queueEntryId;
  final bool isCurrentSong;
  final ColorScheme colorScheme;
  final VoidCallback onTap;
  final VoidCallback onDismissed;
  final Future<bool?> Function(DismissDirection)? confirmDismiss;

  static const double _artSize = 46;
  static const double _artRadius = 4;

  @override
  Widget build(BuildContext context) {
    return Dismissible(
      key: ValueKey(queueEntryId),
      confirmDismiss: confirmDismiss,
      onDismissed: (_) => onDismissed(),
      background: _DismissBackground(
        alignment: Alignment.centerLeft,
        colorScheme: colorScheme,
      ),
      secondaryBackground: _DismissBackground(
        alignment: Alignment.centerRight,
        colorScheme: colorScheme,
      ),
      child: Material(
        color: isCurrentSong
            ? colorScheme.primaryContainer.withValues(alpha: 0.45)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          splashColor: Colors.transparent,
          highlightColor: colorScheme.onSurface.withValues(alpha: 0.06),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
            child: Row(
              children: [
                _ArtworkThumbnail(
                  song: song,
                  size: _artSize,
                  radius: _artRadius,
                  colorScheme: colorScheme,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        song['title']?.toString() ?? '',
                        style: TextStyle(
                          color: isCurrentSong
                              ? colorScheme.primary
                              : colorScheme.onSurface,
                          fontSize: 14,
                          fontWeight: isCurrentSong
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        song['artist']?.toString() ?? '',
                        style: TextStyle(
                          color: colorScheme.onSurfaceVariant,
                          fontSize: 12,
                          fontWeight: FontWeight.w400,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (isCurrentSong) ...[
                  Icon(
                    FluentIcons.music_note_2_24_regular,
                    color: colorScheme.primary,
                    size: 16,
                  ),
                  const SizedBox(width: 6),
                ],
                ReorderableDragStartListener(
                  index: index,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 14,
                    ),
                    child: Icon(
                      FluentIcons.re_order_24_regular,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Songs similar to the current one that autoplay will play once the queue
/// ends, shown under the queue with a switch to turn autoplay on or off.
class AutoplaySuggestions extends StatefulWidget {
  const AutoplaySuggestions({super.key, this.closeOnTap = false});

  final bool closeOnTap;

  @override
  State<AutoplaySuggestions> createState() => _AutoplaySuggestionsState();
}

class _AutoplaySuggestionsState extends State<AutoplaySuggestions> {
  Future<List<Map>>? _suggestions;

  @override
  void initState() {
    super.initState();
    playNextSongAutomatically.addListener(_reload);
    offlineMode.addListener(_reload);
    _suggestions = _load();
  }

  @override
  void dispose() {
    playNextSongAutomatically.removeListener(_reload);
    offlineMode.removeListener(_reload);
    super.dispose();
  }

  Future<List<Map>>? _load() =>
      playNextSongAutomatically.value && !offlineMode.value
      ? audioHandler.upcomingSuggestions()
      : null;

  void _reload() {
    if (mounted) setState(() => _suggestions = _load());
  }

  void _setAutoplay(bool value) {
    playNextSongAutomatically.value = value;
    addOrUpdateData<bool>('settings', 'playNextSongAutomatically', value);
  }

  @override
  Widget build(BuildContext context) {
    if (offlineMode.value || audioHandler.mediaItem.value == null) {
      return const SizedBox.shrink();
    }
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n!;
    final enabled = playNextSongAutomatically.value;

    return Padding(
      padding: const EdgeInsets.only(top: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 12, right: 4, bottom: 6),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.autoplaySimilarSongs,
                        style: TextStyle(
                          color: colorScheme.onSurface,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        enabled
                            ? l10n.autoplaySimilarSongsHint
                            : l10n.autoplayTurnOnHint,
                        style: TextStyle(
                          color: colorScheme.onSurfaceVariant,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                Switch(value: enabled, onChanged: _setAutoplay),
              ],
            ),
          ),
          if (enabled)
            FutureBuilder<List<Map>>(
              future: _suggestions,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return Column(
                    children: List.generate(
                      3,
                      (_) => _SuggestionPlaceholder(colorScheme: colorScheme),
                    ),
                  );
                }
                final songs = snapshot.data ?? const [];
                return Column(
                  children: [
                    for (final song in songs)
                      _SuggestionTile(
                        song: song,
                        colorScheme: colorScheme,
                        onTap: () {
                          audioHandler.playSuggestion(song);
                          if (widget.closeOnTap) Navigator.pop(context);
                        },
                        onAdd: () {
                          audioHandler.addToQueue(song);
                          showToast(context, l10n.addedToQueue);
                        },
                      ),
                  ],
                );
              },
            ),
        ],
      ),
    );
  }
}

class _SuggestionTile extends StatelessWidget {
  const _SuggestionTile({
    required this.song,
    required this.colorScheme,
    required this.onTap,
    required this.onAdd,
  });

  final Map song;
  final ColorScheme colorScheme;
  final VoidCallback onTap;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsets.only(left: 12, top: 8, bottom: 8),
        child: Row(
          children: [
            _ArtworkThumbnail(
              song: song,
              size: QueueTile._artSize,
              radius: QueueTile._artRadius,
              colorScheme: colorScheme,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    song['title']?.toString() ?? '',
                    style: TextStyle(
                      color: colorScheme.onSurface.withValues(alpha: 0.85),
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    song['artist']?.toString() ?? '',
                    style: TextStyle(
                      color: colorScheme.onSurfaceVariant,
                      fontSize: 12,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            IconButton(
              onPressed: onAdd,
              tooltip: context.l10n!.addToQueue,
              icon: Icon(
                FluentIcons.add_circle_24_regular,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SuggestionPlaceholder extends StatelessWidget {
  const _SuggestionPlaceholder({required this.colorScheme});

  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) {
    final fill = colorScheme.surfaceContainerHighest;
    Widget bar(double width, double height) => Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(4),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        children: [
          Container(
            width: QueueTile._artSize,
            height: QueueTile._artSize,
            decoration: BoxDecoration(
              color: fill,
              borderRadius: BorderRadius.circular(QueueTile._artRadius),
            ),
          ),
          const SizedBox(width: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [bar(150, 12), const SizedBox(height: 6), bar(90, 10)],
          ),
        ],
      ),
    );
  }
}

class _ArtworkThumbnail extends StatelessWidget {
  const _ArtworkThumbnail({
    required this.song,
    required this.size,
    required this.radius,
    required this.colorScheme,
  });

  final Map song;
  final double size;
  final double radius;
  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) {
    final art = [
      song['artworkPath'],
      song['artWorkPath'],
      song['lowResImage'],
      song['image'],
      song['highResImage'],
    ].whereType<String>().where((s) => s.isNotEmpty && s != 'null').firstOrNull;
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: PlaylistArtwork(
        playlistArtwork: art,
        size: size,
        cubeIcon: Icons.music_note,
      ),
    );
  }
}

class _DismissBackground extends StatelessWidget {
  const _DismissBackground({
    required this.alignment,
    required this.colorScheme,
  });

  final Alignment alignment;
  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) {
    return Container(
      alignment: alignment,
      padding: const EdgeInsets.symmetric(horizontal: 20),
      decoration: BoxDecoration(
        color: colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Icon(
        FluentIcons.delete_24_regular,
        color: colorScheme.onErrorContainer,
        size: 22,
      ),
    );
  }
}
