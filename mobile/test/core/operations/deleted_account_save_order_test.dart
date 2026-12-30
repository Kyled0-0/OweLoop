import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:oweloop/core/operations/pending_financial_operations.dart';

import 'late_save_device.dart';

const a = 'account-a';
const b = 'account-b';
const _draftKey = 'oweloop.unsent_expense.v1.$a.group';

/// The order of a save, the cleanup and the app's exit on storage whose calls
/// can be delayed, fail or never answer.
void main() {
  final savedB = encoded([
    savedOperation(b, 'b-unknown', FinancialOperationStatus.unknown),
  ]);
  LateSaveApp start([Values extra = const {}]) => LateSaveApp(
    LateSaveDevice({operationsKey(b): savedB, _draftKey: 'draft', ...extra}),
    current: a,
  );

  /// Holds the next [call]; completing the result lets it land.
  Completer<void> holdNext(LateSaveApp app, String call) {
    final gate = Completer<void>();
    var held = false;
    app.device.before = (name) {
      if (held || name != call) return null;
      held = true;
      return gate.future;
    };
    return gate;
  }

  Future<void> expectNextStartClears(LateSaveApp app) async {
    for (final disk in app.device.disks) {
      final next = LateSaveApp(LateSaveDevice(disk));
      await next.cleanup.resumePending();
      expect(held(next.device.values, a), isEmpty);
      expect(recorded(next.device.values, a), isFalse);
      expect(next.device.values[operationsKey(b)], savedB);
    }
  }

  for (final fails in [false, true]) {
    test('the cleanup waits for a save in progress, which then '
        '${fails ? 'fails' : 'lands'}, and clears after it', () async {
      final app = start();
      final sending = app.send();
      await pumpEventQueue();
      final save = holdNext(app, 'write ${operationsKey(a)}');
      app.transport.reply.completeError(StateError('offline'));
      await pumpEventQueue();

      bool? cleared;
      final deletion = app.deletionConfirmed(a).then((v) => cleared = v);
      await pumpEventQueue();
      expect(cleared, isNull);
      expect(recorded(app.device.values, a), isTrue);

      fails ? save.completeError(StateError('storage')) : save.complete();
      await deletion;
      expect(cleared, isTrue);
      expect(await sending, isA<Object>());
      expect(held(app.device.values, a), isEmpty);
      expect(recorded(app.device.values, a), isFalse);
      await expectNextStartClears(app);
    });
  }

  test(
    'a request whose first save the cleanup overtakes is not sent',
    () async {
      final app = start();
      final save = holdNext(app, 'write ${operationsKey(a)}');
      final sending = app.send();
      await pumpEventQueue();
      final deletion = app.deletionConfirmed(a);
      await pumpEventQueue();
      // The session check alone would let this through.
      app.current = a;
      save.complete();
      expect(await sending, isA<FinancialOperationException>());
      expect(await deletion, isTrue);
      expect(app.transport.sent, isEmpty);
      expect(held(app.device.values, a), isEmpty);
    },
  );

  test('a request cleared while its first save waits for the disk fence is '
      'not sent', () async {
    final app = start();
    final fence = holdNext(app, 'fence');
    final sending = app.send();
    await pumpEventQueue();
    expect(held(app.device.values, a), contains(operationsKey(a)));
    expect(await app.deletionConfirmed(a), isTrue);
    // The session check alone would let this through.
    app.current = a;
    fence.complete();
    // Before the await: a request that was sent would never be answered.
    await pumpEventQueue();
    expect(app.transport.sent, isEmpty);
    expect(await sending, isA<FinancialOperationException>());
    expect(held(app.device.values, a), isEmpty);
  });

  test('the cleanup does not wait for the disk fence of a save', () async {
    final app = start();
    final sending = app.send();
    await pumpEventQueue();
    final fence = holdNext(app, 'fence');
    app.transport.reply.complete({'id': 'expense-1'});
    await pumpEventQueue();
    expect(await app.deletionConfirmed(a), isTrue);
    expect(held(app.device.values, a), isEmpty);
    fence.complete();
    await sending;
    expect(held(app.device.values, a), isEmpty);
    await expectNextStartClears(app);
  });

  test(
    'a save that never answers fails the cleanup after 10 seconds: the '
    'other steps do not wait, the record stays, and B is not held up',
    () async {
      final app = start();
      final limits = HeldLimits();
      unawaited(app.send());
      await pumpEventQueue();
      final save = holdNext(app, 'write ${operationsKey(a)}');
      app.transport.reply.completeError(StateError('offline'));
      await pumpEventQueue();

      final cleaning = limits.run(() => app.deletionConfirmed(a));
      await pumpEventQueue();
      expect(limits.running, [const Duration(seconds: 10)]);
      expect(app.device.values.containsKey(_draftKey), isFalse);
      expect(held(app.device.values, a), [operationsKey(a)]);

      app.current = b;
      app.transport.reply = Completer()..complete({'id': 'expense-b'});
      await app.operations.retry('b-unknown');
      expect(app.transport.sent, ['request-1', 'b-unknown']);

      limits.elapse(const Duration(seconds: 10));
      expect(await cleaning, isFalse);
      expect(app.device.values.containsKey(_draftKey), isFalse);
      expect(recorded(app.device.values, a), isTrue);

      // It lands after all. The record is still there to clear it.
      save.complete();
      await pumpEventQueue();
      expect(held(app.device.values, a), isNotEmpty);
      for (final disk in app.device.disks) {
        final next = LateSaveApp(LateSaveDevice(disk));
        await next.cleanup.resumePending();
        expect(held(next.device.values, a), isEmpty);
      }
      expect(await app.cleanup.run(a), isTrue);
      expect(held(app.device.values, a), isEmpty);
      expect(recorded(app.device.values, a), isFalse);
    },
  );

  test('a save of B that never answers does not hold up the cleanup of '
      'A', () async {
    final app = start();
    final limits = HeldLimits();
    holdNext(app, 'write ${operationsKey(b)}');
    unawaited(
      app.store.write(b, [
        savedOperation(b, 'b-new', FinancialOperationStatus.pending),
      ]),
    );
    await pumpEventQueue();
    bool? cleared;
    unawaited(
      limits.run(() => app.deletionConfirmed(a)).then((v) => cleared = v),
    );
    await pumpEventQueue();
    expect(limits.running, isEmpty);
    expect(cleared, isTrue);
    expect(held(app.device.values, a), isEmpty);
    expect(app.device.values[operationsKey(b)], savedB);
  });

  test(
    'in the store, a clearing that never answers does not hold up the next one',
    () async {
      final app = start();
      final limits = HeldLimits();
      holdNext(app, 'write ${operationsKey(a)}');
      unawaited(app.store.write(a, []));
      await pumpEventQueue();
      bool? cleared;
      unawaited(
        limits.run(() => app.deletionConfirmed(a)).then((v) => cleared = v),
      );
      await pumpEventQueue();
      expect(limits.running, isEmpty);
      expect(cleared, isTrue);
      expect(held(app.device.values, a), isEmpty);
    },
  );

  test('a second deletion does not let the first account save again', () async {
    final app = start();
    final sending = app.send();
    await pumpEventQueue();
    expect(await app.deletionConfirmed(a), isTrue);
    expect(await app.deletionConfirmed('account-c'), isTrue);
    app.transport.reply.completeError(StateError('offline'));
    expect(await sending, isA<FinancialOperationException>());
    expect(held(app.device.values, a), isEmpty);
    await expectNextStartClears(app);
  });

  test('a cleanup that failed still stops the late save, and a retry '
      'finishes it', () async {
    final app = start();
    final sending = app.send();
    await pumpEventQueue();
    final before = app.device.values[operationsKey(a)];
    app.device.before = (call) {
      if (call == 'write ${operationsKey(a)}') throw StateError('storage');
    };
    expect(await app.deletionConfirmed(a), isFalse);
    expect(recorded(app.device.values, a), isTrue);

    app.device.before = null;
    app.transport.reply.complete({'id': 'expense-1'});
    expect(await sending, isA<FinancialOperationException>());
    expect(app.device.values[operationsKey(a)], before);
    await expectNextStartClears(app);

    expect(await app.cleanup.run(a), isTrue);
    expect(held(app.device.values, a), isEmpty);
    expect(recorded(app.device.values, a), isFalse);
  });

  for (final late in [false, true]) {
    test('wherever the app exits once the deletion is recorded, the next '
        'start leaves nothing of A; the reply lands '
        '${late ? 'after' : 'during'} the cleanup', () async {
      final app = start({'oweloop.preferences.v1.$a.default_currency': 'AUD'});
      final sending = app.send();
      await pumpEventQueue();
      expect(await app.cleanup.record(a), isTrue);
      app.current = null;

      final disks = <Values>[...app.device.disks];
      app.device.after = () => disks.addAll(app.device.disks);
      final cleaning = app.cleanup.run(a);
      if (late) expect(await cleaning, isTrue);
      app.transport.reply.complete({'id': 'expense-1'});
      await sending;
      expect(await cleaning, isTrue);

      expect(disks.where((disk) => held(disk, a).isNotEmpty), isNotEmpty);
      expect(disks.where((disk) => !recorded(disk, a)), isNotEmpty);
      for (final disk in disks) {
        if (held(disk, a).isNotEmpty) expect(recorded(disk, a), isTrue);
        final next = LateSaveApp(LateSaveDevice(disk));
        await next.cleanup.resumePending();
        expect(held(next.device.values, a), isEmpty);
        expect(recorded(next.device.values, a), isFalse);
        expect(next.device.values[operationsKey(b)], savedB);
      }
    });
  }
}
