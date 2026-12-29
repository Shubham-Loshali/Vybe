import 'dart:collection';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vybe/extensions/l10n.dart';

class Logger {
  // Playback retries may keep the process alive for hours. Bound both
  // individual traces and retained history, and only join on explicit export.
  static const maxCharacters = 256 * 1024;
  static const _maxEntry = 8192;
  final _logs = Queue<String>();
  int _retained = 0;

  @visibleForTesting
  String get recentLogs => _logs.join();

  final ValueNotifier<int> logCount = ValueNotifier<int>(0);

  void log(String errorLocation, {Object? error, StackTrace? stackTrace}) {
    final timestamp = DateTime.now().toString();

    // Check if error is not null, otherwise use an empty string
    final errorMessage = error != null ? '$error' : '';

    // Check if stackTrace is not null, otherwise use an empty string
    final stackTraceMessage = stackTrace != null ? '$stackTrace' : '';

    final logMessage =
        '[$timestamp] $errorLocation:$errorMessage\n$stackTraceMessage';

    final entry = logMessage.length > _maxEntry
        ? '${logMessage.substring(0, _maxEntry)}…\n'
        : '$logMessage\n';
    if (kDebugMode) debugPrint(entry);
    _logs.addLast(entry);
    _retained += entry.length;
    while (_retained > maxCharacters) {
      _retained -= _logs.removeFirst().length;
    }
    logCount.value++;
  }

  Future<String> copyLogs(BuildContext context) async {
    try {
      if (_logs.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: recentLogs));
        return '${context.l10n!.copyLogsSuccess}.';
      } else {
        return '${context.l10n!.copyLogsNoLogs}.';
      }
    } catch (e, stackTrace) {
      log('Error copying logs', error: e, stackTrace: stackTrace);
      return 'Error: $e';
    }
  }

  int getLogCount() {
    return logCount.value;
  }
}
