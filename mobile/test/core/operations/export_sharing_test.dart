import 'dart:convert';
import 'dart:io';
import 'dart:ui';
import 'package:flutter_test/flutter_test.dart';
import 'package:share_plus/share_plus.dart';
import 'package:oweloop/core/operations/export_sharing.dart';

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('oweloop-export-test-');
  });
  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });
  test(
    'CSV uses UTF8, private account cache, MIME and cancellation cleanup',
    () async {
      String? sharedPath;
      final service = ExportSharing(
        currentAccountId: () => 'account-a',
        temporaryDirectory: () async => root,
        transport: (params) async {
          final file = params.files!.single;
          sharedPath = file.path;
          expect(file.path, startsWith(root.path));
          expect(file.path, contains('account-a'));
          expect(file.mimeType, 'text/csv');
          expect(params.fileNameOverrides!.single, endsWith('.csv'));
          expect(
            utf8.decode(await file.readAsBytes()),
            'Caffè, 9223372036854775807',
          );
          return const ShareResult('', ShareResultStatus.dismissed);
        },
      );
      final result = await service.share(
        accountId: 'account-a',
        document: ExportDocument(
          kind: 'expenses',
          text: 'Caffè, 9223372036854775807',
          isJson: false,
        ),
        origin: const Rect.fromLTWH(0, 0, 50, 50),
      );
      expect(result, ShareResultStatus.dismissed);
      expect(await File(sharedPath!).exists(), isFalse);
      expect(shareOutcomeMessage(result), 'Sharing cancelled.');
    },
  );
  test(
    'JSON handoff retains only a private temporary file and never claims a save',
    () async {
      final service = ExportSharing(
        currentAccountId: () => 'account-a',
        temporaryDirectory: () async => root,
        transport: (params) async {
          expect(params.files!.single.mimeType, 'application/json');
          expect(params.fileNameOverrides!.single, endsWith('.json'));
          return const ShareResult('', ShareResultStatus.unavailable);
        },
      );
      final status = await service.share(
        accountId: 'account-a',
        document: ExportDocument(
          kind: 'personal-data',
          text: '{"amount_minor":"9223372036854775807"}',
          isJson: true,
        ),
        origin: const Rect.fromLTWH(0, 0, 50, 50),
      );
      expect(shareOutcomeMessage(status), contains('did not report'));
      expect(root.listSync(recursive: true).whereType<File>().length, 1);
      await service.clearAccount('account-a');
      expect(root.listSync(recursive: true).whereType<File>(), isEmpty);
    },
  );
  test('account switch and invalid kind cannot disclose a file', () async {
    var account = 'account-a';
    var calls = 0;
    final service = ExportSharing(
      currentAccountId: () => account,
      temporaryDirectory: () async {
        account = 'account-b';
        return root;
      },
      transport: (params) async {
        calls++;
        return const ShareResult('', ShareResultStatus.success);
      },
    );
    await expectLater(
      service.share(
        accountId: 'account-a',
        document: ExportDocument(
          kind: 'expenses',
          text: 'private',
          isJson: false,
        ),
        origin: const Rect.fromLTWH(0, 0, 50, 50),
      ),
      throwsStateError,
    );
    expect(calls, 0);
    expect(root.listSync(recursive: true).whereType<File>(), isEmpty);
  });
  test('account cleanup completes when the account never exported', () async {
    final service = ExportSharing(
      currentAccountId: () => 'account-a',
      temporaryDirectory: () async => root,
      transport: (_) async => throw StateError('no share expected'),
    );
    await expectLater(service.clearAccount('account-a'), completes);
    expect(root.listSync(), isEmpty);
  });
  group('account cleanup with a file that cannot be deleted', () {
    final sep = Platform.pathSeparator;
    String account(String id) => '${root.path}${sep}oweloop_exports$sep$id';
    String copyOf(String name) => '${root.path}${sep}share_plus$sep$name';
    File seed(String path) => File(path)
      ..createSync(recursive: true)
      ..writeAsStringSync('private');
    ExportSharing service() => ExportSharing(
      currentAccountId: () => 'account-a',
      temporaryDirectory: () async => root,
      transport: (_) async => throw StateError('no share expected'),
    );
    const blocked = 'oweloop-a-1.csv';

    // Listing order is unspecified, so the override fixes it. Visited first,
    // the blocked file is what stopping at the first failure would get wrong;
    // visited last, the cleanup must still report it.
    for (final blockedLast in [false, true]) {
      final order = blockedLast ? 'visited last' : 'visited first';
      void expectOrder(_Cleanup overrides, List<String> names) {
        expect(overrides.listed, hasLength(names.length));
        expect(
          blockedLast ? overrides.listed.last : overrides.listed.first,
          blocked,
          reason: 'the override fixes the order the cleanup visits',
        );
      }

      test('still removes the account\'s other files and reports the '
          'failure, blocked file $order', () async {
        final names = [blocked, 'oweloop-a-2.csv', 'oweloop-a-3.pdf'];
        for (final name in names) {
          seed('${account('account-a')}$sep$name');
          seed(copyOf(name));
        }
        final theirs = seed('${account('account-b')}${sep}oweloop-b-1.csv');
        final theirCopy = seed(copyOf('oweloop-b-1.csv'));
        final foreign = seed(copyOf('report.pdf'));
        // The blocked file's plugin copy refuses deletion, which keeps it.
        final overrides = _Cleanup(
          account('account-a'),
          '${account('account-a')}$sep$blocked',
          blockedLast: blockedLast,
          deniedCopy: copyOf(blocked),
        );
        await expectLater(
          IOOverrides.runWithIOOverrides(
            () => service().clearAccount('account-a'),
            overrides,
          ),
          throwsA(isA<FileSystemException>()),
        );
        expectOrder(overrides, names);
        expect(overrides.denied, 1);
        final left = Directory(account('account-a')).listSync();
        expect(left.map((e) => e.uri.pathSegments.last), [blocked]);
        for (final name in names.where((n) => n != blocked)) {
          expect(File(copyOf(name)).existsSync(), isFalse, reason: name);
        }
        expect(File(copyOf(blocked)).existsSync(), isTrue);
        expect(
          (theirs.existsSync(), theirCopy.existsSync(), foreign.existsSync()),
          (true, true, true),
          reason: 'another account and foreign files are never touched',
        );
        // A retry once the obstruction is gone finishes the cleanup.
        await service().clearAccount('account-a');
        expect(Directory(account('account-a')).listSync(), isEmpty);
        expect(File(copyOf(blocked)).existsSync(), isFalse);
        expect((theirs.existsSync(), theirCopy.existsSync()), (true, true));
      });

      test('still removes the others when an account file itself fails, '
          'blocked file $order', () async {
        final names = [blocked, 'oweloop-a-2.csv', 'oweloop-a-3.csv'];
        for (final name in names) {
          seed('${account('account-a')}$sep$name');
          seed(copyOf(name));
        }
        final theirs = seed('${account('account-b')}${sep}oweloop-b-1.csv');
        // The blocked file refuses deletion after its plugin copy is gone.
        final blockedPath = '${account('account-a')}$sep$blocked';
        final overrides = _Cleanup(
          account('account-a'),
          blockedPath,
          blockedLast: blockedLast,
          denyAccountFile: true,
        );
        await expectLater(
          IOOverrides.runWithIOOverrides(
            () => service().clearAccount('account-a'),
            overrides,
          ),
          throwsA(isA<FileSystemException>()),
        );
        expectOrder(overrides, names);
        expect(overrides.denied, 1);
        final left = Directory(account('account-a')).listSync();
        expect(left.map((e) => e.path), [blockedPath]);
        for (final name in names) {
          expect(File(copyOf(name)).existsSync(), isFalse, reason: name);
        }
        expect(theirs.existsSync(), isTrue, reason: 'another account is kept');
        // A retry once the obstruction is gone finishes the cleanup.
        await service().clearAccount('account-a');
        expect(Directory(account('account-a')).listSync(), isEmpty);
        expect(theirs.existsSync(), isTrue);
      });
    }
  });
}

/// Lists the account directory at [directory] with the file at [blocked]
/// first, or last when [blockedLast], and the rest by path, so the order the
/// cleanup visits is fixed; [listed] records the names in that order. Deleting
/// [deniedCopy] fails as denied, and with [denyAccountFile] so does deleting
/// [blocked] itself. Everything else is real.
final class _Cleanup extends IOOverrides {
  _Cleanup(
    this.directory,
    this.blocked, {
    required this.blockedLast,
    this.deniedCopy,
    this.denyAccountFile = false,
  });
  final String directory, blocked;
  final String? deniedCopy;
  final bool blockedLast, denyAccountFile;
  final listed = <String>[];
  int denied = 0;
  @override
  File createFile(String path) =>
      path == deniedCopy ? _Denied(path, this) : super.createFile(path);
  @override
  Directory createDirectory(String path) => path == directory
      ? _OrderedListing(super.createDirectory(path), this)
      : super.createDirectory(path);
}

class _Denied implements File {
  _Denied(this.path, this.overrides);
  @override
  final String path;
  final _Cleanup overrides;
  @override
  Future<File> delete({bool recursive = false}) async {
    overrides.denied++;
    throw FileSystemException('Access is denied', path);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _OrderedListing implements Directory {
  _OrderedListing(this.real, this.overrides);
  final Directory real;
  final _Cleanup overrides;
  @override
  String get path => real.path;
  @override
  Directory get parent => real.parent;
  @override
  Future<bool> exists() => real.exists();
  @override
  List<FileSystemEntity> listSync({
    bool recursive = false,
    bool followLinks = true,
  }) {
    final entities = real.listSync(
      recursive: recursive,
      followLinks: followLinks,
    );
    final rest = entities.where((e) => e.path != overrides.blocked).toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    final blocked = [
      for (final entity in entities)
        if (entity.path == overrides.blocked)
          overrides.denyAccountFile
              ? _DeniedAccountFile(entity as File, overrides)
              : entity,
    ];
    final ordered = overrides.blockedLast
        ? [...rest, ...blocked]
        : [...blocked, ...rest];
    overrides.listed.addAll(ordered.map((e) => e.uri.pathSegments.last));
    return ordered;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DeniedAccountFile implements File {
  _DeniedAccountFile(this.real, this.overrides);
  final File real;
  final _Cleanup overrides;
  @override
  String get path => real.path;
  @override
  Uri get uri => real.uri;
  @override
  Future<File> delete({bool recursive = false}) async {
    overrides.denied++;
    throw FileSystemException('Access is denied', path);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
