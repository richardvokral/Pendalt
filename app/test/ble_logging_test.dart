import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart' as pkg;
import 'package:pendant_lifelog/ble/ble_logging.dart';

void main() {
  test('capture-path logger logs in release builds too (not DevelopmentFilter)', () {
    // DevelopmentFilter only logs while asserts are on, so it would pass this
    // test in `flutter test` yet log nothing on the phone. Pin the type.
    expect(bleLogFilter, isA<pkg.ProductionFilter>());
    expect(bleLogFilter, isNot(isA<pkg.DevelopmentFilter>()));

    Logger.info('ble_logging_test: initialising the capture logger');
    expect(bleLogFilter.shouldLog(pkg.LogEvent(pkg.Level.debug, 'x')), isTrue);
    expect(bleLogFilter.shouldLog(pkg.LogEvent(pkg.Level.error, 'x')), isTrue);
  });
}
