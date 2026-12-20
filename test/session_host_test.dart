import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:esurfing_app/src/ffi/esf_bindings.dart';
import 'package:esurfing_app/src/ffi/esf_models.dart';
import 'package:esurfing_app/src/ffi/esf_session_host.dart';
import 'package:esurfing_app/src/ffi/esf_types.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeBindings extends EsfBindings {
  FakeBindings({
    this.owned = true,
    this.nativeVersion = '1.3.0+1',
    bool supportsWifiRecovery = false,
    this.missingSymbol,
    this.initStatus = EsfStatus.ok,
    this.structuredLogs = false,
  }) : _wifiRecovery = supportsWifiRecovery,
       super.fromLibrary(DynamicLibrary.process());

  final bool owned;
  final String nativeVersion;
  final bool _wifiRecovery;
  final String? missingSymbol;
  final int initStatus;
  final bool structuredLogs;
  @override
  bool get supportsWifiRecovery => _wifiRecovery;
  EsfOwnedLogCbDart? logCallback;
  int emittedLogs = 0;

  @override
  EsfSetOwnedLogCbDart? get setOwnedLogCb => structuredLogs
      ? (client, callback, user) {
          logCallback = callback.asFunction<EsfOwnedLogCbDart>();
        }
      : null;

  /// 模拟核心：record 与 module/text/timestamp 一次 malloc 成同一块内存，
  /// 所有权交给宿主，宿主读完只 free(record) 一次。
  void emitLog(
    int level,
    String module,
    String text, {
    int event = EsfEventKind.log,
  }) {
    final callback = logCallback;
    if (callback == null) return;
    final header = sizeOf<EsfLogRecord>();
    final parts = [
      for (final part in [module, text, '2026-12-18 18:00:00'])
        [...utf8.encode(part), 0],
    ];
    final size = parts.fold(header, (sum, part) => sum + part.length);
    final block = malloc<Uint8>(size);
    final bytes = block.asTypedList(size);
    final fields = <Pointer<Utf8>>[];
    var offset = header;
    for (final part in parts) {
      bytes.setRange(offset, offset + part.length, part);
      fields.add(Pointer<Utf8>.fromAddress(block.address + offset));
      offset += part.length;
    }
    final record = block.cast<EsfLogRecord>();
    record.ref
      ..structSize = header
      ..abiVersion = EsfAbi.abiVersion
      ..level = level
      ..module = fields[0]
      ..text = fields[1]
      ..timestamp = fields[2]
      ..event = event;
    emittedLogs++;
    callback(nullptr, record);
  }

  final List<String> networkOperations = [];
  final List<Map<String, Object?>> appliedConfigs = [];
  Map<String, Object?>? _config;
  int created = 0;
  int destroyed = 0;
  int loggedIn = 0;
  int freed = 0;
  int loginStatus = EsfStatus.ok;
  int configGetStatus = EsfStatus.ok;
  int configApplyStatus = EsfStatus.ok;
  bool failSetup = false;
  bool failLogout = false;
  bool borrowedInstalled = false;
  EsfOwnedEventCbDart? event;

  @override
  String get version => nativeVersion;

  @override
  String? get sessionCompatibilityError => EsfBindings.compatibilityError(
    version: EsfVersion.tryParse(nativeVersion),
    ownedEvents: owned,
    missingSymbol: missingSymbol,
    initStatus: initStatus,
  );

  @override
  EsfSetOwnedEventCbDart? get setOwnedEventCb => owned
      ? (client, callback, user) {
          event = callback.asFunction<EsfOwnedEventCbDart>();
        }
      : null;

  @override
  Pointer<EsfClient> create(int mode) {
    created++;
    return Pointer.fromAddress(1);
  }

  @override
  void destroy(Pointer<EsfClient> client) {
    // 模拟 destroy 同步停止生产者前产生的最后一条 owned 事件/日志。
    event?.call(nullptr, EsfEventKind.status, 'stopped'.toNativeUtf8());
    emitLog(EsfLogLevel.info, 'status', 'stopped', event: EsfEventKind.status);
    destroyed++;
  }

  @override
  void setCallbacks(
    Pointer<EsfClient> client,
    Pointer<EsfCallbacks> callbacks,
  ) {
    borrowedInstalled = callbacks.ref.onEvent != nullptr;
  }

  @override
  int setAccount(Pointer<EsfClient> client, String account, String password) =>
      EsfStatus.ok;

  @override
  int setClientId(Pointer<EsfClient> client, String? value) =>
      failSetup ? -1 : EsfStatus.ok;

  static Map<String, Object?> _readConfig(Pointer<EsfConfig> config) => {
    'structSize': config.ref.structSize,
    'abiVersion': config.ref.abiVersion,
    'preTerm': config.ref.preTerm,
    'keep': config.ref.keep,
    'keepInterval': config.ref.keepInterval,
    'keepRetry': config.ref.keepRetry,
    'keepRetryLong': config.ref.keepRetryLong,
    'keepRetryTries': config.ref.keepRetryTries,
    'keepReauthAfter': config.ref.keepReauthAfter,
    'keepRenewInterval': config.ref.keepRenewInterval,
  };

  static void _writeConfig(Pointer<EsfConfig> config, Map<String, Object?> v) {
    config.ref.structSize = v['structSize']! as int;
    config.ref.abiVersion = v['abiVersion']! as int;
    config.ref.preTerm = v['preTerm']! as int;
    config.ref.keep = v['keep']! as int;
    config.ref.keepInterval = v['keepInterval']! as double;
    config.ref.keepRetry = v['keepRetry']! as double;
    config.ref.keepRetryLong = v['keepRetryLong']! as double;
    config.ref.keepRetryTries = v['keepRetryTries']! as int;
    config.ref.keepReauthAfter = v['keepReauthAfter']! as int;
    config.ref.keepRenewInterval = v['keepRenewInterval']! as double;
  }

  @override
  void configInit(Pointer<EsfConfig> config) {
    _writeConfig(config, {
      'structSize': sizeOf<EsfConfig>(),
      'abiVersion': EsfAbi.abiVersion,
      'preTerm': 1,
      'keep': -1,
      'keepInterval': 0.0,
      'keepRetry': 0.0,
      'keepRetryLong': 0.0,
      'keepRetryTries': 0,
      'keepReauthAfter': -1,
      'keepRenewInterval': 43200.0,
    });
  }

  @override
  int configGet(Pointer<EsfClient> client, Pointer<EsfConfig> out) {
    if (configGetStatus != EsfStatus.ok) return configGetStatus;
    final config = _config;
    if (config == null) {
      configInit(out);
    } else {
      _writeConfig(out, config);
    }
    return EsfStatus.ok;
  }

  @override
  int configApply(Pointer<EsfClient> client, Pointer<EsfConfig> config) {
    if (configApplyStatus != EsfStatus.ok) return configApplyStatus;
    final snapshot = _readConfig(config);
    _config = snapshot;
    appliedConfigs.add(snapshot);
    return EsfStatus.ok;
  }

  @override
  int loginEx(
    Pointer<EsfClient> client,
    Pointer<Pointer<Utf8>> code,
    Pointer<Pointer<Utf8>> message,
  ) {
    loggedIn++;
    event?.call(nullptr, EsfEventKind.status, 'login'.toNativeUtf8());
    emitLog(EsfLogLevel.info, 'status', 'login', event: EsfEventKind.status);
    return loginStatus;
  }

  @override
  int logoutEx(
    Pointer<EsfClient> client,
    Pointer<Pointer<Utf8>> code,
    Pointer<Pointer<Utf8>> message,
  ) {
    if (failLogout) throw StateError('模拟注销失败');
    return EsfStatus.ok;
  }

  @override
  int query(
    Pointer<EsfClient> client,
    Pointer<Pointer<Utf8>> ip,
    Pointer<Pointer<Utf8>> mac,
  ) => EsfStatus.ok;

  @override
  int keepStop(Pointer<EsfClient> client) {
    networkOperations.add('stop');
    return EsfStatus.ok;
  }

  @override
  int keepStartEx(Pointer<EsfClient> client) {
    networkOperations.add('start');
    return EsfStatus.ok;
  }

  @override
  int keepResumeEx(Pointer<EsfClient> client, bool linkChanged) {
    networkOperations.add(linkChanged ? 'reauth' : 'verify');
    return EsfStatus.ok;
  }

  @override
  int setAndroidNetwork(
    Pointer<EsfClient> client,
    int handle,
    String ipv4,
    String gateway,
  ) {
    networkOperations.add('bind $handle');
    return EsfStatus.ok;
  }

  @override
  int getEndpoint(
    Pointer<EsfClient> client,
    Pointer<Pointer<Utf8>> ip,
    Pointer<Pointer<Utf8>> mac,
  ) => EsfStatus.ok;

  @override
  String errorText(String? code) => '认证失败';

  @override
  void free(Pointer<Utf8> text) {
    if (text == nullptr) return;
    freed++;
    malloc.free(text);
  }
}

class HostHarness {
  HostHarness(this.bindings);

  final FakeBindings bindings;
  final ReceivePort receive = ReceivePort();
  late final StreamIterator<dynamic> messages = StreamIterator(receive);
  late SendPort port;
  final List<Map> received = [];
  int nextId = 0;

  Future<void> start() async {
    SessionHost(receive.sendPort, bindings: bindings).start();
    await messages.moveNext();
    port = messages.current as SendPort;
  }

  Future<Map> command(String type, [Map<String, Object?>? payload]) async {
    final id = ++nextId;
    port.send({'id': id, 'type': type, 'payload': payload ?? {}});
    while (await messages.moveNext()) {
      final message = messages.current as Map;
      received.add(message);
      if (message['type'] == 'reply' && message['id'] == id) return message;
    }
    throw StateError('Missing reply');
  }

  Future<Map> close() async {
    final reply = await command('dispose');
    await messages.cancel();
    receive.close();
    return reply;
  }
}

const params = SessionParams(
  account: 'offline-test',
  password: 'not-a-real-password',
  clientId: 'test-client',
);

void main() {
  test('Wi-Fi 失联暂停并立即恢复保活，过期更新和手动退出后不复活', () async {
    final bindings = FakeBindings(supportsWifiRecovery: true);
    final host = HostHarness(bindings);
    await host.start();
    const original = SessionWifiRoute(1, '192.0.2.20', '192.0.2.1');
    const restored = SessionWifiRoute(2, '192.0.2.20', '192.0.2.1');
    const changed = SessionWifiRoute(3, '192.0.2.21', '192.0.2.1');
    Future<Map> wifi(SessionWifiRoute? route, {int id = 7}) =>
        host.command('updateWifi', {'sessionId': id, 'route': route?.toMap()});

    expect(
      (await host.command('connect', {
        ...params.toMap(),
        'wifiSessionId': 7,
        'wifiRoute': original.toMap(),
      }))['ok'],
      isTrue,
    );
    await host.command('startKeep');
    await wifi(null);
    final waiting = host.received.lastWhere((m) => m['type'] == 'state');
    expect((waiting['state'] as Map)['phase'], 'wifiWaiting');
    await wifi(null);
    await wifi(changed, id: 6);
    await wifi(restored);
    await wifi(restored);
    await wifi(changed);
    expect(bindings.networkOperations, [
      'bind 1',
      'start',
      'stop',
      'stop',
      'bind 2',
      'verify',
      'stop',
      'bind 3',
      'reauth',
    ]);
    expect(bindings.loggedIn, 1);

    await wifi(null);
    await host.command('disconnect');
    bindings.networkOperations.clear();
    await wifi(restored);
    expect(bindings.networkOperations, isEmpty);
    expect(bindings.loggedIn, 1);
    await host.close();
  });

  test('旧库或不同 ABI 在创建客户端和认证前拒绝，并报告升级错误', () async {
    for (final bindings in [
      FakeBindings(owned: false),
      FakeBindings(nativeVersion: '2.0.0'),
      FakeBindings(missingSymbol: 'esf_init'),
    ]) {
      final host = HostHarness(bindings);
      await host.start();
      final version = await host.command('version');
      expect((version['data'] as Map)['compatibilityError'], contains('升级'));
      final reply = await host.command('connect', params.toMap());
      expect(reply['ok'], false);
      expect(reply['error'], contains('升级'));
      expect(bindings.created, 0);
      expect(bindings.loggedIn, 0);
      expect(bindings.borrowedInstalled, false);
      final state = host.received.lastWhere((m) => m['type'] == 'state');
      expect((state['state'] as Map)['phase'], 'error');
      await host.close();
    }
  });

  test('支持 owned 的库正常登录，dispose 排空并释放包含停止期间的事件', () async {
    final bindings = FakeBindings();
    final host = HostHarness(bindings);
    await host.start();
    final reply = await host.command('connect', params.toMap());
    expect((reply['data'] as Map)['ok'], true);
    expect(bindings.borrowedInstalled, false);
    expect(bindings.logCallback, isNull);
    await host.close();
    expect(bindings.loggedIn, 1);
    expect(bindings.destroyed, 1);
    expect(bindings.freed, 2);
  });

  test('设置异常和认证失败都销毁客户端，不停留在 connecting', () async {
    for (final bindings in [
      FakeBindings()..failSetup = true,
      FakeBindings()..loginStatus = -1,
    ]) {
      final host = HostHarness(bindings);
      await host.start();
      await host.command('connect', params.toMap());
      expect(bindings.destroyed, 1);
      final state = host.received.lastWhere((m) => m['type'] == 'state');
      expect((state['state'] as Map)['phase'], 'error');
      await host.close();
      expect(bindings.destroyed, 1);
    }
  });

  test('注销异常仍停止生产者并排空 dispose 事件', () async {
    final bindings = FakeBindings()..failLogout = true;
    final host = HostHarness(bindings);
    await host.start();
    await host.command('connect', params.toMap());
    final reply = await host.close();
    expect(reply['ok'], false);
    expect(bindings.destroyed, 1);
    expect(bindings.freed, 2);
  });
  test('esf_init 失败在创建客户端和认证前阻断并报告原因', () async {
    for (final bindings in [
      FakeBindings(initStatus: EsfStatus.version),
      FakeBindings(initStatus: EsfStatus.abi),
    ]) {
      final host = HostHarness(bindings);
      await host.start();
      final version = await host.command('version');
      expect((version['data'] as Map)['compatibilityError'], contains('初始化失败'));
      final reply = await host.command('connect', params.toMap());
      expect(reply['ok'], false);
      expect(reply['error'], contains('原生后端初始化失败'));
      expect(bindings.created, 0);
      expect(bindings.loggedIn, 0);
      expect(bindings.borrowedInstalled, false);
      await host.close();
    }
  });

  test('owned 结构化日志经 listener 转发级别/模块/文本，逐条释放并在 dispose 排空', () async {
    final bindings = FakeBindings(structuredLogs: true);
    final host = HostHarness(bindings);
    await host.start();
    final version = await host.command('version');
    expect((version['data'] as Map)['structuredLogs'], true);
    final connect = await host.command('connect', params.toMap());
    expect(connect['ok'], true, reason: '${connect['error']}');
    expect(bindings.logCallback, isNotNull);
    // 结构化模式只装 owned 日志一个 listener，不再重复投递 owned 事件。
    expect(bindings.event, isNull);
    bindings.emitLog(EsfLogLevel.warn, 'keep', '续期失败 Error-Code=14');
    await host.command('startKeep');
    List<Map> logs() =>
        host.received.where((m) => m['type'] == 'log').cast<Map>().toList();
    expect(logs().map((m) => m['text']).toList(), [
      'login',
      '续期失败 Error-Code=14',
    ]);
    final renew = logs().last;
    expect(renew['level'], EsfLogLevel.warn);
    expect(renew['module'], 'keep');
    expect(renew['timestamp'], '2026-12-18 18:00:00');
    expect(renew['event'], EsfEventKind.log);
    await host.close();
    expect(logs().last['text'], 'stopped');
    expect(host.received.where((m) => m['type'] == 'event'), isEmpty);
    expect(bindings.emittedLogs, 3);
    expect(bindings.freed, bindings.emittedLogs);
  });

  test('esf_config 映射宿主设置并保留核心默认续期', () async {
    final bindings = FakeBindings();
    final host = HostHarness(bindings);
    await host.start();
    await host.command('connect', {
      ...params.toMap(),
      'preTerm': false,
      'keepInterval': 30.0,
    });
    var config = bindings.appliedConfigs.last;
    expect(config['structSize'], sizeOf<EsfConfig>());
    expect(config['abiVersion'], EsfAbi.abiVersion);
    expect(config['preTerm'], 0);
    expect(config['keep'], -1);
    expect(config['keepInterval'], 30.0);
    expect(config['keepRetry'], 0.0);
    expect(config['keepRetryLong'], 0.0);
    expect(config['keepRetryTries'], 0);
    expect(config['keepReauthAfter'], -1);
    expect(config['keepRenewInterval'], 43200.0);

    await host.command('startKeep');
    config = bindings.appliedConfigs.last;
    expect(config['preTerm'], 0);
    expect(config['keep'], 0);
    expect(config['keepInterval'], 30.0);
    expect(config['keepRenewInterval'], 43200.0);

    await host.command('disconnect');
    config = bindings.appliedConfigs.last;
    expect(config['preTerm'], 0);
    expect(config['keep'], -1);
    expect(config['keepInterval'], 30.0);
    await host.close();
  });

  test('配置读取或应用失败阻止登录并销毁客户端', () async {
    for (final bindings in [
      FakeBindings()..configGetStatus = EsfStatus.abi,
      FakeBindings()..configApplyStatus = EsfStatus.invalidArg,
    ]) {
      final host = HostHarness(bindings);
      await host.start();
      final reply = await host.command('connect', params.toMap());
      expect(reply['ok'], false);
      expect(bindings.loggedIn, 0);
      expect(bindings.destroyed, 1);
      final state = host.received.lastWhere((m) => m['type'] == 'state');
      expect((state['state'] as Map)['phase'], 'error');
      await host.close();
    }
  });
}
