import 'dart:async';
import 'dart:io';

import 'package:esurfing_app/src/data/config_repository.dart';
import 'package:esurfing_app/src/data/credential_store.dart';
import 'package:esurfing_app/src/data/log_repository.dart';
import 'package:esurfing_app/src/ffi/esf_models.dart';
import 'package:esurfing_app/src/ffi/esf_types.dart';
import 'package:esurfing_app/src/platform/wifi_shell.dart';
import 'package:esurfing_app/src/state/app_controller.dart';
import 'package:esurfing_app/src/state/host_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class MemoryLogs extends LogRepository {
  @override
  Future<void> init() async {}
}

class FakeHost extends HostClient {
  FakeHost({this.compatibilityError, this.structuredLogs = false});
  final String? compatibilityError;
  final bool structuredLogs;
  int connects = 0;
  Map<String, Object?> lastConnect = {};
  int keepStarts = 0;
  bool reportOnline = false;
  Map<String, Object?> connectResult = {};
  Map<String, Object?> disconnectResult = {'ok': true};
  Future<Map<String, Object?>> Function()? onDisconnect;
  final sessionStates = StreamController<SessionSnapshot>.broadcast(sync: true);
  final sessionLogs = StreamController<SessionLog>.broadcast(sync: true);
  final sessionEvents = StreamController<SessionEvent>.broadcast(sync: true);

  @override
  Stream<SessionSnapshot> get states => sessionStates.stream;

  @override
  Stream<SessionLog> get logs => sessionLogs.stream;

  @override
  Stream<SessionEvent> get events => sessionEvents.stream;

  @override
  Future<void> start() async {}

  @override
  Future<Map<String, Object?>> send(
    String type, [
    Map<String, Object?> payload = const {},
  ]) async {
    if (type == 'version') {
      return {
        'version': '1.3.0+1',
        'wifiRecovery': true,
        'structuredLogs': structuredLogs,
        'compatibilityError': compatibilityError,
      };
    }
    if (type == 'connect') {
      connects++;
      lastConnect = payload;
      if (reportOnline) {
        sessionStates.add(const SessionSnapshot(phase: SessionPhase.online));
      }
      return connectResult;
    }
    if (type == 'startKeep') keepStarts++;
    if (type == 'disconnect') {
      final result = onDisconnect == null
          ? disconnectResult
          : await onDisconnect!();
      sessionStates.add(const SessionSnapshot());
      return result;
    }
    return {};
  }

  @override
  Future<void> dispose() async {
    await sessionStates.close();
    await sessionLogs.close();
    await sessionEvents.close();
    await super.dispose();
  }
}

class FakeCredentials extends CredentialStore {
  int reads = 0;
  final deleted = <String>[];
  Future<String?> Function()? onRead;

  @override
  Future<String?> read(String account) async {
    reads++;
    return onRead == null ? 'offline-only' : await onRead!();
  }

  @override
  Future<void> delete(String account) async => deleted.add(account);

  @override
  Future<void> write(String account, String password) async {}
}

class DelayedShutdownHost extends FakeHost {
  final stopped = Completer<void>();
  int disposals = 0;

  @override
  Future<void> dispose() async {
    disposals++;
    await stopped.future;
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late ConfigRepository repository;

  setUp(() async {
    directory = Directory(
      '.dart_tool/controller-session-${DateTime.now().microsecondsSinceEpoch}',
    );
    repository = await ConfigRepository.open(directory: directory);
    await repository.save(
      const AppConfig(
        clientId: 'test-client',
        activeAccountId: 'a',
        accounts: [
          AccountProfile(id: 'a', account: 'offline-only', autoConnect: true),
        ],
      ),
    );
  });

  tearDown(() async {
    await directory.delete(recursive: true);
  });

  group('Android 手动登录的 Wi-Fi 路由', () {
    const connected = WifiStatus(
      supported: true,
      enabled: true,
      ssid: 'Campus',
      permissionGranted: true,
    );
    WifiNetworkSnapshot route(int handle, {bool ready = true}) =>
        WifiNetworkSnapshot(
          supported: true,
          permissionGranted: true,
          networks: [
            WifiNetwork(
              handle: handle,
              ssid: 'Campus',
              interfaceName: 'wlan0',
              ipv4Addresses: const [
                WifiLinkAddress(address: '10.0.0.5', prefixLength: 24),
              ],
              ready: ready,
            ),
          ],
        );
    late FakeHost host;
    late StreamController<WifiNetworkSnapshot> updates;
    late Future<WifiNetworkSnapshot> Function() readSnapshot;
    late AppController controller;

    setUp(() async {
      await repository.save(
        const AppConfig(
          clientId: 'test-client',
          activeAccountId: 'a',
          accounts: [
            AccountProfile(
              id: 'a',
              account: 'offline-only',
              wifiSsid: 'Campus',
              keepEnabled: false,
            ),
            AccountProfile(
              id: 'b',
              account: 'other-offline',
              wifiSsid: 'Campus',
            ),
          ],
        ),
      );
      host = FakeHost()
        ..connectResult = {'ok': true}
        ..reportOnline = true;
      updates = StreamController<WifiNetworkSnapshot>(sync: true);
      controller = AppController(
        configRepository: repository,
        credentials: FakeCredentials(),
        logs: MemoryLogs(),
        host: host,
        wifiEvents: updates.stream,
        readWifiNetworks: () => readSnapshot(),
        readWifiStatus: () async => connected,
      );
      await controller.initialize();
    });

    tearDown(() async {
      await controller.shutdown();
      controller.dispose();
      await updates.close();
    });

    test('点击时从快照拿到就绪路由，不等待首个 Dart 事件', () async {
      readSnapshot = () async => route(17);
      await controller.loginWithWifi();
      expect(host.connects, 1);
      expect(SessionParams.fromMap(host.lastConnect).wifiRoute?.handle, 17);
      expect(controller.waitingForWifi, isFalse);
    });

    test('较旧的无路由快照不能覆盖已就绪的事件，重复点击只认证一次', () async {
      final requested = Completer<void>();
      final stale = Completer<WifiNetworkSnapshot>();
      readSnapshot = () {
        requested.complete();
        return stale.future;
      };
      final login = controller.loginWithWifi();
      await requested.future;
      await controller.loginWithWifi();
      updates.add(route(18));
      stale.complete(route(18, ready: false));
      await login;
      expect(host.connects, 1);
      expect(SessionParams.fromMap(host.lastConnect).wifiRoute?.handle, 18);
      expect(controller.waitingForWifi, isFalse);
    });

    test('已连接但仍不能绑定时不认证，路由就绪后只认证一次', () async {
      readSnapshot = () async => route(19, ready: false);
      await controller.loginWithWifi();
      expect(host.connects, 0);
      expect(controller.wifiWaitingMessage, contains('已连接'));
      updates.add(route(19));
      updates.add(route(19));
      await Future<void>.delayed(Duration.zero);
      expect(host.connects, 1);
    });

    test('取消或切换到同 SSID 的另一账号不会继续旧的手动登录', () async {
      readSnapshot = () async => route(20, ready: false);
      await controller.loginWithWifi();
      controller.cancelWaitingForWifi();
      updates.add(route(20));
      await Future<void>.delayed(Duration.zero);
      expect(host.connects, 0);
      readSnapshot = () async => route(21, ready: false);
      await controller.loginWithWifi();
      expect(controller.waitingForWifi, isTrue);
      await controller.setActiveAccount('b');
      updates.add(route(21));
      await Future<void>.delayed(Duration.zero);
      expect(controller.waitingForWifi, isFalse);
      expect(host.connects, 0);
    });
  });

  test('退出只暂停原 Wi-Fi 链路，注销完成后新链路自动登录一次', () async {
    const channel = MethodChannel('esurfing/android');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final lateProbe = Completer<bool>();
    final probes = <int>[];
    final reports = <int>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      final handle = (call.arguments as Map<Object?, Object?>)['handle'] as int;
      switch (call.method) {
        case 'probeWifiInternet':
          probes.add(handle);
          if (handle == 1) return lateProbe.future;
          return handle == 2;
        case 'requestWifiRevalidation':
          reports.add(handle);
          return true;
        default:
          throw MissingPluginException();
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await repository.save(
      const AppConfig(
        clientId: 'test-client',
        activeAccountId: 'a',
        accounts: [
          AccountProfile(
            id: 'a',
            account: 'offline-only',
            wifiSsid: 'Campus',
            wifiAutoLogin: true,
            keepEnabled: false,
          ),
        ],
      ),
    );
    final host = FakeHost()
      ..reportOnline = true
      ..connectResult = {'ok': true};
    final updates = StreamController<WifiNetworkSnapshot>(sync: true);
    final controller = AppController(
      configRepository: repository,
      credentials: FakeCredentials(),
      logs: MemoryLogs(),
      host: host,
      wifiEvents: updates.stream,
    );
    addTearDown(() async {
      await controller.shutdown();
      controller.dispose();
      await updates.close();
    });
    Future<void> link(
      int? handle, {
      bool ready = true,
      String ssid = 'Campus',
    }) async {
      updates.add(
        WifiNetworkSnapshot(
          supported: true,
          permissionGranted: true,
          networks: [
            if (handle != null)
              WifiNetwork(
                handle: handle,
                ssid: ssid,
                interfaceName: 'wlan0',
                ipv4Addresses: const [
                  WifiLinkAddress(address: '10.0.0.5', prefixLength: 24),
                ],
                ready: ready,
              ),
          ],
        ),
      );
      await Future<void>.delayed(Duration.zero);
    }

    await controller.initialize();
    await link(1);
    expect(host.connects, 1);
    await link(1, ready: false);
    await controller.logout();
    lateProbe.complete(true);
    await link(1, ssid: '');
    await link(1);
    expect(host.connects, 1);
    await link(null);
    await link(2);
    await link(2);
    expect(host.connects, 2);

    final disconnect = Completer<Map<String, Object?>>();
    host.onDisconnect = () => disconnect.future;
    final logout = controller.logout();
    await link(null);
    await link(3);
    expect(host.connects, 2);
    disconnect.complete({'ok': true});
    await logout;
    await link(3);
    expect(host.connects, 3);
    expect(probes, [1, 2, 3]);
    expect(reports, [2]);
  });

  test('桌面退出等待宿主停止，重复 shutdown 不重复清理', () async {
    final host = DelayedShutdownHost();
    final controller = AppController(
      configRepository: repository,
      credentials: FakeCredentials(),
      logs: MemoryLogs(),
      host: host,
    );
    final first = controller.shutdown();
    expect(identical(first, controller.shutdown()), isTrue);
    var completed = false;
    unawaited(first.then((_) => completed = true));
    await Future<void>.delayed(Duration.zero);
    expect(host.disposals, 1);
    expect(completed, isFalse);
    host.stopped.complete();
    await first;
    expect(completed, isTrue);
    controller.dispose();
    expect(host.disposals, 1);
  });

  test('旧库阻挡启动自动、手动、Wi-Fi入口，不读取凭据或创建会话', () async {
    final host = FakeHost(compatibilityError: '请升级原生库');
    final credentials = FakeCredentials();
    final controller = AppController(
      configRepository: repository,
      credentials: credentials,
      logs: MemoryLogs(),
      host: host,
    );
    await controller.initialize();
    await controller.autoConnectIfNeeded();
    await controller.login();
    await controller.loginWithWifi();
    expect(host.connects, 0);
    expect(credentials.reads, 0);
    expect(controller.lastError, contains('升级'));
    expect(controller.snapshot.isBusy, false);
    controller.dispose();
  });

  test('读取凭据期间账号锁定，重复登录和账号切换不可绕过', () async {
    await repository.save(
      repository.value.copyWith(
        activeAccountId: '',
        accounts: [
          const AccountProfile(id: 'a', account: 'offline-only'),
          const AccountProfile(id: 'b', account: 'other-offline'),
        ],
      ),
    );
    final pending = Completer<String?>();
    final credentials = FakeCredentials()..onRead = () => pending.future;
    final host = FakeHost();
    final controller = AppController(
      configRepository: repository,
      credentials: credentials,
      logs: MemoryLogs(),
      host: host,
    );
    await controller.initialize();
    final loggingIn = controller.login();
    expect(controller.isAccountLocked('a'), true);
    await controller.setActiveAccount('b');
    await controller.saveAccount(account: 'new-offline', password: 'offline');
    await controller.login();
    expect(controller.activeAccount?.id, 'a');
    expect(credentials.reads, 1);
    pending.completeError(StateError('系统凭据库不可用'));
    await loggingIn;
    expect(controller.snapshot.isBusy, false);
    expect(controller.isAccountLocked('a'), false);
    expect(controller.lastError, contains('凭据库'));
    expect(host.connects, 0);
    controller.dispose();
  });

  test('删除重复账号配置不删除另一份配置仍依赖的密码', () async {
    await repository.save(
      repository.value.copyWith(
        accounts: [
          const AccountProfile(id: 'a', account: 'offline-only'),
          const AccountProfile(id: 'b', account: 'offline-only'),
        ],
      ),
    );
    final credentials = FakeCredentials();
    final controller = AppController(
      configRepository: repository,
      credentials: credentials,
      logs: MemoryLogs(),
      host: FakeHost(),
    );
    await controller.initialize();
    await controller.deleteAccount('a');
    expect(credentials.deleted, isEmpty);
    await controller.deleteAccount('b');
    expect(credentials.deleted, ['offline-only']);
    controller.dispose();
  });

  test('持久化失败不发布未保存的 UI 设置', () async {
    final controller = AppController(
      configRepository: repository,
      credentials: FakeCredentials(),
      logs: MemoryLogs(),
      host: FakeHost(compatibilityError: '请升级原生库'),
    );
    await controller.initialize();
    await Directory('${directory.path}/config.json.tmp').create();
    await expectLater(
      controller.updateUi(controller.config.ui.copyWith(logLevel: 'debug')),
      throwsA(isA<FileSystemException>()),
    );
    expect(controller.config.ui.logLevel, 'info');
    expect(controller.logs.minLevel, LogLevel.info);
    controller.dispose();
  });

  test('销毁 controller 时进行中的凭据读取不会再创建会话或通知已销毁 UI', () async {
    await repository.save(
      repository.value.copyWith(
        accounts: [const AccountProfile(id: 'a', account: 'offline-only')],
      ),
    );
    final pending = Completer<String?>();
    final credentials = FakeCredentials()..onRead = () => pending.future;
    final host = FakeHost();
    final controller = AppController(
      configRepository: repository,
      credentials: credentials,
      logs: MemoryLogs(),
      host: host,
    );
    await controller.initialize();
    final loggingIn = controller.login();
    controller.dispose();
    pending.complete('offline-only');
    await loggingIn;
    expect(host.connects, 0);
  });

  test('服务器注销返回失败不会显示为成功', () async {
    final host = FakeHost(compatibilityError: '请升级原生库')
      ..disconnectResult = {'ok': false, 'errorMessage': '离线模拟失败'};
    final controller = AppController(
      configRepository: repository,
      credentials: FakeCredentials(),
      logs: MemoryLogs(),
      host: host,
    );
    await controller.initialize();
    await controller.logout();
    expect(controller.lastError, contains('离线模拟失败'));
    expect(
      controller.logs.recent.any((entry) => entry.message == '已断开连接'),
      false,
    );
    controller.dispose();
  });

  test('登录后的 MAC 持久化失败不阻止启动保活', () async {
    await repository.save(
      repository.value.copyWith(
        accounts: [const AccountProfile(id: 'a', account: 'offline-only')],
      ),
    );
    final host = FakeHost()
      ..connectResult = {'ok': true, 'mac': '02:00:00:00:00:01'};
    final controller = AppController(
      configRepository: repository,
      credentials: FakeCredentials(),
      logs: MemoryLogs(),
      host: host,
    );
    await controller.initialize();
    await Directory('${directory.path}/config.json.tmp').create();
    await controller.login();
    expect(host.keepStarts, 1);
    expect(controller.config.savedMac, '');
    expect(controller.lastError, '');
    controller.dispose();
  });

  group('日志分类与关键事件', () {
    test('结构化 Core 日志映射级别和来源，启用后旧事件不重复记录', () async {
      final host = FakeHost(structuredLogs: true);
      final logs = MemoryLogs();
      final controller = AppController(
        configRepository: repository,
        credentials: FakeCredentials(),
        logs: logs,
        host: host,
      );
      await controller.initialize();
      host.sessionLogs.add(
        const SessionLog(
          level: EsfLogLevel.trace,
          module: 'keep',
          text: '续期细节',
        ),
      );
      host.sessionLogs.add(
        const SessionLog(
          level: EsfLogLevel.warn,
          module: 'keep',
          text: '续期失败 Error-Code缺失',
        ),
      );
      host.sessionEvents.add(const SessionEvent(EsfEventKind.log, 'duplicate'));
      await Future<void>.delayed(Duration.zero);

      final core = logs.recent.where((e) => e.source.startsWith('core/'));
      expect(core.length, 2);
      expect(core.firstWhere((e) => e.message == '续期细节').level, LogLevel.debug);
      final warn = core.firstWhere((e) => e.message == '续期失败 Error-Code缺失');
      expect(warn.level, LogLevel.warn);
      expect(warn.source, 'core/keep');
      expect(logs.visible.any((e) => e.message == '续期失败 Error-Code缺失'), true);
      expect(logs.visible.any((e) => e.message == '续期细节'), false);
      expect(logs.recent.any((e) => e.message.contains('duplicate')), false);
      await controller.shutdown();
      controller.dispose();
    });

    test('未启用结构化日志时旧事件 LOG/BANNER/BLOCK 按语义分级', () async {
      final host = FakeHost();
      final logs = MemoryLogs();
      final controller = AppController(
        configRepository: repository,
        credentials: FakeCredentials(),
        logs: logs,
        host: host,
      );
      await controller.initialize();
      host.sessionEvents.add(const SessionEvent(EsfEventKind.log, '普通日志'));
      host.sessionEvents.add(const SessionEvent(EsfEventKind.banner, '标题'));
      host.sessionEvents.add(const SessionEvent(EsfEventKind.block, '警示'));
      host.sessionEvents.add(const SessionEvent(EsfEventKind.error, '失败'));
      await Future<void>.delayed(Duration.zero);

      LogEntry entry(String message) =>
          logs.recent.firstWhere((e) => e.message.contains(message));
      expect(entry('普通日志').level, LogLevel.info);
      expect(entry('标题').level, LogLevel.info);
      expect(entry('警示').level, LogLevel.warn);
      expect(entry('失败').level, LogLevel.error);
      expect(entry('普通日志').source, 'core/event');
      await controller.shutdown();
      controller.dispose();
    });

    test('状态仅在关键变化时记录，掉线/等待/错误级别与上下文正确', () async {
      await repository.save(
        const AppConfig(
          clientId: 'test-client',
          activeAccountId: 'a',
          accounts: [AccountProfile(id: 'a', account: '13800001234')],
        ),
      );
      final host = FakeHost();
      final logs = MemoryLogs();
      final controller = AppController(
        configRepository: repository,
        credentials: FakeCredentials(),
        logs: logs,
        host: host,
      );
      await controller.initialize();
      const connecting = SessionSnapshot(
        phase: SessionPhase.connecting,
        message: '正在创建会话',
      );
      host.sessionStates.add(connecting);
      host.sessionStates.add(connecting);
      host.sessionStates.add(
        const SessionSnapshot(phase: SessionPhase.online, message: '登录成功'),
      );
      host.sessionStates.add(
        const SessionSnapshot(
          phase: SessionPhase.keeping,
          message: '保活中',
          keepRunning: true,
        ),
      );
      host.sessionStates.add(
        const SessionSnapshot(
          phase: SessionPhase.wifiWaiting,
          message: '等待目标 Wi-Fi 恢复',
        ),
      );
      host.sessionStates.add(
        const SessionSnapshot(phase: SessionPhase.idle, message: '已断开'),
      );
      host.sessionStates.add(
        const SessionSnapshot(
          phase: SessionPhase.error,
          message: '登录失败',
          errorCode: '14',
          errorText: '无有效会话',
        ),
      );
      await Future<void>.delayed(Duration.zero);

      final states = logs.recent
          .where((e) => e.source == 'app/state')
          .toList()
          .reversed
          .toList();
      expect(states.length, 6);
      expect(states[0].level, LogLevel.info);
      expect(states[1].level, LogLevel.info);
      expect(states[2].level, LogLevel.info);
      expect(states[3].level, LogLevel.warn);
      expect(states[4].level, LogLevel.warn);
      expect(states[5].level, LogLevel.error);
      expect(states.first.message, contains('idle→connecting'));
      expect(states.first.message, contains('账号=138****1234'));
      expect(states.any((e) => e.message.contains('13800001234')), false);
      expect(states.last.message, contains('错误码=14'));
      await controller.shutdown();
      controller.dispose();
    });

    test('登录阶段、保活参数脱敏、审计与关闭日志齐全且不含敏感信息', () async {
      await repository.save(
        const AppConfig(
          clientId: 'test-client',
          activeAccountId: 'a',
          accounts: [
            AccountProfile(
              id: 'a',
              account: '13800001234',
              keepEnabled: true,
              wifiSsid: 'Campus',
            ),
          ],
        ),
      );
      final host = FakeHost()..connectResult = {'ok': true};
      final logs = MemoryLogs();
      final controller = AppController(
        configRepository: repository,
        credentials: FakeCredentials()
          ..onRead = () async => 'super-secret-pass',
        logs: logs,
        host: host,
      );
      await controller.initialize();
      await controller.login();
      await controller.stopKeep();
      await controller.setLogLevel(LogLevel.debug);
      await controller.shutdown();
      controller.dispose();

      final messages = logs.recent.map((e) => e.message).join('\n');
      expect(messages, contains('登录阶段：准备'));
      expect(messages, contains('取票与认证请求'));
      expect(messages, contains('登录成功'));
      expect(messages, contains('启动保活'));
      expect(messages, contains('间隔=默认（10 秒）'));
      expect(messages, contains('续期=43200秒'));
      expect(messages, contains('reauth=默认3次'));
      expect(messages, contains('SSID=C***s'));
      expect(messages, contains('保活已启动'));
      expect(messages, contains('停止保活'));
      expect(messages, contains('保活已停止'));
      expect(messages, contains('切换日志显示级别：INFO → DEBUG'));
      expect(messages, contains('应用关闭：停止会话宿主'));
      expect(messages, contains('应用关闭：会话宿主已停止'));
      expect(messages, isNot(contains('super-secret-pass')));
      expect(messages, isNot(contains('13800001234')));
      expect(messages, isNot(contains('Campus')));
    });
  });
}
