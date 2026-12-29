/// Load stream metadata with bounded concurrency. A new search can invalidate
/// queued work without cancelling a request the player may already be using.
Future<void> prefetchStreamMetadata(
  Iterable<String> ids, {
  required Future<void> Function(String id) resolve,
  required bool Function() isCurrent,
  bool parallel = false,
}) async {
  final pending = ids.iterator;
  Future<void> worker() async {
    while (isCurrent() && pending.moveNext()) {
      await resolve(pending.current);
    }
  }

  await Future.wait([worker(), if (parallel) worker()]);
}
