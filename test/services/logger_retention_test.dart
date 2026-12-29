import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vybe/services/logger_service.dart';

void main() {
  test('repeated failures keep a bounded tail of diagnostic logs', () {
    final previous = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {};
    addTearDown(() => debugPrint = previous);
    final logger = Logger()..log('oldest failure');
    final trace = 'x' * 10000;
    for (var i = 0; i < 500; i++) {
      logger.log('failure $i', error: trace);
    }
    expect(logger.getLogCount(), 501);
    expect(logger.recentLogs.length, lessThanOrEqualTo(Logger.maxCharacters));
    expect(logger.recentLogs, isNot(contains('oldest failure')));
    expect(logger.recentLogs, contains('failure 499'));
  });
}
