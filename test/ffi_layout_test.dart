import 'dart:ffi';

import 'package:esurfing_app/src/data/log_repository.dart';
import 'package:esurfing_app/src/ffi/esf_bindings.dart';
import 'package:esurfing_app/src/ffi/esf_models.dart';
import 'package:esurfing_app/src/ffi/esf_types.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('FFI ABI', () {
    test('ESF 版本化结构体与 C 布局一致', () {
      final pointerSize = sizeOf<IntPtr>();
      expect(sizeOf<EsfVersionInfo>(), pointerSize == 8 ? 32 : 24);
      expect(sizeOf<EsfInitOptions>(), pointerSize == 8 ? 32 : 24);
      // struct_size/abi_version 两个头字段后，preTerm/keep/int 与 double
      // 按 8 字节对齐：64 位 64 字节，32 位 56 字节。
      expect(sizeOf<EsfConfig>(), pointerSize == 8 ? 64 : 56);
    });

    test('EsfCallbacks 为四个指针', () {
      final pointerSize = sizeOf<IntPtr>();
      expect(sizeOf<EsfCallbacks>(), 4 * sizeOf<Pointer<Void>>());
      expect(sizeOf<EsfLogRecord>(), pointerSize == 8 ? 48 : 28);
    });

    test('核心结构化日志级别映射到 App 级别', () {
      expect(logLevelFromCore(EsfLogLevel.trace), LogLevel.debug);
      expect(logLevelFromCore(EsfLogLevel.debug), LogLevel.debug);
      expect(logLevelFromCore(EsfLogLevel.info), LogLevel.info);
      expect(logLevelFromCore(EsfLogLevel.warn), LogLevel.warn);
      expect(logLevelFromCore(EsfLogLevel.error), LogLevel.error);
      expect(logLevelFromCore(99), LogLevel.info);
    });

    test('EsfAbi 与头文件数值宏一致', () {
      expect(EsfAbi.versionMajor, 1);
      expect(EsfAbi.versionMinor, 3);
      expect(EsfAbi.versionPatch, 0);
      expect(EsfAbi.versionBuild, 1);
      expect(EsfAbi.abiVersion, 1);
    });
  });

  group('核心版本模型', () {
    test('解析四数字版本并比较数值字段', () {
      final version = EsfVersion.tryParse('1.3.0+1');
      expect(version, isNotNull);
      expect(version!.major, 1);
      expect(version.minor, 3);
      expect(version.patch, 0);
      expect(version.build, 1);
      expect(version.text, '1.3.0+1');
      expect(
        const EsfVersion(
          major: 1,
          minor: 3,
          patch: 0,
          build: 1,
        ).compareTo(const EsfVersion(major: 1, minor: 3, patch: 1, build: 0)),
        lessThan(0),
      );
      expect(EsfVersion.tryParse('1.2.4')?.build, 0);
      expect(EsfVersion.tryParse('bad'), isNull);
    });

    test('兼容性检查使用数值版本、ABI 与初始化结果', () {
      const version = EsfVersion(major: 1, minor: 3, patch: 0, build: 1);
      expect(
        EsfBindings.compatibilityError(version: version, ownedEvents: true),
        isNull,
      );
      expect(
        EsfBindings.compatibilityError(
          version: const EsfVersion(major: 2, minor: 0, patch: 0, build: 0),
          ownedEvents: true,
        ),
        contains('ABI 版本不兼容'),
      );
      expect(
        EsfBindings.compatibilityError(
          version: const EsfVersion(major: 1, minor: 2, patch: 4, build: 0),
          ownedEvents: true,
        ),
        contains('版本过低'),
      );
      expect(
        EsfBindings.compatibilityError(
          version: version,
          ownedEvents: true,
          abiVersion: 2,
        ),
        contains('ABI 版本不兼容'),
      );
      expect(
        EsfBindings.compatibilityError(
          version: version,
          ownedEvents: true,
          structSizeOk: false,
        ),
        contains('结构布局不兼容'),
      );
      expect(
        EsfBindings.compatibilityError(
          version: version,
          ownedEvents: true,
          initStatus: EsfStatus.abi,
        ),
        contains('初始化失败'),
      );
      expect(
        EsfBindings.compatibilityError(
          version: version,
          ownedEvents: true,
          initStatus: EsfStatus.version,
        ),
        contains('初始化失败'),
      );
      expect(
        EsfBindings.compatibilityError(
          version: version,
          ownedEvents: true,
          missingSymbol: 'esf_init',
        ),
        allOf(contains('esf_init'), contains('升级')),
      );
      expect(
        EsfBindings.compatibilityError(version: version, ownedEvents: false),
        contains('esf_set_owned_event_cb'),
      );
    });
  });

  group('会话模型', () {
    test('SessionParams 往返序列化', () {
      const params = SessionParams(
        account: '13800000000',
        password: 'secret',
        clientId: 'client-1',
        server: '1.2.3.4',
        port: 8080,
        keepInterval: 30,
        preTerm: false,
      );
      final restored = SessionParams.fromMap(params.toMap());
      expect(restored.account, params.account);
      expect(restored.port, params.port);
      expect(restored.keepInterval, params.keepInterval);
      expect(restored.preTerm, isFalse);
    });

    test('SessionSnapshot 往返序列化', () {
      const snapshot = SessionSnapshot(
        phase: SessionPhase.keeping,
        message: '保活中',
        ipv4: '10.0.0.2',
        mac: '02:11:22:33:44:55',
        keepRunning: true,
      );
      final restored = SessionSnapshot.fromMap(snapshot.toMap());
      expect(restored.phase, SessionPhase.keeping);
      expect(restored.isOnline, isTrue);
      expect(restored.mac, snapshot.mac);
    });

    test('客户端模式只暴露 Windows / Android，「自动」归一为平台默认', () {
      expect(EsfMode.normalize(EsfMode.windows), EsfMode.windows);
      expect(EsfMode.normalize(EsfMode.android), EsfMode.android);
      expect(EsfMode.normalize(EsfMode.auto), EsfMode.platformDefault);
      expect(EsfMode.normalize(99), EsfMode.platformDefault);
    });
  });
}
