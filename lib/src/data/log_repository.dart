import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_version.dart';
import 'log_storage.dart';

enum LogLevel { debug, info, warn, error }

extension LogLevelX on LogLevel {
  String get label => name.toUpperCase();

  static LogLevel parse(String? value, {LogLevel fallback = LogLevel.info}) {
    for (final level in LogLevel.values) {
      if (level.name == value) return level;
    }
    return fallback;
  }
}

/// 把核心 `esf_log_level`（Trace=0..Error=4）映射到 App 日志级别。
LogLevel logLevelFromCore(int level, {LogLevel fallback = LogLevel.info}) {
  return switch (level) {
    0 || 1 => LogLevel.debug,
    2 => LogLevel.info,
    3 => LogLevel.warn,
    4 => LogLevel.error,
    _ => fallback,
  };
}

class LogEntry {
  LogEntry(this.time, this.level, this.message, {this.source = ''});

  final DateTime time;
  final LogLevel level;
  final String message;
  final String source;

  String get formatted {
    final tag = source.isEmpty ? '' : ' [$source]';
    return '${time.toIso8601String()} [${level.label}]$tag $message';
  }
}

class _Segment {
  _Segment(this.file, this.day, this.number, this.closed);

  final File file;
  final String day;
  final int number;
  final bool closed;

  static final pattern = RegExp(
    r'^app-(\d{4}-\d{2}-\d{2})\.([1-9]\d*)\.log(\.gz)?$',
  );
}

class LogRepository extends ChangeNotifier {
  LogRepository({
    Directory? supportDirectory,
    this.legacyDirectories,
    this.downloadsDirectory,
    this.temporaryDirectory,
    this.version,
    DateTime Function()? clock,
    int maxFileBytes = 2 * 1024 * 1024,
  }) : _support = supportDirectory,
       _now = clock ?? DateTime.now,
       _maxBytes = maxFileBytes;

  final Directory? _support;
  final Directory? downloadsDirectory;
  final Directory? temporaryDirectory;
  final List<Directory>? legacyDirectories;
  final AppVersion? version;
  final DateTime Function() _now;
  final int _maxBytes;
  final List<LogEntry> _recent = [];
  Future<void> _chain = Future.value();
  LogStorage? _storage;
  _Segment? _active;
  int _size = 0;
  int _days = 0;
  String? _warning;

  LogLevel _minLevel = LogLevel.info;
  LogLevel get minLevel => _minLevel;

  set minLevel(LogLevel value) {
    if (_minLevel == value) return;
    _minLevel = value;
    notifyListeners();
  }

  List<LogEntry> get recent => List.unmodifiable(_recent.reversed);
  List<LogEntry> get visible => List.unmodifiable(
    _recent.reversed.where((e) => e.level.index >= _minLevel.index),
  );
  String? get logFilePath => _active?.file.path;
  String? get storageWarning => _warning;

  LogStorage get _store => _storage ?? (throw StateError('日志存储不可用'));

  Future<T> _serial<T>(Future<T> Function() action, {String? failure}) {
    final result = _chain.then((_) => action());
    _chain = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace _) {
        if (error is FileSystemException || failure != null) {
          _warn('${failure ?? '日志存储操作失败'}：$error');
        }
      },
    );
    return result;
  }

  void _warn(String message) {
    _warning = message;
    debugPrint(message);
    notifyListeners();
  }

  Future<void> init() => _serial(() async {
    try {
      final store = LogStorage(
        _support ?? await getApplicationSupportDirectory(),
      );
      final writerVersion = (version ?? AppVersion.current).full;
      final legacy = [...?legacyDirectories];
      if (legacyDirectories == null && Platform.isAndroid) {
        final external = await getExternalStorageDirectory();
        if (external != null) {
          legacy.add(Directory(p.join(external.path, 'logs')));
        }
      }
      await store.migrate(writerVersion, legacy);
      _storage = store;
      await requireType(
        store.prefs.path,
        FileSystemEntityType.file,
        optional: true,
      );
      _days = await store.prefs.exists()
          ? int.parse((await store.prefs.readAsString()).trim())
          : 0;
      if (_days < 0) throw const FormatException('无效的日志保留天数');
      await _select(_day(_now()));
      await _prune();
      _warning = null;
    } catch (error) {
      _storage = null;
      _active = null;
      _warn('日志存储初始化失败；未启用磁盘写入：$error');
    }
  });

  static String _day(DateTime time) => time.toIso8601String().split('T').first;

  Future<List<_Segment>> _segments() async {
    final root = _store.root;
    await requireType(root.path, FileSystemEntityType.directory);
    final result = <_Segment>[];
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! File) continue;
      final match = _Segment.pattern.firstMatch(p.basename(entity.path));
      if (match == null) continue;
      final day = match[1]!;
      final parsed = DateTime.tryParse('${day}T00:00:00Z');
      final number = int.tryParse(match[2]!);
      if (parsed == null || _day(parsed) != day || number == null) continue;
      result.add(_Segment(entity, day, number, match[3] != null));
    }
    result.sort((a, b) {
      final date = b.day.compareTo(a.day);
      return date == 0 ? b.number.compareTo(a.number) : date;
    });
    return result;
  }

  Future<void> _close(_Segment segment) async {
    // A crash after publication may leave the original as well. It was
    // never reopened for append: regenerate the archive, then remove it.
    await _store.publish(
      File('${segment.file.path}.gz'),
      segment.file.openRead().transform(gzip.encoder),
    );
    await segment.file.delete();
  }

  Future<void> _select(String day) async {
    final segments = await _segments();
    final today = segments.where((s) => s.day == day);
    final latest = today.firstOrNull;
    final number = latest?.number ?? 0;
    _Segment? selected;
    for (final s in segments.where((s) => !s.closed)) {
      final archived =
          await entryType('${s.file.path}.gz') != FileSystemEntityType.notFound;
      if (s.day == day &&
          s.number == number &&
          !archived &&
          await s.file.length() < _maxBytes) {
        selected = s;
      } else {
        await _close(s);
      }
    }
    _activate(selected ?? _newSegment(day, number + 1));
    _size = selected == null ? 0 : await selected.file.length();
  }

  _Segment _newSegment(String day, int number) => _Segment(
    File(p.join(_store.root.path, 'app-$day.$number.log')),
    day,
    number,
    false,
  );

  void _activate(_Segment segment) {
    _active = segment;
    _size = 0;
  }

  void add(
    String message, {
    LogLevel level = LogLevel.info,
    String source = 'app',
  }) {
    final entry = LogEntry(_now(), level, message, source: source);
    _recent.add(entry);
    if (_recent.length > 2000) _recent.removeAt(0);
    _serial(() => _append(entry), failure: '日志写入失败');
    notifyListeners();
  }

  Future<void> _append(LogEntry entry) async {
    var active = _active;
    if (active == null) return;
    await requireType(_store.root.path, FileSystemEntityType.directory);
    final day = _day(entry.time);
    if (active.day != day) {
      await _select(day);
      await _prune();
      active = _active!;
    }
    final fields = <String>[
      entry.time.toIso8601String(),
      entry.level.name,
      entry.message,
      if (entry.source.isNotEmpty) entry.source,
    ];
    final bytes = utf8.encode('${jsonEncode(fields)}\n');
    await requireType(
      active.file.path,
      FileSystemEntityType.file,
      optional: true,
    );
    if (_size > 0 && _size + bytes.length > _maxBytes) {
      await _close(active);
      _activate(_newSegment(day, active.number + 1));
      active = _active!;
      await requireType(active.file.path, FileSystemEntityType.notFound);
    }
    await active.file.writeAsBytes(bytes, mode: FileMode.append, flush: true);
    _size += bytes.length;
  }

  Future<int> getRetentionDays() => _serial(() async {
    if (_storage == null) throw StateError('日志存储不可用');
    return _days;
  });

  Future<void> setRetentionDays(int days) => _serial(() async {
    if (days < 0) throw RangeError.value(days);
    await _store.publish(_store.prefs, Stream.value('$days\n'.codeUnits));
    _days = days;
    await _prune();
  });

  Future<void> _prune() async {
    if (_days == 0) return;
    final now = _now();
    final today = DateTime.utc(now.year, now.month, now.day);
    for (final s in await _segments()) {
      if (s.closed &&
          today.difference(DateTime.parse('${s.day}T00:00:00Z')).inDays >=
              _days) {
        await s.file.delete();
      }
    }
  }

  Future<List<String>> _oldNames() async {
    final root = _store.root;
    await requireType(root.path, FileSystemEntityType.directory);
    final dirs = <String>[];
    await for (final entity in root.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (entity is Directory && name.startsWith('old.') && name.length > 4) {
        dirs.add(name);
      }
    }
    return dirs..sort();
  }

  Future<List<String>> oldVersions() => _serial(_oldNames);

  Future<void> deleteOldVersion(String name) => _serial(() async {
    if (!(await _oldNames()).contains(name)) throw ArgumentError.value(name);
    await Directory(p.join(_store.root.path, name)).delete(recursive: true);
  });

  Future<({List<LogEntry> entries, int pages})> readHistoryPage(int page) =>
      _serial(() async {
        final files = await _segments();
        final entries = <LogEntry>[];
        if (page >= 0 && page < files.length) {
          final segment = files[page];
          Stream<List<int>> bytes = segment.file.openRead();
          if (segment.closed) bytes = bytes.transform(gzip.decoder);
          await for (final line
              in bytes
                  .transform(utf8.decoder)
                  .transform(const LineSplitter())) {
            final fields = jsonDecode(line) as List<dynamic>;
            entries.add(
              LogEntry(
                DateTime.parse(fields[0] as String),
                LogLevelX.parse(fields[1] as String),
                fields[2] as String,
                source: fields.length > 3 ? fields[3] as String? ?? '' : '',
              ),
            );
          }
        }
        return (entries: entries.reversed.toList(), pages: files.length);
      });

  String get _exportName =>
      'esurfing-log-${_now().toIso8601String().replaceAll(RegExp(r'[:.]'), '-')}.zip';

  Future<void> _requireOutside(Directory dir) async {
    final root = await _store.root.resolveSymbolicLinks();
    final path = await dir.resolveSymbolicLinks();
    if (p.equals(root, path) || p.isWithin(root, path)) {
      throw FileSystemException('不能导出到日志目录', path);
    }
  }

  Future<T> withDocumentExport<T>(Future<T> Function(File, String) save) async {
    Directory? stage;
    try {
      final file = await _serial(() async {
        final store = _store;
        final temporary = temporaryDirectory ?? await getTemporaryDirectory();
        await _requireOutside(temporary);
        stage = await temporary.createTemp('document-export-');
        final file = File(p.join(stage!.path, _exportName));
        await compute(encodeLogZip, (store.root.path, file.path));
        return file;
      });
      return await save(file, p.basename(file.path));
    } finally {
      await stage?.delete(recursive: true);
    }
  }

  Future<File> exportToFile() => _serial(() async {
    final downloads = downloadsDirectory ?? await getDownloadsDirectory();
    if (downloads == null) throw const FileSystemException('找不到下载目录');
    await downloads.create(recursive: true);
    await _requireOutside(downloads);
    final dir = Directory(p.join(downloads.path, 'esurfing'));
    await ensureDirectory(dir);
    await _requireOutside(dir);
    final staging = await dir.createTemp('.log-export-');
    try {
      final zip = File(p.join(staging.path, _exportName));
      await compute(encodeLogZip, (_store.root.path, zip.path));
      final base = p.basenameWithoutExtension(zip.path);
      var target = File(p.join(dir.path, '$base.zip'));
      for (
        var i = 1;
        await entryType(target.path) != FileSystemEntityType.notFound;
        i++
      ) {
        target = File(p.join(dir.path, '$base-$i.zip'));
      }
      return await zip.rename(target.path);
    } finally {
      await staging.delete(recursive: true);
    }
  });
}
