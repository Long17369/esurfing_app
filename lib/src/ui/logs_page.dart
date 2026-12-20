import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../data/log_repository.dart';
import '../platform/android_shell.dart';
import '../state/app_controller.dart';

class LogsPage extends StatelessWidget {
  const LogsPage({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([controller, controller.logs]),
      builder: (context, _) {
        final logs = controller.logs;
        final entries = logs.visible;
        final level = controller.logLevel;
        return Scaffold(
          appBar: AppBar(
            title: const Text('实时日志'),
            actions: [
              _LevelMenu(level: level, onChanged: controller.setLogLevel),
              IconButton(
                tooltip: '查看此版本的磁盘历史',
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => _LogHistoryPage(logs: logs),
                  ),
                ),
                icon: const Icon(Icons.history),
              ),
              IconButton(
                tooltip: '复制当前级别',
                onPressed: entries.isEmpty
                    ? null
                    : () async {
                        await Clipboard.setData(
                          ClipboardData(
                            text: entries.map((e) => e.formatted).join('\n'),
                          ),
                        );
                        controller.logs.add(
                          '复制当前显示日志：${entries.length} 条（级别 ${level.label}）',
                          source: 'ui/logs',
                        );
                        if (context.mounted) {
                          _toast(context, '已复制 ${entries.length} 条日志');
                        }
                      },
                icon: const Icon(Icons.copy_all),
              ),
              IconButton(
                tooltip: '导出整个日志目录（ZIP）',
                onPressed: () => _export(context),
                icon: const Icon(Icons.download),
              ),
              PopupMenuButton<String>(
                tooltip: '日志管理',
                onSelected: (action) => _manage(context, action),
                itemBuilder: (_) => [
                  if (Platform.isWindows || Platform.isMacOS)
                    const PopupMenuItem(value: 'open', child: Text('打开日志目录')),
                  const PopupMenuItem(
                    value: 'retention',
                    child: Text('自动清理设置'),
                  ),
                  const PopupMenuItem(value: 'old', child: Text('手动清理旧版本日志')),
                ],
              ),
            ],
          ),
          body: Column(
            children: [
              if (logs.storageWarning case final warning?)
                Padding(padding: const EdgeInsets.all(8), child: Text(warning)),
              Expanded(
                child: entries.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            '暂无 ${level.label} 及以上级别的日志',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.only(bottom: 24),
                        itemCount: entries.length,
                        itemBuilder: (context, index) {
                          final entry = entries[index];
                          return _LogTile(entry: entry);
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _manage(BuildContext context, String action) async {
    final logs = controller.logs;
    try {
      if (action == 'open') {
        final path = logs.logFilePath;
        if (path == null) throw StateError('日志目录尚未初始化');
        final dir = File(path).parent.path;
        if (Platform.isWindows) {
          final windows = Platform.environment['SystemRoot'];
          if (windows == null || windows.isEmpty) {
            throw StateError('找不到 Windows 系统目录');
          }
          // Explorer's exit code does not indicate whether it opened a folder.
          await Process.start('$windows\\explorer.exe', [
            dir,
          ], mode: ProcessStartMode.detached);
        } else {
          final result = await Process.run('/usr/bin/open', [dir]);
          if (result.exitCode != 0) throw StateError('${result.stderr}');
        }
      } else if (action == 'retention') {
        final current = await logs.getRetentionDays();
        if (!context.mounted) return;
        final days = await showDialog<int>(
          context: context,
          builder: (_) => _RetentionDialog(current: current),
        );
        if (days == null) return;
        await logs.setRetentionDays(days);
        logs.add('设置日志保留天数：$days', source: 'ui/logs');
        if (context.mounted) _toast(context, '日志保留设置已保存');
      } else if (action == 'old') {
        final versions = await logs.oldVersions();
        if (!context.mounted) return;
        if (versions.isEmpty) {
          _toast(context, '没有旧版本日志');
          return;
        }
        final name = await showDialog<String>(
          context: context,
          builder: (ctx) => SimpleDialog(
            title: const Text('选择要清理的旧日志目录'),
            children: [
              for (final name in versions)
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(ctx, name),
                  child: Text(name),
                ),
            ],
          ),
        );
        if (!context.mounted || name == null) return;
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('永久删除旧日志？'),
            content: Text('将删除 $name 中的全部日志。此操作不可撤销。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('删除'),
              ),
            ],
          ),
        );
        if (confirmed != true) return;
        await logs.deleteOldVersion(name);
        logs.add('清理旧版本日志：$name', source: 'ui/logs');
        if (context.mounted) _toast(context, '已清理 $name');
      }
    } catch (error) {
      logs.add(
        '日志操作失败（操作：$action）：$error',
        level: LogLevel.error,
        source: 'ui/logs',
      );
      if (context.mounted) _toast(context, '日志操作失败：$error');
    }
  }

  Future<void> _export(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final logs = controller.logs;
    try {
      logs.add('开始导出日志 ZIP（包含全部级别与旧版本）', source: 'ui/logs');
      if (Platform.isAndroid) {
        final saved = await logs.withDocumentExport(
          (file, name) => AndroidShell.exportLogDocument(file.path, name),
        );
        logs.add('导出日志完成：${saved ? '已保存' : '用户取消或未保存'}', source: 'ui/logs');
        if (context.mounted && saved) _toast(context, '已导出完整历史日志');
        return;
      }
      final file = await logs.exportToFile();
      logs.add('导出日志完成：${file.path}', source: 'ui/logs');
      if (!context.mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('已导出历史日志'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('整个日志目录（含旧版本）已保存为 ZIP：'),
              const SizedBox(height: 8),
              SelectableText(
                file.path,
                style: Theme.of(dialogContext).textTheme.bodySmall,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: file.path));
                if (dialogContext.mounted) Navigator.pop(dialogContext);
                messenger
                  ..clearSnackBars()
                  ..showSnackBar(const SnackBar(content: Text('已复制文件路径')));
              },
              child: const Text('复制路径'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('好'),
            ),
          ],
        ),
      );
    } catch (error) {
      logs.add('导出日志失败：$error', level: LogLevel.error, source: 'ui/logs');
      if (!context.mounted) return;
      messenger
        ..clearSnackBars()
        ..showSnackBar(SnackBar(content: Text('导出失败：$error')));
    }
  }

  void _toast(BuildContext context, String message) {
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }
}

class _RetentionDialog extends StatefulWidget {
  const _RetentionDialog({required this.current});
  final int current;

  @override
  State<_RetentionDialog> createState() => _RetentionDialogState();
}

class _RetentionDialogState extends State<_RetentionDialog> {
  late int? days = widget.current;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('自动清理设置'),
    content: TextFormField(
      initialValue: '${widget.current}',
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      decoration: const InputDecoration(
        labelText: '保留天数（0 表示永久保留）',
        helperText: '只清理当前版本已归档的过期日志，不清理旧版本目录。',
        helperMaxLines: 3,
      ),
      onChanged: (text) => setState(() => days = int.tryParse(text)),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: days == null ? null : () => Navigator.pop(context, days),
        child: const Text('保存'),
      ),
    ],
  );
}

class _LogHistoryPage extends StatefulWidget {
  const _LogHistoryPage({required this.logs});

  final LogRepository logs;

  @override
  State<_LogHistoryPage> createState() => _LogHistoryPageState();
}

class _LogHistoryPageState extends State<_LogHistoryPage> {
  int _page = 0;
  late var _history = widget.logs.readHistoryPage(0);

  void _load(int page) => setState(() {
    _page = page;
    _history = widget.logs.readHistoryPage(page);
  });

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('历史日志'),
      actions: [
        IconButton(
          tooltip: '重新加载最新日志',
          onPressed: () => _load(0),
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: FutureBuilder(
      future: _history,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(child: Text('读取历史日志失败：${snapshot.error}'));
        }
        final history = snapshot.requireData;
        final entries = history.entries
            .where((entry) => entry.level.index >= widget.logs.minLevel.index)
            .toList();
        return Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: '较新',
                  onPressed: _page == 0 ? null : () => _load(_page - 1),
                  icon: const Icon(Icons.chevron_left),
                ),
                Text(
                  '${history.pages == 0 ? 0 : _page + 1} / ${history.pages}',
                ),
                IconButton(
                  tooltip: '较旧',
                  onPressed: _page + 1 >= history.pages
                      ? null
                      : () => _load(_page + 1),
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
            Expanded(
              child: entries.isEmpty
                  ? const Center(child: Text('此页暂无符合级别的日志'))
                  : ListView.builder(
                      key: ValueKey(_page),
                      itemCount: entries.length,
                      itemBuilder: (context, index) =>
                          _LogTile(entry: entries[index]),
                    ),
            ),
          ],
        );
      },
    ),
  );
}

class _LogTile extends StatelessWidget {
  const _LogTile({required this.entry});

  final LogEntry entry;

  @override
  Widget build(BuildContext context) => ListTile(
    dense: true,
    leading: _LevelDot(level: entry.level),
    title: Text(
      entry.source.isEmpty
          ? entry.message
          : '[${entry.source}] ${entry.message}',
    ),
    subtitle: Text(entry.time.toLocal().toString().split('.').first),
  );
}

/// 日志显示级别选择（持久化在 `ui.logLevel`，默认 INFO）。
class _LevelMenu extends StatelessWidget {
  const _LevelMenu({required this.level, required this.onChanged});

  final LogLevel level;
  final ValueChanged<LogLevel> onChanged;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<LogLevel>(
      tooltip: '显示级别',
      initialValue: level,
      onSelected: onChanged,
      itemBuilder: (context) => [
        for (final value in LogLevel.values.reversed)
          PopupMenuItem(
            value: value,
            child: Row(
              children: [
                Icon(value == level ? Icons.check : Icons.remove, size: 18),
                const SizedBox(width: 8),
                Text(value.label),
              ],
            ),
          ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Center(
          child: Row(
            children: [
              const Icon(Icons.filter_list, size: 18),
              const SizedBox(width: 4),
              Text(level.label),
            ],
          ),
        ),
      ),
    );
  }
}

class _LevelDot extends StatelessWidget {
  const _LevelDot({required this.level});

  final LogLevel level;

  @override
  Widget build(BuildContext context) {
    final color = switch (level) {
      LogLevel.error => Theme.of(context).colorScheme.error,
      LogLevel.warn => Colors.orange,
      LogLevel.info => Theme.of(context).colorScheme.primary,
      LogLevel.debug => Theme.of(context).colorScheme.outline,
    };
    return Container(
      width: 10,
      height: 10,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}
