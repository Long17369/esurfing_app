import 'dart:ffi';
import 'dart:io' show Platform;

import 'package:ffi/ffi.dart';

/// `esf_status` 取值。失败码与核心层一一对应。
abstract final class EsfStatus {
  static const int ok = 0;
  static const int auth = 1;
  static const int prepare = 2;
  static const int session = 3;
  static const int net = 4;
  static const int unexpected = 5;
  static const int invalidArg = 6;
  static const int noMemory = 7;
  static const int cancelled = 8;
  static const int abi = 9;
  static const int version = 10;

  static String describe(int rc) => switch (rc) {
    ok => '成功',
    auth => '认证失败',
    prepare => '准备阶段失败',
    session => '会话同步失败',
    net => '外网仍未放行',
    unexpected => '未预料的错误',
    invalidArg => '参数不合法',
    noMemory => '内存不足',
    cancelled => '已取消',
    abi => 'ABI 不匹配',
    version => '版本不满足要求',
    _ => '未知错误($rc)',
  };
}

abstract final class EsfMode {
  static const int auto = 0;
  static const int windows = 1;
  static const int android = 2;

  /// UI 只暴露 Windows / Android 两种；「自动」按平台解析。
  static int get platformDefault => Platform.isAndroid ? android : windows;

  /// 把历史配置里的「自动」或非法值归一成当前平台的具体模式。
  static int normalize(int mode) =>
      mode == windows || mode == android ? mode : platformDefault;

  static String label(int mode) => switch (mode) {
    auto => '自动',
    windows => 'Windows 模式',
    android => 'Android 模式',
    _ => '未知模式',
  };
}

abstract final class EsfLogLevel {
  static const int trace = 0;
  static const int debug = 1;
  static const int info = 2;
  static const int warn = 3;
  static const int error = 4;
}

abstract final class EsfEventKind {
  static const int log = 0;
  static const int step = 1;
  static const int status = 2;
  static const int error = 3;
  static const int banner = 4;
  static const int block = 5;

  static String name(int kind) => switch (kind) {
    log => 'LOG',
    step => 'STEP',
    status => 'STATUS',
    error => 'ERROR',
    banner => 'BANNER',
    block => 'BLOCK',
    _ => 'EVENT',
  };
}

final class EsfClient extends Opaque {}

final class EsfCallbacks extends Struct {
  external Pointer<Void> user;
  external Pointer<NativeFunction<EsfEventCbNative>> onEvent;
  external Pointer<NativeFunction<EsfAskCbNative>> onAsk;
  external Pointer<NativeFunction<EsfCancelCbNative>> onCancel;
}

/// 核心编译期版本宏与 ABI 的 Dart 镜像（见 esurfing_c/include/esurfing.h）。
abstract final class EsfAbi {
  static const int versionMajor = 1;
  static const int versionMinor = 3;
  static const int versionPatch = 0;
  static const int versionBuild = 1;
  static const int abiVersion = 1;
}

/// 与 `esf_log_record` 字段一一对应（ABI 兼容，读取前校验头字段）。
final class EsfLogRecord extends Struct {
  @Size()
  external int structSize;

  @Uint32()
  external int abiVersion;

  @Uint32()
  external int level;

  external Pointer<Utf8> module;

  external Pointer<Utf8> text;

  external Pointer<Utf8> timestamp;

  @Uint32()
  external int event;
}

/// 与 `esf_version_info` 字段一一对应。
final class EsfVersionInfo extends Struct {
  @Size()
  external int structSize;

  @Uint32()
  external int abiVersion;

  @Uint32()
  external int major;

  @Uint32()
  external int minor;

  @Uint32()
  external int patch;

  @Uint32()
  external int build;
}

/// 与 `esf_init_options` 字段一一对应。
final class EsfInitOptions extends Struct {
  @Size()
  external int structSize;

  @Uint32()
  external int abiVersion;

  @Uint32()
  external int requiredVersionMajor;

  @Uint32()
  external int requiredVersionMinor;

  @Uint32()
  external int requiredVersionPatch;

  @Uint32()
  external int requiredVersionBuild;
}

/// 与 `esf_config` 字段一一对应。Dart FFI 会按 C ABI 自动补齐对齐。
final class EsfConfig extends Struct {
  @Size()
  external int structSize;

  @Uint32()
  external int abiVersion;

  @Int32()
  external int preTerm;

  @Int32()
  external int keep;

  @Double()
  external double keepInterval;

  @Double()
  external double keepRetry;

  @Double()
  external double keepRetryLong;

  @Int32()
  external int keepRetryTries;

  @Int32()
  external int keepReauthAfter;

  @Double()
  external double keepRenewInterval;
}

/// v1.4.0 起：`esf_set_owned_log_cb` 的结构化日志回调。record 与 module/text/
/// timestamp 是核心一次 malloc 的同一块内存，所有权转移给宿主（读完对 record
/// 调一次 `esf_free`），异步宿主（NativeCallable.listener）才能在回调返回后读取。
typedef EsfOwnedLogCbNative = Void Function(
  Pointer<Void> user,
  Pointer<EsfLogRecord> record,
);
typedef EsfOwnedLogCbDart = void Function(
  Pointer<Void> user,
  Pointer<EsfLogRecord> record,
);

typedef EsfEventCbNative = Void Function(
  Pointer<Void> user,
  Int32 event,
  Pointer<Utf8> text,
);
typedef EsfEventCbDart = void Function(
  Pointer<Void> user,
  int event,
  Pointer<Utf8> text,
);

/// v1.2.0 起：`esf_set_owned_event_cb` 的事件回调，text 的所有权转移给宿主
/// （读完用 `esf_free` 释放），异步宿主（Dart 的 NativeCallable.listener）
/// 才能在回调返回之后安全读取。
typedef EsfOwnedEventCbNative = Void Function(
  Pointer<Void> user,
  Int32 event,
  Pointer<Utf8> text,
);
typedef EsfOwnedEventCbDart = void Function(
  Pointer<Void> user,
  int event,
  Pointer<Utf8> text,
);

typedef EsfAskCbNative = Pointer<Utf8> Function(
  Pointer<Void> user,
  Pointer<Utf8> prompt,
  Int32 isPassword,
);
typedef EsfAskCbDart = Pointer<Utf8> Function(
  Pointer<Void> user,
  Pointer<Utf8> prompt,
  int isPassword,
);

typedef EsfCancelCbNative = Int32 Function(Pointer<Void> user);
typedef EsfCancelCbDart = int Function(Pointer<Void> user);

typedef EsfCreateNative = Pointer<EsfClient> Function(Int32 mode);
typedef EsfCreateDart = Pointer<EsfClient> Function(int mode);

typedef EsfDestroyNative = Void Function(Pointer<EsfClient> client);
typedef EsfDestroyDart = void Function(Pointer<EsfClient> client);

typedef EsfSetCallbacksNative = Void Function(
  Pointer<EsfClient> client,
  Pointer<EsfCallbacks> callbacks,
);
typedef EsfSetCallbacksDart = void Function(
  Pointer<EsfClient> client,
  Pointer<EsfCallbacks> callbacks,
);

typedef EsfSetOwnedEventCbNative = Void Function(
  Pointer<EsfClient> client,
  Pointer<NativeFunction<EsfOwnedEventCbNative>> cb,
  Pointer<Void> user,
);
typedef EsfSetOwnedEventCbDart = void Function(
  Pointer<EsfClient> client,
  Pointer<NativeFunction<EsfOwnedEventCbNative>> cb,
  Pointer<Void> user,
);

typedef EsfSetOwnedLogCbNative = Void Function(
  Pointer<EsfClient> client,
  Pointer<NativeFunction<EsfOwnedLogCbNative>> cb,
  Pointer<Void> user,
);
typedef EsfSetOwnedLogCbDart = void Function(
  Pointer<EsfClient> client,
  Pointer<NativeFunction<EsfOwnedLogCbNative>> cb,
  Pointer<Void> user,
);

typedef EsfModeOfNative = Int32 Function(Pointer<EsfClient> client);
typedef EsfModeOfDart = int Function(Pointer<EsfClient> client);

typedef EsfSetModeNative = Int32 Function(
  Pointer<EsfClient> client,
  Int32 mode,
);
typedef EsfSetModeDart = int Function(Pointer<EsfClient> client, int mode);

typedef EsfSetAccountNative = Int32 Function(
  Pointer<EsfClient> client,
  Pointer<Utf8> account,
  Pointer<Utf8> password,
);
typedef EsfSetAccountDart = int Function(
  Pointer<EsfClient> client,
  Pointer<Utf8> account,
  Pointer<Utf8> password,
);

typedef EsfSetServerNative = Int32 Function(
  Pointer<EsfClient> client,
  Pointer<Utf8> server,
  Int32 port,
);
typedef EsfSetServerDart = int Function(
  Pointer<EsfClient> client,
  Pointer<Utf8> server,
  int port,
);

typedef EsfSetStringNative = Int32 Function(
  Pointer<EsfClient> client,
  Pointer<Utf8> value,
);
typedef EsfSetStringDart = int Function(
  Pointer<EsfClient> client,
  Pointer<Utf8> value,
);

typedef EsfSetAllowDiscoveryNative = Void Function(
  Pointer<EsfClient> client,
  Int32 allow,
);
typedef EsfSetAllowDiscoveryDart = void Function(
  Pointer<EsfClient> client,
  int allow,
);

typedef EsfSetAndroidNetworkNative = Int32 Function(
  Pointer<EsfClient>,
  Uint64,
  Pointer<Utf8>,
  Pointer<Utf8>,
);
typedef EsfSetAndroidNetworkDart = int Function(
  Pointer<EsfClient>,
  int,
  Pointer<Utf8>,
  Pointer<Utf8>,
);

typedef EsfQueryNative = Int32 Function(
  Pointer<EsfClient> client,
  Pointer<Pointer<Utf8>> outIpv4,
  Pointer<Pointer<Utf8>> outMac,
);
typedef EsfQueryDart = int Function(
  Pointer<EsfClient> client,
  Pointer<Pointer<Utf8>> outIpv4,
  Pointer<Pointer<Utf8>> outMac,
);

typedef EsfVersionInfoGetNative = Int32 Function(Pointer<EsfVersionInfo> out);
typedef EsfVersionInfoGetDart = int Function(Pointer<EsfVersionInfo> out);

typedef EsfInitOptionsInitNative = Void Function(
  Pointer<EsfInitOptions> options,
);
typedef EsfInitOptionsInitDart = void Function(Pointer<EsfInitOptions> options);

typedef EsfInitNative = Int32 Function(Pointer<EsfInitOptions> options);
typedef EsfInitDart = int Function(Pointer<EsfInitOptions> options);

typedef EsfConfigInitNative = Void Function(Pointer<EsfConfig> config);
typedef EsfConfigInitDart = void Function(Pointer<EsfConfig> config);

typedef EsfConfigGetNative = Int32 Function(
  Pointer<EsfClient> client,
  Pointer<EsfConfig> out,
);
typedef EsfConfigGetDart = int Function(
  Pointer<EsfClient> client,
  Pointer<EsfConfig> out,
);

typedef EsfConfigApplyNative = Int32 Function(
  Pointer<EsfClient> client,
  Pointer<EsfConfig> config,
);
typedef EsfConfigApplyDart = int Function(
  Pointer<EsfClient> client,
  Pointer<EsfConfig> config,
);

typedef EsfLoginExNative = Int32 Function(
  Pointer<EsfClient> client,
  Pointer<Pointer<Utf8>> outErrorCode,
  Pointer<Pointer<Utf8>> outErrorMessage,
);
typedef EsfLoginExDart = int Function(
  Pointer<EsfClient> client,
  Pointer<Pointer<Utf8>> outErrorCode,
  Pointer<Pointer<Utf8>> outErrorMessage,
);

typedef EsfKeepStartExNative = Int32 Function(Pointer<EsfClient> client);
typedef EsfKeepStartExDart = int Function(Pointer<EsfClient> client);

typedef EsfKeepStopNative = Int32 Function(Pointer<EsfClient> client);
typedef EsfKeepResumeExNative = Int32 Function(Pointer<EsfClient>, Int32);
typedef EsfKeepResumeExDart = int Function(Pointer<EsfClient>, int);
typedef EsfKeepStopDart = int Function(Pointer<EsfClient> client);

typedef EsfKeepRunningNative = Int32 Function(Pointer<EsfClient> client);
typedef EsfKeepRunningDart = int Function(Pointer<EsfClient> client);

typedef EsfErrorTextNative = Pointer<Utf8> Function(Pointer<Utf8> errorCode);
typedef EsfErrorTextDart = Pointer<Utf8> Function(Pointer<Utf8> errorCode);

typedef EsfFreeNative = Void Function(Pointer<Utf8> text);
typedef EsfFreeDart = void Function(Pointer<Utf8> text);

typedef EsfVersionNative = Pointer<Utf8> Function();
typedef EsfVersionDart = Pointer<Utf8> Function();

typedef EsfListAdaptersNative = Int32 Function(Pointer<Pointer<Utf8>> outText);
typedef EsfListAdaptersDart = int Function(Pointer<Pointer<Utf8>> outText);
