import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:oweloop/core/operations/deleted_account_cleanup.dart';
import 'package:oweloop/core/operations/deleted_account_cleanup_store.dart';
import 'package:oweloop/core/operations/export_sharing.dart';
import 'package:oweloop/core/operations/financial_operations_providers.dart';
import 'package:oweloop/core/operations/pending_financial_operations.dart';
import 'package:oweloop/features/authentication/data/device_preferences.dart';
import 'package:oweloop/features/expenses/data/expense_draft_store.dart';

String operationsKey(String account) =>
    'oweloop.financial_operations.v1.$account';
const recordKey = 'oweloop.deleted_account_cleanup.v1';

typedef Values = Map<String, String>;

/// Secure storage that applies a write or delete to [values] when it is
/// answered, as Android applies it in memory, and counts it as on disk once a
/// later [fence] is answered. An app that dies keeps any prefix of the
/// changes that holds at least the fenced ones.
class LateSaveDevice extends FlutterSecureStorage {
  LateSaveDevice([Values? disk]) : _base = {...?disk}, values = {...?disk};
  final Values _base;
  final Values values;
  final _changes = <void Function(Values)>[];
  int _fenced = 0;

  /// Runs before a call is applied: `write KEY`, `delete KEY`,
  /// `read KEY` or `fence`. It can delay the call or throw. Calls are not
  /// queued, so a delayed one lands after calls made later.
  FutureOr<void> Function(String call)? before;

  /// Runs after each change or fence.
  void Function()? after;

  Future<T> _call<T>(String call, T Function() answer) async {
    await before?.call(call);
    final result = answer();
    after?.call();
    return result;
  }

  void _change(void Function(Values) change) {
    change(values);
    _changes.add(change);
  }

  /// Everything the disk can hold if the app dies now.
  List<Values> get disks => [
    for (var kept = _fenced; kept <= _changes.length; kept++)
      _changes.take(kept).fold({..._base}, (disk, change) {
        change(disk);
        return disk;
      }),
  ];

  Future<void> fence() => _call('fence', () => _fenced = _changes.length);

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => _call('write $key', () => _change((disk) => disk[key] = value!));

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => _call('delete $key', () => _change((disk) => disk.remove(key)));

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => _call('read $key', () => values[key]);

  @override
  Future<Values> readAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => _call('readAll', () => {...values});
}

/// Holds the time limits set by code called through [run], until [elapse].
/// Not a fake-async test: the cleanup record's queue is static, and would
/// stay bound to that test's zone.
class HeldLimits {
  final _limits = <(Duration, _HeldTimer)>[];

  T run<T>(T Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        if (duration == Duration.zero) {
          return parent.createTimer(zone, duration, callback);
        }
        final timer = _HeldTimer(callback);
        _limits.add((duration, timer));
        return timer;
      },
    ),
  );

  /// The limits still running.
  List<Duration> get running => [
    for (final (duration, timer) in _limits)
      if (timer.isActive) duration,
  ];

  void elapse(Duration limit) {
    for (final (duration, timer) in [..._limits]) {
      if (duration == limit) timer.fire();
    }
  }
}

class _HeldTimer implements Timer {
  _HeldTimer(this._callback);
  final void Function() _callback;
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
  void fire() {
    if (!isActive) return;
    isActive = false;
    _callback();
  }
}

class Rejected implements Exception {}

/// Answers each request when the test says so.
class HeldTransport implements FinancialOperationTransport {
  /// The operation IDs sent, in order.
  final sent = <String>[];
  var reply = Completer<Map<String, dynamic>>();
  var found = Completer<Map<String, dynamic>?>();

  @override
  Future<Map<String, dynamic>> submit(
    String type,
    Map<String, dynamic> payload,
    String operationId,
  ) {
    sent.add(operationId);
    return reply.future;
  }

  @override
  Future<Map<String, dynamic>?> lookup(String operationId) => found.future;

  @override
  bool isDefinitiveRejection(Object error) => error is Rejected;
}

class _NoExports extends ExportSharing {
  _NoExports() : super(currentAccountId: () => null);
  @override
  Future<void> clearAccount(String account) async {}
}

/// One run of the app over [device]: the real operation service, stores and
/// cleanup.
class LateSaveApp {
  LateSaveApp(this.device, {this.current, String? Function()? currentAccount}) {
    operations = PendingFinancialOperations(
      store: store,
      transport: transport,
      currentAccountId: currentAccount ?? () => current,
    );
  }
  final LateSaveDevice device;

  /// The signed-in account.
  String? current;
  final transport = HeldTransport();
  late final store = SecureFinancialOperationStore(device, flush: device.fence);
  late final PendingFinancialOperations operations;
  late final cleanup = DeletedAccountCleanup(
    records: SecureDeletedAccountCleanupStore(device, flush: device.fence),
    operations: store,
    drafts: SecureExpenseDraftStore(
      device,
      flush: device.fence,
      android: false,
    ),
    exports: _NoExports(),
    preferences: SecureDevicePreferences(device),
  );

  /// Sends an expense. Completes with its result or its error.
  Future<Object> send({String id = 'request-1'}) => operations
      .execute(
        type: 'expense',
        groupId: 'group',
        payload: const {'p_description': 'secret dinner', 'p_amount': 1200},
        requestedOperationId: id,
      )
      .then<Object>((result) => result, onError: (Object error) => error);

  /// What the account page does once the server confirms the deletion.
  Future<bool> deletionConfirmed(String account) async {
    await cleanup.record(account);
    if (current == account) current = null;
    return cleanup.run(account);
  }
}

PendingFinancialOperation savedOperation(
  String account,
  String id,
  FinancialOperationStatus status, {
  String groupId = 'group',
}) => PendingFinancialOperation(
  id: id,
  accountId: account,
  type: 'expense',
  groupId: groupId,
  payload: const {'p_amount': 1200, 'p_description': 'secret dinner'},
  status: status,
  createdAt: DateTime.utc(2026),
);

String encoded(List<PendingFinancialOperation> operations) =>
    jsonEncode([for (final operation in operations) operation.toJson()]);

/// The keys, apart from the cleanup record, that hold data of [account].
List<String> held(Values values, String account) => [
  for (final MapEntry(:key, :value) in values.entries)
    if (key != recordKey && key.contains(account) && value != '[]') key,
];

bool recorded(Values values, String account) =>
    values[recordKey]?.contains(account) ?? false;
