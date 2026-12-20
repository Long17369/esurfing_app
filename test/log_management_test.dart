import 'package:esurfing_app/src/data/log_repository.dart';
import 'package:esurfing_app/src/state/app_controller.dart';
import 'package:esurfing_app/src/ui/logs_page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

class _Logs extends LogRepository {
  final deleted = <String>[];
  int days = 0;

  @override
  Future<List<String>> oldVersions() async => ['old.unknown'];

  @override
  Future<void> deleteOldVersion(String name) async => deleted.add(name);

  @override
  Future<int> getRetentionDays() async => days;

  @override
  Future<void> setRetentionDays(int days) async => this.days = days;
}

class _Controller extends ChangeNotifier implements AppController {
  @override
  final _Logs logs = _Logs();
  @override
  LogLevel get logLevel => logs.minLevel;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('旧日志仅在选择目录并确认后删除', (tester) async {
    final controller = _Controller();
    await tester.pumpWidget(
      MaterialApp(home: LogsPage(controller: controller)),
    );
    for (final action in ['取消', '删除']) {
      await tester.tap(find.byTooltip('日志管理'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手动清理旧版本日志'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('old.unknown'));
      await tester.pumpAndSettle();
      expect(controller.logs.deleted, isEmpty);
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
    }
    expect(controller.logs.deleted, ['old.unknown']);
  });

  testWidgets('保留天数仅在保存后生效', (tester) async {
    final controller = _Controller();
    await tester.pumpWidget(
      MaterialApp(home: LogsPage(controller: controller)),
    );
    for (final action in ['取消', '保存']) {
      await tester.tap(find.byTooltip('日志管理'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('自动清理设置'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '14');
      expect(controller.logs.days, 0);
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
    }
    expect(controller.logs.days, 14);
  });
}
