import 'dart:io';

import 'package:esurfing_app/src/data/config_repository.dart';
import 'package:esurfing_app/src/data/log_repository.dart';
import 'package:esurfing_app/src/state/app_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('旧私有日志和新版外部日志一起保留、查看并导出', () async {
    final root = await Directory.systemTemp.createTemp('esurfing-log-test-');
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProvider, (_) async => root.path);
    addTearDown(() async {
      messenger.setMockMethodCallHandler(pathProvider, null);
      await root.delete(recursive: true);
    });
    final internal = await Directory('${root.path}/logs').create();
    final external = await Directory('${root.path}/external').create();
    final old = File('${internal.path}/app.log.1');
    const previous = '2026-01-01T00:00:00 [DEBUG] old entry\ncontinuation\n';
    await old.writeAsString(previous);
    await old.setLastModified(DateTime(2026));
    final logs = LogRepository(androidLogStorage: () async => external);
    await logs.init();
    logs.add('new entry');
    final contents = await logs.collectAll();
    expect(contents, startsWith(previous));
    expect(contents, contains('[INFO] new entry'));
    expect(logs.logFilePath, '${external.path}/logs/app.log');

    final reopened = LogRepository(androidLogStorage: () async => external);
    await reopened.init();
    expect(
      (await reopened.readHistoryPage(0)).entries.single.message,
      'new entry',
    );
    expect(
      (await reopened.readHistoryPage(1)).entries.single.message,
      'old entry\ncontinuation',
    );
    String? stagedPath;
    final canceled = await reopened.withDocumentExport((file, name) async {
      stagedPath = file.path;
      expect(name, endsWith('.txt'));
      expect(await file.readAsString(), contents);
      return false;
    });
    expect(canceled, isFalse);
    expect(await File(stagedPath!).exists(), isFalse);
  });

  group('日志级别过滤', () {
    test('默认只看 INFO 及以上', () {
      final logs = LogRepository();
      logs.add('细节', level: LogLevel.debug);
      logs.add('正常', level: LogLevel.info);
      logs.add('警告', level: LogLevel.warn);
      logs.add('错误', level: LogLevel.error);

      expect(logs.minLevel, LogLevel.info);
      // visible 最新在前，且不含 debug。
      expect(logs.visible.map((e) => e.message), ['错误', '警告', '正常']);
      // recent 保留全部级别，导出不受展示阈值影响。
      expect(logs.recent.length, 4);
    });

    test('切到 DEBUG 后能看到全部，切到 ERROR 后只剩错误', () {
      final logs = LogRepository()
        ..add('细节', level: LogLevel.debug)
        ..add('错误', level: LogLevel.error);

      logs.minLevel = LogLevel.debug;
      expect(logs.visible.length, 2);

      logs.minLevel = LogLevel.error;
      expect(logs.visible.map((e) => e.message), ['错误']);
    });

    test('非法级别名回落为 INFO', () {
      expect(LogLevelX.parse('verbose'), LogLevel.info);
      expect(LogLevelX.parse(null), LogLevel.info);
      expect(LogLevelX.parse('warn'), LogLevel.warn);
    });
  });

  group('配置持久化', () {
    test('ui.logLevel 默认 info 且能往返', () {
      expect(const UiConfig().logLevel, 'info');
      final json = const UiConfig().copyWith(logLevel: 'debug').toJson();
      expect(json['logLevel'], 'debug');
      expect(UiConfig.fromJson(json).logLevel, 'debug');
      // 老配置文件没有该字段时回落 info。
      expect(UiConfig.fromJson(const {}).logLevel, 'info');
    });

    test('后台销毁与效率模式开关默认值、往返与旧配置回落', () {
      const defaults = UiConfig();
      expect(defaults.hideInBackground, isFalse);
      expect(defaults.autoDestroyBackgroundUi, isFalse);
      expect(defaults.backgroundDestroyMinutes, 30);
      expect(defaults.efficiencyMode, isTrue);

      final json = defaults
          .copyWith(
            hideInBackground: true,
            backgroundDestroyMinutes: 5,
            efficiencyMode: false,
          )
          .toJson();
      final restored = UiConfig.fromJson(json);
      expect(restored.hideInBackground, isTrue);
      expect(restored.autoDestroyBackgroundUi, isFalse);
      expect(restored.backgroundDestroyMinutes, 5);
      expect(restored.efficiencyMode, isFalse);

      // 老配置文件缺这三个字段时使用默认值。
      final legacy = UiConfig.fromJson(const {'closeToTray': false});
      expect(legacy.hideInBackground, isFalse);
      expect(legacy.autoDestroyBackgroundUi, isFalse);
      expect(legacy.backgroundDestroyMinutes, 30);
      expect(legacy.efficiencyMode, isTrue);

      expect(
        UiConfig.fromJson(const {
          'hideInBackground': true,
          'backgroundDestroyMinutes': 5,
        }).autoDestroyBackgroundUi,
        isTrue,
      );
      expect(
        UiConfig.fromJson(const {
          'hideInBackground': true,
          'backgroundDestroyMinutes': 0,
        }).autoDestroyBackgroundUi,
        isFalse,
      );
      final destroyOnly = defaults.copyWith(autoDestroyBackgroundUi: true);
      final roundTrip = UiConfig.fromJson(destroyOnly.toJson());
      expect(roundTrip.hideInBackground, isFalse);
      expect(roundTrip.autoDestroyBackgroundUi, isTrue);
    });
  });

  group('保活间隔展示', () {
    test('0 表示跟随核心默认值', () {
      expect(AppController.keepIntervalLabel(0), contains('默认'));
      expect(AppController.keepIntervalLabel(15), '15 秒');
      expect(AppController.keepIntervalLabel(2.5), '2.5 秒');
    });
  });
}
