import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oweloop/core/operations/deleted_account_cleanup.dart';
import 'package:oweloop/core/operations/export_sharing.dart';
import 'package:oweloop/core/operations/financial_operations_providers.dart';
import 'package:oweloop/core/operations/pending_financial_operations.dart';
import 'package:oweloop/features/authentication/data/account_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../fakes/saved_session_device.dart';
import 'late_save_device.dart';

const _bOperations = [
  ('b-pending', FinancialOperationStatus.pending, 'group'),
  ('b-unknown', FinancialOperationStatus.unknown, 'group-2'),
];

/// The three ways a request that was sent can end.
final _endings = <String, (void Function(HeldTransport), String)>{
  'confirmed': (
    (transport) => transport.reply.complete({'id': 'expense-1'}),
    'confirmed',
  ),
  'connection lost': (
    (transport) => transport.reply.completeError(StateError('offline')),
    'unknown',
  ),
  'refused': (
    (transport) => transport.reply.completeError(Rejected()),
    'rejected',
  ),
};

class _NoExports extends ExportSharing {
  _NoExports() : super(currentAccountId: () => null);
  @override
  Future<void> clearAccount(String account) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final savedB = encoded([
    for (final (id, status, group) in _bOperations)
      savedOperation(accountB, id, status, groupId: group),
  ]);
  LateSaveApp start({Values extra = const {}, String current = accountA}) =>
      LateSaveApp(
        LateSaveDevice({operationsKey(accountB): savedB, ...extra}),
        current: current,
      );

  /// Every state the disk can be in now is clear of A, keeps B, and stays so
  /// after the next start.
  Future<void> expectGone(LateSaveApp app) async {
    expect(held(app.device.values, accountA), isEmpty);
    for (final disk in app.device.disks) {
      final next = LateSaveApp(LateSaveDevice(disk));
      await next.cleanup.resumePending();
      expect(held(next.device.values, accountA), isEmpty);
      expect(recorded(next.device.values, accountA), isFalse);
      expect(next.device.values[operationsKey(accountB)], savedB);
    }
  }

  for (final MapEntry(key: name, value: (end, saved)) in _endings.entries) {
    test('a request that ends after the deletion restores nothing: '
        '$name', () async {
      final app = start();
      final sending = app.send();
      await pumpEventQueue();
      expect(app.transport.sent, ['request-1']);
      expect(held(app.device.values, accountA), isNotEmpty);

      expect(await app.deletionConfirmed(accountA), isTrue);
      expect(held(app.device.values, accountA), isEmpty);
      expect(recorded(app.device.values, accountA), isFalse);

      end(app.transport);
      expect(await sending, isA<FinancialOperationException>());
      await expectGone(app);
    });

    test('B, signed in when the reply of A lands, keeps its requests and can '
        'retry one with its own ID: $name', () async {
      final app = start();
      final sending = app.send();
      await pumpEventQueue();
      await app.deletionConfirmed(accountA);
      app.current = accountB;
      end(app.transport);
      await sending;
      expect(held(app.device.values, accountA), isEmpty);
      expect(app.device.values[operationsKey(accountB)], savedB);

      app.transport.reply = Completer()..complete({'id': 'expense-b'});
      await app.operations.retry('b-pending');
      expect(app.transport.sent, ['request-1', 'b-pending']);
      final after = {
        for (final operation in await app.operations.load())
          operation.id: operation.status.name,
      };
      expect(after, {'b-unknown': 'unknown', 'b-pending': 'confirmed'});
    });

    for (final back in [false, true]) {
      test('without a deletion, the outcome is saved after '
          '${back ? 'A to B to A' : 'a switch to B'}: $name', () async {
        final app = start();
        final sending = app.send();
        await pumpEventQueue();
        app.current = null;
        app.current = accountB;
        if (back) app.current = accountA;
        end(app.transport);
        await sending;
        app.current = accountA;
        final operation = (await app.operations.load()).single;
        expect((operation.id, operation.status.name), ('request-1', saved));
        expect(operation.payload['p_description'], 'secret dinner');
        expect(app.device.values[operationsKey(accountB)], savedB);
      });
    }
  }

  test(
    'a request that times out after the deletion restores nothing',
    () async {
      final app = start();
      final limits = HeldLimits();
      final sending = limits.run(app.send);
      await pumpEventQueue();
      expect(app.transport.sent, ['request-1']);
      expect(await app.deletionConfirmed(accountA), isTrue);
      expect(limits.running, [const Duration(seconds: 30)]);
      limits.elapse(const Duration(seconds: 30));
      expect(await sending, isA<FinancialOperationException>());
      await expectGone(app);
    },
  );

  test('a retry that ends after the deletion restores nothing', () async {
    final app = start(
      extra: {
        operationsKey(accountA): encoded([
          savedOperation(
            accountA,
            'request-1',
            FinancialOperationStatus.unknown,
          ),
        ]),
      },
    );
    final retrying = expectLater(
      app.operations.retry('request-1'),
      throwsA(isA<FinancialOperationException>()),
    );
    await pumpEventQueue();
    expect(app.transport.sent, ['request-1']);
    await app.deletionConfirmed(accountA);
    app.transport.reply.completeError(StateError('offline'));
    await retrying;
    await expectGone(app);
  });

  test('a check that ends after the deletion restores nothing, even while '
      'the device still shows A', () async {
    final app = start(
      extra: {
        operationsKey(accountA): encoded([
          savedOperation(
            accountA,
            'request-1',
            FinancialOperationStatus.unknown,
          ),
        ]),
      },
    );
    final checking = expectLater(
      app.operations.reconcile('request-1'),
      throwsA(isA<FinancialOperationException>()),
    );
    await pumpEventQueue();
    await app.deletionConfirmed(accountA);
    app.current = accountA;
    app.transport.found.complete({
      'id': 'expense-1',
      'group_id': 'group',
      'operation_type': 'expense',
    });
    await checking;
    await expectGone(app);
  });

  test('a new request of the deleted account is neither saved nor '
      'sent', () async {
    final app = start();
    await app.deletionConfirmed(accountA);
    app.current = accountA;
    expect(await app.send(), isA<FinancialOperationException>());
    expect(app.transport.sent, isEmpty);
    expect(await app.operations.load(), isEmpty);
    await expectGone(app);
  });

  test('a cleanup resumed at start-up stops saves too', () async {
    final app = start(extra: {recordKey: '["$accountA"]'});
    await app.cleanup.resumePending();
    expect(await app.send(), isA<FinancialOperationException>());
    expect(app.transport.sent, isEmpty);
    await expectGone(app);
  });

  test('the app providers give the cleanup the store the service saves '
      'to', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final container = createAppContainer(
      overrides: [exportSharingProvider.overrideWithValue(_NoExports())],
    );
    addTearDown(container.dispose);
    final store = container.read(financialOperationStoreProvider);
    List<PendingFinancialOperation> of(String account) => [
      savedOperation(account, 'request-1', FinancialOperationStatus.unknown),
    ];
    await store.write(accountA, of(accountA));
    expect(
      await container.read(deletedAccountCleanupProvider).run(accountA),
      isTrue,
    );
    await expectLater(
      store.write(accountA, of(accountA)),
      throwsA(isA<FinancialOperationException>()),
    );
    expect(await store.read(accountA), isEmpty);
    await store.write(accountB, of(accountB));
    expect(await store.read(accountB), hasLength(1));
  });

  group('through the real account repository', () {
    late SavedSessionDevice session;
    setUp(() async => session = await startSavedSessionDevice());

    for (final confirms in [true, false]) {
      test('a ${confirms ? 'confirmed' : 'refused'} deletion '
          '${confirms ? 'stops' : 'does not stop'} a late save', () async {
        session.confirmsDeletion = confirms;
        final app = LateSaveApp(
          LateSaveDevice({operationsKey(accountB): savedB}),
          currentAccount: () => Supabase.instance.client.auth.currentUser?.id,
        );
        final sending = app.send();
        await pumpEventQueue();
        expect(app.transport.sent, ['request-1']);
        final before = {...app.device.values};

        final deletion = SupabaseAccountRepository(Supabase.instance.client)
            .deleteAccount(
              'password',
              accountId: accountA,
              onDeletionConfirmed: () => app.cleanup.record(accountA),
            );
        if (confirms) {
          await deletion;
          expect(await app.cleanup.run(accountA), isTrue);
        } else {
          await expectLater(
            deletion,
            throwsA(isA<AccountOperationException>()),
          );
          expect(app.device.values, before);
        }

        app.transport.reply.completeError(StateError('offline'));
        await sending;
        if (confirms) {
          await expectGone(app);
        } else {
          final operation = (await app.operations.load()).single;
          expect(operation.id, 'request-1');
          expect(operation.status, FinancialOperationStatus.unknown);
        }
      });
    }
  });
}
