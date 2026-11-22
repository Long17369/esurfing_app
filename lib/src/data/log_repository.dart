import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

enum LogLevel { debug, info, warn, error }

extension LogLevelX on LogLevel {
  String get label => switch (this) {
    LogLevel.debug => 'DEBUG',
    LogLevel.info => 'INFO',
    LogLevel.warn => 'WARN',
    LogLevel.error => 'ERROR',
  };

  static LogLevel parse(String? value, {LogLevel fallback = LogLevel.info}) {
    for (final level in LogLevel.values) {
      if (level.name == value) return level;
    }
    return fallback;
  }
}

class LogEntry {
  LogEntry(this.time, this.level, this.message);

  final DateTime time;
  final LogLevel level;
  final String message;

  String get formatted =>
      '${time.toIso8601String()} [${level.name.toUpperCase()}] $message';
}

/// 最近日志（内存）+ 按大小轮转的文件日志。
///
/// 内存与文件都保留所有级别，级别阈值只影响 UI 展示（默认 INFO），
/// 导出时给出完整内容。
class LogRepository extends ChangeNotifier {
  LogRepository({Future<Directory?> Function()? androidLogStorage})
    : _androidLogStorage =
          androidLogStorage ??
          (Platform.isAndroid ? getExternalStorageDirectory : null);

  static const int _maxRecent = 2000;
  static const int _maxFileBytes = 2 * 1024 * 1024;
  static const int _maxFiles = 5;

  final List<LogEntry> _recent = [];
  final Future<Directory?> Function()? _androidLogStorage;
  Directory? _legacyDir;
  Directory? _logDir;
  File? _file;
  Future<void> _writeChain = Future.value();
  LogLevel _minLevel = LogLevel.info;
  String? _storageWarning;

  String? get storageWarning => _storageWarning;

  /// 展示用的级别下限。低于它的条目不会出现在 [visible] 里。
  LogLevel get minLevel => _minLevel;

  set minLevel(LogLevel value) {
    if (_minLevel == value) return;
    _minLevel = value;
    notifyListeners();
  }

  /// 全部条目（最新在前）。
  List<LogEntry> get recent => List.unmodifiable(_recent.reversed);

  /// 按 [minLevel] 过滤后的条目（最新在前），供日志页展示。
  List<LogEntry> get visible => List.unmodifiable(
    _recent.reversed.where((e) => e.level.index >= _minLevel.index),
  );

  String? get logFilePath => _file?.path;

  Future<void> init() async {
    final support = await getApplicationSupportDirectory();
    final internal = Directory('${support.path}/logs');
    var logDir = internal;
    final resolveExternal = _androidLogStorage;
    if (resolveExternal != null) {
      try {
        final external = await resolveExternal();
        if (external == null) {
          throw const FileSystemException('应用外部存储不可用');
        }
        final candidate = Directory('${external.path}/logs');
        await candidate.create(recursive: true);
        logDir = candidate;
        // Read old files in place: this avoids losing history on a partial move.
        _legacyDir = internal;
      } on FileSystemException catch (error) {
        _warnStorage(error);
      } on PlatformException catch (error) {
        _warnStorage(error);
      }
    }
    await logDir.create(recursive: true);
    _logDir = logDir;
    _file = File('${logDir.path}/app.log');
    await _rotateIfNeeded();
  }

  void _warnStorage(Object error) {
    _storageWarning = '无法使用 Android 外部日志目录，暂存到应用内部：$error';
    debugPrint(_storageWarning);
  }

  void add(String message, {LogLevel level = LogLevel.info}) {
    final entry = LogEntry(DateTime.now(), level, message);
    _recent.add(entry);
    if (_recent.length > _maxRecent) {
      _recent.removeRange(0, _recent.length - _maxRecent);
    }
    notifyListeners();
    _writeChain = _writeChain.then((_) => _append(entry.formatted)).catchError((
      Object error,
    ) {
      final warning = '日志写入失败：$error';
      if (_storageWarning != warning) {
        _storageWarning = warning;
        notifyListeners();
      }
      debugPrint(warning);
    });
  }

  Future<void> _append(String line) async {
    final file = _file;
    if (file == null) return;
    await file.writeAsString('$line\n', mode: FileMode.append, flush: false);
    if (await file.length() > _maxFileBytes) await _rotate();
  }

  Future<void> _rotateIfNeeded() async {
    final file = _file;
    if (file == null) return;
    if (await file.exists() && await file.length() > _maxFileBytes) {
      await _rotate();
    }
  }

  Future<void> _rotate() async {
    final file = _file;
    if (file == null) return;
    for (var i = _maxFiles - 1; i >= 1; i--) {
      final from = File('${file.path}.$i');
      if (await from.exists()) {
        await from.rename('${file.path}.${i + 1}');
      }
    }
    if (await file.exists()) await file.rename('${file.path}.1');
    // 轮转后最老的一份可能超出保留数量，直接删掉。
    final oldest = File('${file.path}.${_maxFiles + 1}');
    if (await oldest.exists()) await oldest.delete();
  }

  /// 合并所有轮转文件 + 当前文件（旧 → 新），返回完整历史日志文本。
  Future<String> collectAll() => _readWithWritesPaused(() async {
    final files = await _historyFiles();
    final buffer = StringBuffer();
    for (final file in files.reversed) {
      buffer.write(await file.readAsString());
    }
    if (buffer.isEmpty) {
      buffer.write(_recent.map((e) => e.formatted).join('\n'));
    }
    return buffer.toString();
  });

  Future<T> _readWithWritesPaused<T>(Future<T> Function() read) {
    final result = _writeChain.then((_) => read());
    _writeChain = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {
        // The caller receives the error; it must not stop future writes.
      },
    );
    return result;
  }

  Future<List<File>> _historyFiles() async {
    final files = <(File, DateTime, int)>[];
    for (final dir in [_logDir, _legacyDir]) {
      if (dir == null) continue;
      for (var i = 0; i <= _maxFiles; i++) {
        final file = File('${dir.path}/app.log${i == 0 ? '' : '.$i'}');
        final stat = await file.stat();
        if (stat.type == FileSystemEntityType.file) {
          files.add((file, stat.modified, files.length));
        }
      }
    }
    if (_legacyDir != null) {
      files.sort((a, b) {
        final order = b.$2.compareTo(a.$2);
        return order != 0 ? order : a.$3.compareTo(b.$3);
      });
    }
    return files.map((entry) => entry.$1).toList();
  }

  static final _entryHeader = RegExp(
    r'^(\S+) \[(DEBUG|INFO|WARN|ERROR)\] (.*)$',
  );

  /// Each rotated file is a separate page, newest file first.
  Future<({List<LogEntry> entries, int pages})> readHistoryPage(int page) =>
      _readWithWritesPaused(() async {
        final files = await _historyFiles();
        if (page >= files.length) {
          return (entries: <LogEntry>[], pages: files.length);
        }
        final entries = <LogEntry>[];
        DateTime? time;
        var level = LogLevel.info;
        var message = StringBuffer();
        await for (final line
            in files[page]
                .openRead()
                .transform(utf8.decoder)
                .transform(const LineSplitter())) {
          final match = _entryHeader.firstMatch(line);
          final parsed = match == null ? null : DateTime.tryParse(match[1]!);
          if (parsed != null) {
            if (time != null) entries.add(LogEntry(time, level, '$message'));
            time = parsed;
            level = LogLevelX.parse(match![2]!.toLowerCase());
            message = StringBuffer(match[3]!);
          } else if (time != null) {
            message.write('\n$line');
          }
        }
        if (time != null) entries.add(LogEntry(time, level, '$message'));
        return (entries: entries.reversed.toList(), pages: files.length);
      });

  String get _exportBaseName =>
      'esurfing-log-${DateTime.now().toIso8601String().replaceAll(RegExp(r'[:.]'), '-')}';

  Future<T> withDocumentExport<T>(
    Future<T> Function(File file, String name) save,
  ) async {
    final cache = await getTemporaryDirectory();
    final staging = await cache.createTemp('log-export-');
    final name = '$_exportBaseName.txt';
    final target = File('${staging.path}/$name');
    try {
      await _readWithWritesPaused(() async {
        final files = await _historyFiles();
        final sink = target.openWrite();
        try {
          for (final file in files.reversed) {
            await sink.addStream(file.openRead());
          }
          if (files.isEmpty) {
            sink.write(_recent.map((e) => e.formatted).join('\n'));
          }
        } finally {
          await sink.close();
        }
      });
      return await save(target, name);
    } finally {
      if (await target.exists()) await target.delete();
      await staging.delete();
    }
  }

  Future<File> exportToFile() async {
    final dir = await _exportDirectory();
    await dir.create(recursive: true);
    final target = File(
      '${dir.path}${Platform.pathSeparator}$_exportBaseName.log',
    );
    await target.writeAsString(await collectAll(), flush: true);
    return target;
  }

  Future<Directory> _exportDirectory() async {
    if (!Platform.isAndroid && !Platform.isIOS) {
      final downloads = await getDownloadsDirectory();
      if (downloads != null) return Directory('${downloads.path}/esurfing');
    }
    final fallback = _logDir ?? await getApplicationSupportDirectory();
    return Directory('${fallback.path}/exports');
  }
}
