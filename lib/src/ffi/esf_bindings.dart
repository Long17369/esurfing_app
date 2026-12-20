import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'esf_models.dart';
import 'esf_types.dart';
import 'native_text.dart';

/// 原生库加载与所有 `esf_*` 符号的绑定。
///
/// 加载顺序：
/// - Windows：exe 同目录的 `esurfing.dll`（Windows 会先搜应用目录）；
/// - Android：`libesurfing.so`（jniLibs 里的那一个）；
/// - macOS / iOS：本期不产出，保留分支给后续 Apple 分支；
/// - 其它（开发机单测）：`ESURFING_LIB` 或 `esurfing_c` 的构建产物。
class EsfBindings {
  EsfBindings._(this._lib);

  EsfBindings.fromLibrary(DynamicLibrary library) : _lib = library;

  final DynamicLibrary _lib;

  static EsfBindings? _instance;

  static EsfBindings get instance {
    final existing = _instance;
    if (existing != null) return existing;
    final created = EsfBindings._(loadLibrary());
    // 库首次加载后立即按头文件 ABI 初始化一次；后续复用缓存结果。
    created._ensureCoreInitialized();
    _instance = created;
    return created;
  }

  static DynamicLibrary loadLibrary() {
    final override = Platform.environment['ESURFING_LIB'];
    if (override != null && override.isNotEmpty) {
      return DynamicLibrary.open(override);
    }

    if (Platform.isWindows) {
      return DynamicLibrary.open('esurfing.dll');
    }
    if (Platform.isAndroid) {
      return DynamicLibrary.open('libesurfing.so');
    }
    if (Platform.isMacOS) {
      return _openBundledAppleLibrary('libesurfing.dylib');
    }
    if (Platform.isIOS) {
      // Apple 分支：静态链接后从进程里查找。本期不验证。
      return DynamicLibrary.process();
    }

    // Linux / 测试环境：优先用工作区里现成的构建产物。
    for (final candidate in const [
      'libesurfing.so',
      'libesurfing.so.1',
      'esurfing_c/build-linux/lib/libesurfing.so.1.0.1',
      'esurfing_c/build/lib/libesurfing.so',
    ]) {
      try {
        return DynamicLibrary.open(candidate);
      } on ArgumentError {
        continue;
      }
    }
    throw StateError('找不到原生库：请设置 ESURFING_LIB 或先构建 esurfing_c');
  }

  static DynamicLibrary _openBundledAppleLibrary(String name) {
    final exe = File(Platform.resolvedExecutable);
    final candidates = [
      exe.parent.uri.resolve('../Frameworks/$name').toFilePath(),
      exe.parent.uri.resolve('Frameworks/$name').toFilePath(),
      exe.parent.uri.resolve(name).toFilePath(),
    ];
    for (final path in candidates) {
      if (File(path).existsSync()) {
        return DynamicLibrary.open(path);
      }
    }
    return DynamicLibrary.open(name);
  }

  String? get sessionCompatibilityError {
    _ensureCoreInitialized();
    return _compatibilityError;
  }

  void requireSessionCompatibility() {
    final error = sessionCompatibilityError;
    if (error != null) throw StateError(error);
  }

  String get version {
    _ensureCoreInitialized();
    return _coreVersion?.text ?? _legacyVersionText ?? '';
  }

  EsfVersion? get versionInfo {
    _ensureCoreInitialized();
    return _coreVersion;
  }

  String? get initializationError {
    _ensureCoreInitialized();
    return _compatibilityError;
  }

  static const List<String> _requiredSymbols = [
    'esf_version_info_get',
    'esf_init_options_init',
    'esf_init',
    'esf_config_init',
    'esf_config_get',
    'esf_config_apply',
    'esf_login_ex',
    'esf_logout_ex',
    'esf_keep_start_ex',
    'esf_keep_resume_ex',
  ];

  bool _coreInitialized = false;
  String? _legacyVersionText;
  EsfVersion? _coreVersion;
  String? _missingSymbol;
  int? _infoAbiVersion;
  bool _infoStructSizeOk = true;
  int? _initStatus;
  String? _compatibilityError;

  void _ensureCoreInitialized() {
    if (_coreInitialized) return;
    _coreInitialized = true;

    _legacyVersionText = _readLegacyVersion();
    _coreVersion = _legacyVersionText == null
        ? null
        : EsfVersion.tryParse(_legacyVersionText!);
    _missingSymbol = _requiredSymbols
        .where((symbol) => !_lib.providesSymbol(symbol))
        .firstOrNull;
    if (_missingSymbol != null) {
      _compatibilityError = compatibilityError(
        version: _coreVersion,
        ownedEvents: setOwnedEventCb != null,
        missingSymbol: _missingSymbol,
      );
      return;
    }

    final info = calloc<EsfVersionInfo>();
    try {
      final rc = _esfVersionInfoGet(info);
      if (rc != EsfStatus.ok) {
        _compatibilityError = compatibilityError(
          version: _coreVersion,
          ownedEvents: setOwnedEventCb != null,
          versionInfoStatus: rc,
        );
        return;
      }
      _infoAbiVersion = info.ref.abiVersion;
      _infoStructSizeOk = info.ref.structSize == sizeOf<EsfVersionInfo>();
      _coreVersion = EsfVersion(
        major: info.ref.major,
        minor: info.ref.minor,
        patch: info.ref.patch,
        build: info.ref.build,
      );
    } finally {
      calloc.free(info);
    }

    final options = calloc<EsfInitOptions>();
    try {
      options.ref.structSize = sizeOf<EsfInitOptions>();
      options.ref.abiVersion = EsfAbi.abiVersion;
      options.ref.requiredVersionMajor = EsfAbi.versionMajor;
      options.ref.requiredVersionMinor = EsfAbi.versionMinor;
      options.ref.requiredVersionPatch = EsfAbi.versionPatch;
      options.ref.requiredVersionBuild = EsfAbi.versionBuild;
      _initStatus = _esfInit(options);
    } finally {
      calloc.free(options);
    }

    _compatibilityError = compatibilityError(
      version: _coreVersion,
      ownedEvents: setOwnedEventCb != null,
      abiVersion: _infoAbiVersion,
      structSizeOk: _infoStructSizeOk,
      initStatus: _initStatus,
    );
  }

  String? _readLegacyVersion() {
    if (!_lib.providesSymbol('esf_version')) return null;
    try {
      return decodeNativeUtf8(_esfVersion());
    } on ArgumentError {
      return null;
    }
  }

  static String? compatibilityError({
    required EsfVersion? version,
    required bool ownedEvents,
    String? missingSymbol,
    int? abiVersion,
    bool structSizeOk = true,
    int? versionInfoStatus,
    int? initStatus,
  }) {
    const required = EsfVersion(
      major: EsfAbi.versionMajor,
      minor: EsfAbi.versionMinor,
      patch: EsfAbi.versionPatch,
      build: EsfAbi.versionBuild,
    );
    if (missingSymbol != null) {
      final current = version == null ? '' : '（当前版本 ${version.text}）';
      return '原生后端缺少接口 $missingSymbol$current，'
          '请升级至 esurfing_c ${required.text} 或更高版本并重新构建应用。';
    }
    if (versionInfoStatus != null) {
      return '原生后端版本信息读取失败：${EsfStatus.describe(versionInfoStatus)}'
          '（错误码 $versionInfoStatus），请升级原生库并重新构建应用。';
    }
    if (version == null) {
      return '无法读取原生后端版本信息，请升级至 esurfing_c ${required.text} '
          '或更高版本并重新构建应用。';
    }
    if (version.major != EsfAbi.versionMajor) {
      return '原生后端 ABI 版本不兼容（${version.text}），'
          '请升级原生库并重新构建应用。';
    }
    if (version.compareTo(required) < 0) {
      return '原生后端版本过低（${version.text}），需要不低于 ${required.text}，'
          '请升级原生库并重新构建应用。';
    }
    if (abiVersion != null && abiVersion != EsfAbi.abiVersion) {
      return '原生后端 ABI 版本不兼容（ABI $abiVersion，需要 ${EsfAbi.abiVersion}），'
          '请升级原生库并重新构建应用。';
    }
    if (!structSizeOk) {
      return '原生后端版本信息结构布局不兼容，请升级原生库并重新构建应用。';
    }
    if (initStatus != null && initStatus != EsfStatus.ok) {
      if (initStatus == EsfStatus.abi) {
        return '原生后端初始化失败：${EsfStatus.describe(initStatus)}'
            '（错误码 $initStatus），请升级原生库并重新构建应用。';
      }
      if (initStatus == EsfStatus.version) {
        return '原生后端初始化失败：${EsfStatus.describe(initStatus)}'
            '（当前 ${version.text}，需要 ${required.text}），'
            '请升级原生库并重新构建应用。';
      }
      return '原生后端初始化失败：${EsfStatus.describe(initStatus)}'
          '（错误码 $initStatus），请升级原生库并重新构建应用。';
    }
    if (!ownedEvents) {
      return '原生后端缺少安全事件接口 esf_set_owned_event_cb，'
          '请升级至 esurfing_c ${required.text} 或更高版本并重新构建应用。';
    }
    return null;
  }

  late final EsfCreateDart _esfCreate = _lib
      .lookupFunction<EsfCreateNative, EsfCreateDart>('esf_create');
  late final EsfDestroyDart _esfDestroy = _lib
      .lookupFunction<EsfDestroyNative, EsfDestroyDart>('esf_destroy');
  late final EsfSetCallbacksDart _esfSetCallbacks = _lib
      .lookupFunction<EsfSetCallbacksNative, EsfSetCallbacksDart>(
        'esf_set_callbacks',
      );

  /// `esf_set_owned_event_cb` 是 v1.2.0 新增的；旧库没有这个符号。
  /// 返回 null 时必须拒绝会话，不能异步读取旧回调的借用指针。
  EsfSetOwnedEventCbDart? get setOwnedEventCb {
    if (_ownedEventProbed) return _ownedEventCb;
    _ownedEventProbed = true;
    try {
      _ownedEventCb = _lib
          .lookupFunction<EsfSetOwnedEventCbNative, EsfSetOwnedEventCbDart>(
            'esf_set_owned_event_cb',
          );
    } on ArgumentError {
      _ownedEventCb = null;
    }
    return _ownedEventCb;
  }

  EsfSetOwnedEventCbDart? _ownedEventCb;
  bool _ownedEventProbed = false;

  /// `esf_set_owned_log_cb` 是 v1.4.0 新增的；旧库没有时退回 owned 事件日志。
  /// 不绑定借用版 `esf_set_log_callback`：record 只在回调期间有效，listener 读不到；
  /// 同步的 isolateGroupBound 在 Dart 3.13 会让同一原生调用里随后的 FFI 回调 abort。
  EsfSetOwnedLogCbDart? get setOwnedLogCb {
    if (_ownedLogProbed) return _ownedLogCb;
    _ownedLogProbed = true;
    try {
      _ownedLogCb = _lib
          .lookupFunction<EsfSetOwnedLogCbNative, EsfSetOwnedLogCbDart>(
            'esf_set_owned_log_cb',
          );
    } on ArgumentError {
      _ownedLogCb = null;
    }
    return _ownedLogCb;
  }

  EsfSetOwnedLogCbDart? _ownedLogCb;
  bool _ownedLogProbed = false;

  late final EsfModeOfDart _esfModeOf = _lib
      .lookupFunction<EsfModeOfNative, EsfModeOfDart>('esf_mode_of');
  late final EsfSetModeDart _esfSetMode = _lib
      .lookupFunction<EsfSetModeNative, EsfSetModeDart>('esf_set_mode');
  late final EsfSetAccountDart _esfSetAccount = _lib
      .lookupFunction<EsfSetAccountNative, EsfSetAccountDart>(
        'esf_set_account',
      );
  late final EsfSetServerDart _esfSetServer = _lib
      .lookupFunction<EsfSetServerNative, EsfSetServerDart>('esf_set_server');
  late final EsfSetStringDart _esfSetMscgip = _lib
      .lookupFunction<EsfSetStringNative, EsfSetStringDart>('esf_set_mscgip');
  late final EsfSetStringDart _esfSetClientId = _lib
      .lookupFunction<EsfSetStringNative, EsfSetStringDart>(
        'esf_set_client_id',
      );
  late final EsfSetStringDart _esfSetMac = _lib
      .lookupFunction<EsfSetStringNative, EsfSetStringDart>('esf_set_mac');
  late final EsfSetServerDart _esfSetFallbackServer = _lib
      .lookupFunction<EsfSetServerNative, EsfSetServerDart>(
        'esf_set_fallback_server',
      );
  late final EsfSetAllowDiscoveryDart _esfSetAllowDiscovery = _lib
      .lookupFunction<EsfSetAllowDiscoveryNative, EsfSetAllowDiscoveryDart>(
        'esf_set_allow_discovery',
      );
  late final EsfQueryDart _esfQuery = _lib
      .lookupFunction<EsfQueryNative, EsfQueryDart>('esf_query');
  late final EsfQueryDart _esfGetEndpoint = _lib
      .lookupFunction<EsfQueryNative, EsfQueryDart>('esf_get_endpoint');
  late final EsfSetAndroidNetworkDart _esfSetAndroidNetwork = _lib
      .lookupFunction<EsfSetAndroidNetworkNative, EsfSetAndroidNetworkDart>(
        'esf_set_android_network',
      );
  late final EsfVersionInfoGetDart _esfVersionInfoGet = _lib
      .lookupFunction<EsfVersionInfoGetNative, EsfVersionInfoGetDart>(
        'esf_version_info_get',
      );
  late final EsfInitOptionsInitDart _esfInitOptionsInit = _lib
      .lookupFunction<EsfInitOptionsInitNative, EsfInitOptionsInitDart>(
        'esf_init_options_init',
      );
  late final EsfInitDart _esfInit = _lib
      .lookupFunction<EsfInitNative, EsfInitDart>('esf_init');
  late final EsfConfigInitDart _esfConfigInit = _lib
      .lookupFunction<EsfConfigInitNative, EsfConfigInitDart>(
        'esf_config_init',
      );
  late final EsfConfigGetDart _esfConfigGet = _lib
      .lookupFunction<EsfConfigGetNative, EsfConfigGetDart>('esf_config_get');
  late final EsfConfigApplyDart _esfConfigApply = _lib
      .lookupFunction<EsfConfigApplyNative, EsfConfigApplyDart>(
        'esf_config_apply',
      );
  late final EsfLoginExDart _esfLoginEx = _lib
      .lookupFunction<EsfLoginExNative, EsfLoginExDart>('esf_login_ex');
  late final EsfLoginExDart _esfLogoutEx = _lib
      .lookupFunction<EsfLoginExNative, EsfLoginExDart>('esf_logout_ex');
  late final EsfKeepStartExDart _esfKeepStartEx = _lib
      .lookupFunction<EsfKeepStartExNative, EsfKeepStartExDart>(
        'esf_keep_start_ex',
      );
  late final EsfKeepResumeExDart _esfKeepResumeEx = _lib
      .lookupFunction<EsfKeepResumeExNative, EsfKeepResumeExDart>(
        'esf_keep_resume_ex',
      );
  late final bool supportsWifiRecovery =
      _lib.providesSymbol('esf_set_android_network') &&
      _lib.providesSymbol('esf_get_endpoint') &&
      _lib.providesSymbol('esf_keep_resume_ex');
  late final EsfKeepStopDart _esfKeepStop = _lib
      .lookupFunction<EsfKeepStopNative, EsfKeepStopDart>('esf_keep_stop');
  late final EsfKeepRunningDart _esfKeepRunning = _lib
      .lookupFunction<EsfKeepRunningNative, EsfKeepRunningDart>(
        'esf_keep_running',
      );
  late final EsfErrorTextDart _esfErrorText = _lib
      .lookupFunction<EsfErrorTextNative, EsfErrorTextDart>('esf_error_text');
  late final EsfFreeDart _esfFree = _lib
      .lookupFunction<EsfFreeNative, EsfFreeDart>('esf_free');
  late final EsfVersionDart _esfVersion = _lib
      .lookupFunction<EsfVersionNative, EsfVersionDart>('esf_version');
  late final EsfListAdaptersDart _esfListAdapters = _lib
      .lookupFunction<EsfListAdaptersNative, EsfListAdaptersDart>(
        'esf_list_adapters',
      );

  Pointer<EsfClient> create(int mode) {
    requireSessionCompatibility();
    return _esfCreate(mode);
  }

  void destroy(Pointer<EsfClient> client) => _esfDestroy(client);
  void setCallbacks(Pointer<EsfClient> client, Pointer<EsfCallbacks> cb) =>
      _esfSetCallbacks(client, cb);
  int modeOf(Pointer<EsfClient> client) => _esfModeOf(client);
  int setMode(Pointer<EsfClient> client, int mode) => _esfSetMode(client, mode);
  int setAccount(Pointer<EsfClient> client, String account, String password) {
    final accountPtr = account.toNativeUtf8();
    final passwordPtr = password.toNativeUtf8();
    try {
      return _esfSetAccount(client, accountPtr, passwordPtr);
    } finally {
      malloc.free(accountPtr);
      malloc.free(passwordPtr);
    }
  }

  int setServer(Pointer<EsfClient> client, String? server, int port) {
    final ptr = server == null || server.isEmpty
        ? nullptr.cast<Utf8>()
        : server.toNativeUtf8();
    try {
      return _esfSetServer(client, ptr, port);
    } finally {
      if (ptr.address != 0) malloc.free(ptr);
    }
  }

  int setMscgip(Pointer<EsfClient> client, String? value) =>
      _setOptionalString(client, value, _esfSetMscgip);
  int setClientId(Pointer<EsfClient> client, String? value) =>
      _setOptionalString(client, value, _esfSetClientId);
  int setMac(Pointer<EsfClient> client, String? value) =>
      _setOptionalString(client, value, _esfSetMac);
  int setFallbackServer(Pointer<EsfClient> client, String? server, int port) {
    final ptr = server == null || server.isEmpty
        ? nullptr.cast<Utf8>()
        : server.toNativeUtf8();
    try {
      return _esfSetFallbackServer(client, ptr, port);
    } finally {
      if (ptr.address != 0) malloc.free(ptr);
    }
  }

  int _setOptionalString(
    Pointer<EsfClient> client,
    String? value,
    EsfSetStringDart fn,
  ) {
    final ptr = value == null || value.isEmpty
        ? nullptr.cast<Utf8>()
        : value.toNativeUtf8();
    try {
      return fn(client, ptr);
    } finally {
      if (ptr.address != 0) malloc.free(ptr);
    }
  }

  void setAllowDiscovery(Pointer<EsfClient> client, bool allow) =>
      _esfSetAllowDiscovery(client, allow ? 1 : 0);

  int setAndroidNetwork(
    Pointer<EsfClient> client,
    int handle,
    String ipv4,
    String gateway,
  ) {
    final address = ipv4.toNativeUtf8();
    final router = gateway.toNativeUtf8();
    try {
      return _esfSetAndroidNetwork(client, handle, address, router);
    } finally {
      malloc.free(address);
      malloc.free(router);
    }
  }

  int getEndpoint(
    Pointer<EsfClient> client,
    Pointer<Pointer<Utf8>> ip,
    Pointer<Pointer<Utf8>> mac,
  ) => _esfGetEndpoint(client, ip, mac);

  void initOptionsInit(Pointer<EsfInitOptions> options) =>
      _esfInitOptionsInit(options);

  int initCore(Pointer<EsfInitOptions> options) => _esfInit(options);

  void configInit(Pointer<EsfConfig> config) => _esfConfigInit(config);
  int configGet(Pointer<EsfClient> client, Pointer<EsfConfig> out) =>
      _esfConfigGet(client, out);
  int configApply(Pointer<EsfClient> client, Pointer<EsfConfig> config) =>
      _esfConfigApply(client, config);

  int keepResumeEx(Pointer<EsfClient> client, bool linkChanged) =>
      _esfKeepResumeEx(client, linkChanged ? 1 : 0);

  int loginEx(
    Pointer<EsfClient> client,
    Pointer<Pointer<Utf8>> outCode,
    Pointer<Pointer<Utf8>> outMessage,
  ) => _esfLoginEx(client, outCode, outMessage);
  int logoutEx(
    Pointer<EsfClient> client,
    Pointer<Pointer<Utf8>> outCode,
    Pointer<Pointer<Utf8>> outMessage,
  ) => _esfLogoutEx(client, outCode, outMessage);
  int keepStartEx(Pointer<EsfClient> client) => _esfKeepStartEx(client);
  int keepStop(Pointer<EsfClient> client) => _esfKeepStop(client);
  bool keepRunning(Pointer<EsfClient> client) => _esfKeepRunning(client) != 0;
  int query(
    Pointer<EsfClient> client,
    Pointer<Pointer<Utf8>> outIpv4,
    Pointer<Pointer<Utf8>> outMac,
  ) => _esfQuery(client, outIpv4, outMac);
  int listAdapters(Pointer<Pointer<Utf8>> outText) => _esfListAdapters(outText);

  String errorText(String? code) {
    final input = code == null || code.isEmpty
        ? nullptr.cast<Utf8>()
        : code.toNativeUtf8();
    final ptr = _esfErrorText(input);
    try {
      return decodeNativeUtf8(ptr);
    } finally {
      if (ptr != nullptr) _esfFree(ptr);
      if (input.address != 0) malloc.free(input);
    }
  }

  String takeString(Pointer<Pointer<Utf8>> out) {
    final ptr = out.value;
    if (ptr == nullptr) return '';
    try {
      return decodeNativeUtf8(ptr);
    } finally {
      _esfFree(ptr);
      out.value = nullptr;
    }
  }

  void free(Pointer<Utf8> ptr) {
    if (ptr != nullptr) _esfFree(ptr);
  }
}
