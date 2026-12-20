import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:esurfing_app/src/app_version.dart';
import 'package:esurfing_app/src/data/log_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory base, support, root, external;
  late DateTime now;
  setUp(() async {
    base = await Directory('.dart_tool').createTemp('log-storage-');
    support = Directory(p.join(base.path, 'support'));
    root = Directory(p.join(support.path, 'logs'));
    external = Directory(p.join(base.path, 'external', 'logs'));
    now = DateTime(2026, 1, 30, 12);
  });
  tearDown(() => base.delete(recursive: true));

  LogRepository repository([String version = '1.4.2+19', int size = 1024]) =>
      LogRepository(
        supportDirectory: support,
        downloadsDirectory: Directory(p.join(base.path, 'downloads')),
        temporaryDirectory: base,
        legacyDirectories: [external],
        version: AppVersion.parse(version),
        clock: () => now,
        maxFileBytes: size,
      );

  File at(Directory dir, String path) => File(p.join(dir.path, path));
  Future<void> write(Directory dir, String name, List<int> bytes) async {
    final file = at(dir, name);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  test(
    'unmarked internal/external logs retained byte-for-byte across upgrades',
    () async {
      await write(root, 'app.log', [0xff]);
      await write(external, 'app.log', [0xfe]);
      await write(root, 'old.unknown/app.log', [0xfd]);
      final logs = repository();
      await logs.init();
      expect(logs.storageWarning, isNull);
      expect(await logs.oldVersions(), ['old.unknown']);
      for (final (suffix, value) in [('', 0xfd), ('.1', 0xff), ('.2', 0xfe)]) {
        expect(await at(root, 'old.unknown/app.log$suffix').readAsBytes(), [
          value,
        ]);
      }
      expect(await at(external, 'app.log').exists(), isFalse);
      expect((await logs.readHistoryPage(0)).pages, 0);
      logs.add('current\n第二行', level: LogLevel.debug);
      await logs.readHistoryPage(0);
      final restarted = repository();
      await restarted.init();
      expect(
        (await restarted.readHistoryPage(0)).entries.single.message,
        'current\n第二行',
      );
      final next = repository('1.4.2+20');
      await next.init();
      expect(await next.oldVersions(), ['old.1.4.2+19', 'old.unknown']);
      expect((await next.readHistoryPage(0)).pages, 0);
      expect(
        await at(
          root,
          'old.1.4.2+19/${p.basename(logs.logFilePath!)}',
        ).exists(),
        isTrue,
      );
    },
  );

  test('failed migration keeps source, previous marker and disables writes; resumes', () async {
    final logs = repository();
    await write(root, 'log-version', utf8.encode('1.4.2+18'));
    await write(root, 'old.1.4.2+18/already-moved', [1]);
    await write(root, 'still-here', [2]);
    await write(external, 'log-version', utf8.encode('1.4.2+17'));
    await write(external, 'app.log', [3]);
    // A regular file blocks the external package's archive directory.
    await write(root, 'old.1.4.2+17', [4]);
    await logs.init();
    expect(logs.storageWarning, isNotNull);
    expect(logs.logFilePath, isNull);
    logs.add('not written');
    expect(await at(external, 'app.log').readAsBytes(), [3]);
    expect(await at(root, 'log-version').readAsString(), '1.4.2+18');
    await at(root, 'old.1.4.2+17').delete();
    await logs.init();
    expect(logs.storageWarning, isNull);
    expect((await at(root, 'log-version').readAsString()).trim(), '1.4.2+19');
    expect(await at(root, 'old.1.4.2+18/already-moved').readAsBytes(), [1]);
    expect(await at(root, 'old.1.4.2+18/still-here').readAsBytes(), [2]);
    expect(await at(root, 'old.1.4.2+17/app.log').readAsBytes(), [3]);
    expect((await logs.readHistoryPage(0)).pages, 0);
  });

  test('many same-day segments and midnight, newest-first without parsing other pages', () async {
    final logs = repository('1.4.2+19', 60);
    await logs.init();
    expect(await logs.oldVersions(), isEmpty);
    expect(await logs.getRetentionDays(), 0);
    for (var i = 0; i < 13; i++) {
      logs.add('entry $i', level: LogLevel.debug);
    }
    now = now.add(const Duration(days: 3));
    logs.add('day four');
    for (var i = 0; i < 14; i++) {
      final result = await logs.readHistoryPage(i);
      expect(result.pages, 14);
      expect(
        result.entries.single.message,
        i == 0 ? 'day four' : 'entry ${13 - i}',
      );
    }
    expect((await logs.readHistoryPage(14)).entries, isEmpty);
    final oldest = at(root, 'app-2026-01-30.1.log.gz');
    expect(
      utf8.decode(gzip.decode(await oldest.readAsBytes())),
      contains('entry 0'),
    );
    await oldest.writeAsBytes([0]);
    expect((await logs.readHistoryPage(0)).entries.single.message, 'day four');
    expect(
      (await logs.readHistoryPage(1)).entries.single.level,
      LogLevel.debug,
    );
  });

  test(
    'retention only expires direct closed segments; separate manual deletion',
    () async {
      final logs = repository();
      await logs.init();
      logs.add('expired');
      now = now.add(const Duration(days: 2));
      logs.add('keep');
      await logs.readHistoryPage(0);
      for (final path in [
        'old.unknown/app-2026-01-30.1.log.gz',
        'app-2025-02-31.1.log.gz',
        'nested/app-2026-01-30.1.log.gz',
        'other.log.gz',
      ]) {
        await write(root, path, [11]);
      }
      await logs.setRetentionDays(2);
      expect(await at(root, 'app-2026-01-30.1.log.gz').exists(), isFalse);
      expect((await logs.readHistoryPage(0)).entries.single.message, 'keep');
      expect(await at(root, 'nested/app-2026-01-30.1.log.gz').exists(), isTrue);
      expect(await at(root, 'app-2025-02-31.1.log.gz').exists(), isTrue);
      expect(await at(root, 'other.log.gz').exists(), isTrue);
      final restarted = repository();
      await restarted.init();
      expect(await restarted.getRetentionDays(), 2);
      expect(
        await at(root, 'old.unknown/app-2026-01-30.1.log.gz').exists(),
        isTrue,
      );
      await expectLater(
        restarted.deleteOldVersion('old.unknown/..'),
        throwsArgumentError,
      );
      await restarted.deleteOldVersion('old.unknown');
      expect(await restarted.oldVersions(), isEmpty);
      await restarted.setRetentionDays(0);
      now = now.add(const Duration(days: 365));
      restarted.add('much later');
      expect((await restarted.readHistoryPage(0)).pages, 2);
    },
  );

  test('ZIP is a consistent directory snapshot; document staging cleaned on failure', () async {
    final logs = repository();
    await logs.init();
    await write(root, 'old.unknown/nested/binary', [0, 127, 255]);
    await Directory(p.join(root.path, 'old.empty')).create();
    if (!Platform.isWindows) {
      await Link(p.join(root.path, 'outside')).create(support.absolute.path);
    }
    logs.add('first');
    now = now.add(const Duration(days: 1));
    logs.add('second');
    await logs.setRetentionDays(120);
    final expected = <String, List<int>>{};
    await for (final file in root.list(recursive: true, followLinks: false)) {
      if (file is File) {
        expected[p.split(p.relative(file.path, from: root.path)).join('/')] =
            await file.readAsBytes();
      }
    }
    final pendingExport = logs.exportToFile();
    logs.add('after snapshot');
    final file = await pendingExport;
    expect(p.isWithin(root.path, file.path), isFalse);
    final zip = ZipDecoder().decodeBytes(
      await file.readAsBytes(),
      verify: true,
    );
    expect(
      zip.files
          .where((f) => !f.isFile)
          .map((f) => f.name.replaceAll(RegExp(r'/$'), '')),
      contains('old.empty'),
    );
    final actual = {
      for (final f in zip.where((f) => f.isFile)) f.name: f.content,
    };
    expect(actual, expected);
    expect(actual, isNot(contains('log-retention-days')));
    late File staged;
    await expectLater(
      logs.withDocumentExport<void>((f, name) async {
        staged = f;
        expect(name, endsWith('.zip'));
        expect(
          ZipDecoder().decodeBytes(await f.readAsBytes()).files,
          isNotEmpty,
        );
        throw StateError('save failed');
      }),
      throwsStateError,
    );
    expect(await staged.parent.exists(), isFalse);
    expect(
      (await logs.readHistoryPage(0)).entries.first.message,
      'after snapshot',
    );
  });

  test(
    'link cannot redirect migration, retention, writes or manual deletion',
    () async {
      await support.create(recursive: true);
      await external.create(recursive: true);
      await Link(root.path).create(external.absolute.path);
      final logs = repository();
      await logs.init();
      expect(logs.storageWarning, isNotNull);
      expect(await external.list().isEmpty, isTrue);
      await Link(root.path).delete();
      await logs.init();
      final secret = at(support, 'secret');
      await secret.writeAsString('untouched');
      await Link(logs.logFilePath!).create(secret.absolute.path);
      await Link(p.join(root.path, 'old.link')).create(support.absolute.path);
      final closedLink = Link(p.join(root.path, 'app-2025-01-01.1.log.gz'));
      await closedLink.create(secret.absolute.path);
      logs.add('should not write');
      await logs.setRetentionDays(1);
      expect(logs.storageWarning, contains('写入失败'));
      expect(await closedLink.exists(), isTrue);
      await expectLater(logs.deleteOldVersion('old.link'), throwsArgumentError);
      expect(await secret.readAsString(), 'untouched');
    },
    skip: Platform.isWindows
        ? 'symlink creation may require developer mode'
        : false,
  );

  test('旧三字段日志与带来源的四字段日志双向兼容', () async {
    final logs = repository();
    await logs.init();
    logs.add('新日志', level: LogLevel.warn, source: 'core/event');
    logs.add('细节', level: LogLevel.debug, source: 'app/test');
    await logs.readHistoryPage(0);
    final file = File(logs.logFilePath!);
    await file.writeAsString(
      '${jsonEncode([now.toIso8601String(), 'info', '旧日志'])}\n',
      mode: FileMode.append,
    );
    final page = await logs.readHistoryPage(0);
    expect(page.entries.length, 3);
    expect(page.entries[0].message, '旧日志');
    expect(page.entries[0].source, '');
    expect(page.entries[0].formatted, contains('[INFO] 旧日志'));
    expect(page.entries[1].source, 'app/test');
    expect(page.entries[1].level, LogLevel.debug);
    expect(page.entries[2].source, 'core/event');
    expect(page.entries[2].level, LogLevel.warn);
    expect(page.entries[2].formatted, contains('[WARN] [core/event] 新日志'));
    final raw = await file.readAsString();
    expect(raw, contains('"debug"'));
    expect(raw, contains('"core/event"'));
    // 旧归档目录与 log-version 仍随版本迁移保留。
    final next = repository('1.5.0+24');
    await next.init();
    expect(await next.oldVersions(), contains('old.1.4.2+19'));
    expect(
      await File(p.join(root.path, 'log-version')).readAsString(),
      contains('1.5.0+24'),
    );
  });
}
