import 'package:audio_service/audio_service.dart';
import 'package:rxdart/rxdart.dart';

/// The system media session keeps identifying the loaded decoder until a new
/// track is ready. The UI can preview the selected queue entry immediately.
typedef PlayerItem = ({MediaItem? item, bool pending});

PlayerItem playerItem(AudioHandler handler) {
  final loaded = handler.mediaItem.valueOrNull;
  final state = handler.playbackState.valueOrNull;
  final index = state?.queueIndex;
  final queue = handler.queue.valueOrNull;
  if (state?.processingState == AudioProcessingState.loading &&
      index != null &&
      index >= 0 &&
      queue != null &&
      index < queue.length) {
    final target = queue[index];
    if (target.id != loaded?.id) return (item: target, pending: true);
  }
  return (item: loaded, pending: false);
}

Stream<PlayerItem> watchPlayerItem(AudioHandler handler) =>
    Rx.merge<Object?>([
          handler.mediaItem,
          handler.queue,
          handler.playbackState
              .map((s) => (s.processingState, s.queueIndex))
              .distinct(),
        ])
        .map((_) => playerItem(handler))
        .distinct(
          (a, b) => identical(a.item, b.item) && a.pending == b.pending,
        );
