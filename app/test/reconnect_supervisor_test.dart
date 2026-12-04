import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/ble/reconnect_supervisor.dart';

/// Records requested delays and returns immediately (no real waiting).
class FakeClock {
  final List<Duration> delays = [];
  Future<void> wait(Duration d) async => delays.add(d);
}

void main() {
  test('retries with exponential backoff until establish succeeds', () async {
    final clock = FakeClock();
    var calls = 0;
    final failures = <int>[];
    final sup = ReconnectSupervisor(
      establish: (attempt) async {
        calls++;
        if (attempt < 5) throw StateError('GATT 133 on attempt $attempt');
      },
      initialDelay: const Duration(seconds: 1),
      maxDelay: const Duration(seconds: 30),
      wait: clock.wait,
      onAttemptFailed: (attempt, e, st) => failures.add(attempt),
    );

    await sup.start();

    expect(calls, 5);
    expect(failures, [1, 2, 3, 4], reason: 'every failure is reported, none swallowed');
    expect(clock.delays.map((d) => d.inSeconds), [1, 2, 4, 8, 16]);
    expect(sup.isRunning, isFalse);
  });

  test('backoff is capped at maxDelay and retries never give up', () async {
    final clock = FakeClock();
    final sup = ReconnectSupervisor(
      establish: (attempt) async {
        if (attempt < 9) throw StateError('out of range');
      },
      initialDelay: const Duration(seconds: 1),
      maxDelay: const Duration(seconds: 30),
      wait: clock.wait,
    );
    await sup.start();
    expect(clock.delays.map((d) => d.inSeconds), [1, 2, 4, 8, 16, 30, 30, 30, 30]);
  });

  test('stop() during a backoff wait ends the loop without another attempt', () async {
    final never = Completer<void>();
    var calls = 0;
    final sup = ReconnectSupervisor(
      establish: (_) async => calls++,
      wait: (_) => never.future,
    );
    final loop = sup.start();
    expect(sup.isRunning, isTrue);
    sup.stop();
    await loop;
    expect(calls, 0);
    expect(sup.isRunning, isFalse);
  });

  test('start() while running does not spawn a second loop', () async {
    final gate = Completer<void>();
    var calls = 0;
    final sup = ReconnectSupervisor(
      establish: (_) async => calls++,
      wait: (_) => gate.future,
    );
    final a = sup.start();
    final b = sup.start();
    expect(identical(a, b), isTrue);
    gate.complete();
    await a;
    expect(calls, 1);
  });

  test('can be restarted after a success and after a stop', () async {
    var calls = 0;
    Completer<void>? block;
    final sup = ReconnectSupervisor(
      establish: (_) async => calls++,
      wait: (_) => block?.future ?? Future<void>.value(),
    );

    await sup.start(); // link lost once -> reconnected
    expect(calls, 1);

    block = Completer<void>();
    final loop = sup.start(); // link lost again -> waiting in backoff
    expect(sup.isRunning, isTrue);
    sup.stop(); // user pressed Disconnect
    await loop;
    expect(calls, 1);

    block = null;
    await sup.start(); // reconnecting works again afterwards
    expect(calls, 2);
  });
}
