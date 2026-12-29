import 'dart:async';

/// Try the preferred source first. Start the next one only if the previous
/// attempt failed or is taking too long. Late results cannot change the winner.
Future<({S source, T value})> staggeredLookup<S, T>(
  List<S> sources,
  Future<T> Function(S source) lookup, {
  Duration delay = const Duration(milliseconds: 1500),
}) {
  if (sources.isEmpty) throw ArgumentError.value(sources, 'sources');
  final result = Completer<({S source, T value})>();
  var next = 0;
  var running = 0;
  Timer? timer;
  Future<void> start() async {
    if (result.isCompleted || next == sources.length) return;
    timer?.cancel();
    final source = sources[next++];
    running++;
    if (next < sources.length) timer = Timer(delay, start);
    try {
      final value = await lookup(source);
      if (!result.isCompleted) {
        timer?.cancel();
        result.complete((source: source, value: value));
      }
    } catch (error, stack) {
      running--;
      if (result.isCompleted) return;
      if (next < sources.length) {
        unawaited(start());
      } else if (running == 0) {
        result.completeError(error, stack);
      }
    }
  }

  unawaited(start());
  return result.future;
}
