import 'dart:async';

/// Each queue entry gets a limited retry budget. A successful reload alone
/// does not reset it, since a broken server may fail just after every load.
class PlaybackRecovery {
  PlaybackRecovery({this.retryDelay = const Duration(seconds: 2)});

  final Duration retryDelay;
  Object? _entry;
  int _attempts = 0;
  Duration _lastPosition = Duration.zero;

  // Media3 may report a stale or reset position on SOURCE failure. Remember
  // only ready samples from this queue entry, including backward seeks.
  void remember(Object entry, Duration position) {
    _select(entry);
    if (!position.isNegative) _lastPosition = position;
  }

  Duration resumePosition(Object entry, Duration reported) {
    _select(entry);
    return reported > _lastPosition ? reported : _lastPosition;
  }

  void _select(Object entry) {
    if (identical(_entry, entry)) return;
    reset();
    _entry = entry;
  }

  static const maxAttempts = 2;

  void reset() {
    _entry = null;
    _lastPosition = Duration.zero;
    _attempts = 0;
  }

  Future<bool> retry({
    required Object entry,
    required bool Function() stillCurrent,
    required Future<bool> Function() reload,
    required void Function(Object, StackTrace) onError,
  }) async {
    if (!stillCurrent()) return false;
    _select(entry);
    while (_attempts < maxAttempts && stillCurrent()) {
      if (_attempts > 0) await Future<void>.delayed(retryDelay);
      if (!stillCurrent()) break;
      _attempts++;
      try {
        if (await reload()) return stillCurrent();
      } catch (error, trace) {
        onError(error, trace);
      }
    }
    return false;
  }
}
