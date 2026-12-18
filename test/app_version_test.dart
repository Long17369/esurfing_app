import 'dart:io';

import 'package:esurfing_app/src/app_version.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('四数字版本常量为独立整数并与 pubspec 同步', () {
    const version = AppVersion.current;
    expect(version.major, 1);
    expect(version.minor, 5);
    expect(version.patch, 0);
    expect(version.build, 22);
    expect(version.name, '1.5.0');
    expect(version.buildNumber, '22');
    expect(version.display, '1.5.0 (22)');
    expect(version.full, '1.5.0+22');

    final pubspec = File('pubspec.yaml').readAsLinesSync();
    final line = pubspec.firstWhere((line) => line.startsWith('version:'));
    final parsed = AppVersion.parse(line.substring('version:'.length).trim());
    expect(parsed, version);
    expect(parsed.full, '1.5.0+22');
  });

  test('版本比较使用数值字段，解析拒绝非四数字格式', () {
    const current = AppVersion(major: 1, minor: 5, patch: 0, build: 22);
    expect(
      current.compareTo(
        const AppVersion(major: 1, minor: 5, patch: 0, build: 21),
      ),
      greaterThan(0),
    );
    expect(
      current.compareTo(
        const AppVersion(major: 1, minor: 5, patch: 1, build: 0),
      ),
      lessThan(0),
    );
    expect(AppVersion.tryParse('1.5.0+22'), current);
    expect(AppVersion.tryParse('1.5.0'), isNull);
    expect(AppVersion.tryParse('1.5.0+'), isNull);
  });

  test('各平台应用版本配置由 Flutter 从 pubspec 自动派生', () {
    final android = File('android/app/build.gradle.kts').readAsStringSync();
    expect(android, contains('versionCode = flutter.versionCode'));
    expect(android, contains('versionName = flutter.versionName'));

    final macosPlist = File('macos/Runner/Info.plist').readAsStringSync();
    expect(macosPlist, contains(r'<string>$(FLUTTER_BUILD_NAME)</string>'));
    expect(macosPlist, contains(r'<string>$(FLUTTER_BUILD_NUMBER)</string>'));

    final windowsCmake = File(
      'windows/runner/CMakeLists.txt',
    ).readAsStringSync();
    for (final name in [
      'FLUTTER_VERSION_MAJOR',
      'FLUTTER_VERSION_MINOR',
      'FLUTTER_VERSION_PATCH',
      'FLUTTER_VERSION_BUILD',
    ]) {
      expect(windowsCmake, contains(name));
    }
    final runnerRc = File('windows/runner/Runner.rc').readAsStringSync();
    expect(
      runnerRc,
      contains(
        'FLUTTER_VERSION_MAJOR,FLUTTER_VERSION_MINOR,'
        'FLUTTER_VERSION_PATCH,FLUTTER_VERSION_BUILD',
      ),
    );
  });
}
