/// 应用版本的四段数值：大版本、小版本、修订号、构建号。
///
/// 内部只保存独立整数，字符串格式仅用于展示、日志标记和 Flutter 所需的
/// pubspec 同步校验。
final class AppVersion implements Comparable<AppVersion> {
  const AppVersion({
    required this.major,
    required this.minor,
    required this.patch,
    required this.build,
  });

  final int major;
  final int minor;
  final int patch;
  final int build;

  static const AppVersion current = AppVersion(
    major: 1,
    minor: 5,
    patch: 0,
    build: 22,
  );

  String get name => '$major.$minor.$patch';
  String get buildNumber => '$build';
  String get full => '$name+$build';
  String get display => '$name ($build)';

  static final RegExp _pattern = RegExp(
    r'^(\d+)\.(\d+)\.(\d+)\+(\d+)$',
  );

  static AppVersion? tryParse(String value) {
    final match = _pattern.firstMatch(value.trim());
    if (match == null) return null;
    final parts = [for (var i = 1; i <= 4; i++) int.tryParse(match[i]!)];
    if (parts.any((part) => part == null)) return null;
    return AppVersion(
      major: parts[0]!,
      minor: parts[1]!,
      patch: parts[2]!,
      build: parts[3]!,
    );
  }

  static AppVersion parse(String value) {
    final parsed = tryParse(value);
    if (parsed == null) throw FormatException('无法解析版本号', value);
    return parsed;
  }

  @override
  int compareTo(AppVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    if (patch != other.patch) return patch.compareTo(other.patch);
    return build.compareTo(other.build);
  }

  @override
  bool operator ==(Object other) =>
      other is AppVersion &&
      major == other.major &&
      minor == other.minor &&
      patch == other.patch &&
      build == other.build;

  @override
  int get hashCode => Object.hash(major, minor, patch, build);

  @override
  String toString() => full;
}
