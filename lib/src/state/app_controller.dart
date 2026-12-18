import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../app_version.dart';
import '../data/config_repository.dart';
import '../data/credential_store.dart';
import '../data/device_identity.dart';
import '../data/log_repository.dart';
import '../ffi/esf_models.dart';
import '../ffi/esf_types.dart';
import '../platform/wifi_shell.dart';
import 'host_client.dart';
import 'wifi_rules.dart';

class AppController extends ChangeNotifier {
  final ConfigRepository configRepository;
  final CredentialStore credentials;
  final LogRepository logs;
  final HostClient _host;
  final Stream<WifiNetworkSnapshot>? _wifiEvents;
  final Future<WifiNetworkSnapshot> Function() _readWifiNetworks;
  final Future<WifiStatus> Function() _readWifiStatus;

  AppController({
    required this.configRepository,
    required this.credentials,
    required this.logs,
    HostClient? host,
    this._wifiEvents,
    Future<WifiNetworkSnapshot> Function()? readWifiNetworks,
    Future<WifiStatus> Function()? readWifiStatus,
  }) : _host = host ?? HostClient(),
       _readWifiNetworks = readWifiNetworks ?? WifiShell.networkSnapshot,
       _readWifiStatus = readWifiStatus ?? WifiShell.status;

  static const MethodChannel _android = MethodChannel('esurfing/android');

  AppConfig _config = const AppConfig();
  SessionSnapshot _snapshot = const SessionSnapshot();
  String _nativeVersion = '';
  String _lastError = '';
  bool _ready = false;
  bool _autoConnecting = false;
  int? _sessionMode;

  WifiStatus _wifi = WifiStatus.unsupported;
  WifiNetworkSnapshot _wifiNetworks = WifiNetworkSnapshot.unsupported;
  StreamSubscription<WifiNetworkSnapshot>? _wifiNetworkSubscription;
  String _wifiSessionSsid = '';
  int _wifiSessionId = 0;
  ({String accountId, String ssid, int handle})? _wifiAutoLoginSuppression;
  bool _logoutInFlight = false;
  SessionWifiRoute? _sentWifiRoute;
  int? _lastSessionWifiHandle;
  Timer? _wifiTimer;
  Future<void>? _wifiPoll;
  bool _checkingWifiLogin = false;
  int _wifiNetworkRevision = 0;
  AccountProfile? _pendingWifiAccount;
  DateTime? _pendingWifiDeadline;
  String _autoLoginSsidDone = '';
  bool _loginInFlight = false;
  bool _keepServiceStarted = false;
  bool _nativeWifiRecovery = false;
  bool _disposed = false;
  Future<void>? _shutdownFuture;
  StreamSubscription<SessionSnapshot>? _stateSubscription;
  StreamSubscription<SessionEvent>? _eventSubscription;
  StreamSubscription<SessionLog>? _logSubscription;
  bool _structuredCoreLogs = false;
  String? _nativeCompatibilityError = '原生后端尚未就绪，请稍后重试';

  AppConfig get config => _config;
  SessionSnapshot get snapshot => _snapshot;
  String get nativeVersion => _nativeVersion;
  String get lastError => _lastError;
  bool get ready => _ready;
  List<AccountProfile> get accounts => _config.accounts;
  AccountProfile? get activeAccount => _config.activeAccount;

  /// 主页是否提供了本次登录的模式覆盖。
  bool get hasSessionModeOverride => _sessionMode != null;

  /// 该账号的配置/客户端模式是否被在线会话锁定。
  ///
  /// 连接中、认证中、已连接、保活中都不允许改动当前正在使用的账号，
  /// 避免配置和实际会话脱节。
  bool isAccountLocked(String id) =>
      activeAccount?.id == id && hasLockedSession;

  /// 当前是否存在「正在使用或正在进行」的会话（主页/设置用于禁用编辑入口）。
  bool get hasLockedSession =>
      _loginInFlight || _snapshot.isOnline || _snapshot.isBusy;

  /// 日志页的显示级别下限。
  LogLevel get logLevel => logs.minLevel;

  /// 最近一次读到的 Wi-Fi 状态（目前只有 Android 实现）。
  WifiStatus get wifi => _wifi;

  /// 当前平台是否实现了 Wi-Fi 联动。
  bool get wifiSupported => WifiShell.supported || _wifiEvents != null;

  /// 当前连接的 SSID；未连接或没权限时为空。
  String get currentSsid => _wifi.ssid;

  /// 当前账号的目标 SSID；空表示该账号不管理 Wi-Fi。
  String get targetSsid => (activeAccount?.wifiSsid ?? '').trim();

  /// 是否已经连在目标 Wi-Fi 上。
  bool get onTargetWifi => targetSsid.isNotEmpty && currentSsid == targetSsid;

  /// 是否正在「点登录 → 等系统连上目标 Wi-Fi → 再登录」。
  bool get waitingForWifi => _pendingWifiAccount != null;

  String get waitingForWifiSsid => _pendingWifiAccount?.wifiSsid.trim() ?? '';

  bool _wifiAssociated(String ssid) =>
      currentSsid == ssid || _wifiNetworks.networks.any((n) => n.ssid == ssid);

  String get wifiWaitingMessage {
    final target = waitingForWifiSsid;
    if (!_wifi.permissionGranted && !_wifiNetworks.permissionGranted) {
      return '等待精确位置权限以识别 Wi-Fi $target';
    }
    if (_wifiAssociated(target)) return '已连接 Wi-Fi $target，正在等待网络可用';
    return '等待连接 Wi-Fi $target，连上后会自动登录';
  }

  /// 保活间隔的人话描述：<=0 表示跟随核心内置默认（10 秒）。
  static String keepIntervalLabel(double seconds) {
    if (seconds <= 0) return '默认（10 秒）';
    final text = seconds == seconds.roundToDouble()
        ? seconds.toStringAsFixed(0)
        : seconds.toString();
    return '$text 秒';
  }

  /// 日志中账号只保留前后少量字符，避免完整学号/手机号落盘。
  static String maskAccount(String value) {
    final text = value.trim();
    if (text.isEmpty) return '无';
    if (text.length <= 4) return '****';
    if (text.length < 8) {
      return '${text[0]}***${text[text.length - 1]}';
    }
    return '${text.substring(0, 3)}****${text.substring(text.length - 4)}';
  }

  /// 日志中的 SSID 脱敏；空值明确标记，避免与未提供混淆。
  static String maskSsid(String value) {
    final text = value.trim();
    if (text.isEmpty) return '无';
    if (text.length <= 2) return '**';
    return '${text[0]}***${text[text.length - 1]}';
  }

  String get _accountContext {
    final account = activeAccount?.account ?? _snapshot.account;
    return maskAccount(account);
  }

  String _keepConfigSummary() {
    final account = activeAccount;
    final interval = keepIntervalLabel(account?.keepInterval ?? 0);
    return '间隔=$interval，续期=43200秒，重试=默认(10秒/60秒，6次)，'
        'reauth=默认3次';
  }

  String get _routeContext {
    final route = _sentWifiRoute;
    final ssid = _wifiSessionSsid.isEmpty ? targetSsid : _wifiSessionSsid;
    if (route == null) return '未绑定（SSID=${maskSsid(ssid)}）';
    return 'SSID=${maskSsid(ssid)}，handle=${route.handle}，'
        'ipv4=${route.ipv4}，gateway=${route.gateway}';
  }

  /// 本次登录实际使用的客户端模式：主页覆盖优先，其次账号配置。
  int get sessionMode =>
      _sessionMode ?? EsfMode.normalize(activeAccount?.mode ?? EsfMode.auto);

  static Future<AppController> create() async {
    final controller = AppController(
      configRepository: await ConfigRepository.open(),
      credentials: CredentialStore(),
      logs: LogRepository(),
    );
    await controller.initialize();
    return controller;
  }

  Future<void> initialize() async {
    await logs.init();
    _config = configRepository.value;
    logs.minLevel = LogLevelX.parse(_config.ui.logLevel);

    var config = _config;
    if (config.clientId.isEmpty) {
      config = config.copyWith(clientId: DeviceIdentity.newClientId());
    }
    if (DeviceIdentity.needsPseudoMac && config.savedMac.isEmpty) {
      config = config.copyWith(savedMac: DeviceIdentity.newPseudoMac());
    }
    if (!identical(config, _config)) {
      await configRepository.save(config);
      _config = config;
    }

    _stateSubscription = _host.states.listen(_onState);
    _eventSubscription = _host.events.listen(_onEvent);
    _logSubscription = _host.logs.listen(_onCoreLog);
    try {
      await _host.start();
      final version = await _host.send('version');
      _nativeVersion = version['version']?.toString() ?? '';
      _nativeWifiRecovery = version['wifiRecovery'] == true;
      _structuredCoreLogs = version['structuredLogs'] == true;
      logs.add('应用版本：${AppVersion.current.display}', source: 'app/lifecycle');
      logs.add('原生后端版本：$_nativeVersion', source: 'app/lifecycle');
      logs.add(
        '核心日志通道：${_structuredCoreLogs ? '结构化回调' : '旧事件回调（兼容）'}',
        source: 'app/lifecycle',
      );
      _nativeCompatibilityError = version['compatibilityError'] as String?;
      if (_nativeCompatibilityError != null) {
        _lastError = _nativeCompatibilityError!;
        logs.add(_lastError, level: LogLevel.error, source: 'app/lifecycle');
      }
    } catch (error) {
      _lastError = '原生后端加载失败：$error';
      _nativeCompatibilityError = _lastError;
      logs.add(_lastError, level: LogLevel.error, source: 'app/lifecycle');
    }

    if (_disposed) return;
    _ready = true;
    _restartWifiWatch();
    notifyListeners();
    unawaited(autoConnectIfNeeded());
  }

  bool _canLogin() {
    final error = _nativeCompatibilityError;
    if (error == null) return true;
    _fail(error, stage: '原生后端检查', source: 'app/lifecycle');
    return false;
  }

  Future<void> autoConnectIfNeeded() async {
    if (!_canLogin()) return;
    if (_autoConnecting || _snapshot.isBusy || _snapshot.isOnline) return;
    final account = activeAccount;
    if (account == null || !account.autoConnect) return;
    if (WifiShell.supported && account.wifiEnabled && account.wifiAutoLogin) {
      // 开了 Wi-Fi 联动就交给联动判定：只有连在目标 Wi-Fi 上才自动登录，
      // 否则（比如还在用蜂窝 / 别的 Wi-Fi）登进去也只会拿到 102。
      _maybeAutoLoginOnWifi();
      return;
    }
    _autoConnecting = true;
    try {
      await login();
    } finally {
      _autoConnecting = false;
    }
  }

  /// 主页「登录」按钮：先确保连在目标 Wi-Fi 上，再登录。
  ///
  /// Android 10+ 不允许 App 静默连接 / 开关 Wi-Fi，所以这里的做法是
  /// 唤起系统 Wi-Fi 面板让用户点一下，然后轮询 SSID，一旦连上目标 Wi-Fi
  /// 就自动继续登录 —— 对用户来说仍然是「点一次登录」。
  Future<void> loginWithWifi() async {
    if (_disposed || _checkingWifiLogin || waitingForWifi || !_canLogin()) {
      return;
    }
    final account = activeAccount;
    if (account == null) {
      _fail('请先添加账号', stage: 'Wi-Fi 登录准备', source: 'app/wifi');
      return;
    }
    _wifiAutoLoginSuppression = null;
    if (_snapshot.isBusy || _snapshot.isOnline) {
      await login();
      return;
    }
    final target = account.wifiSsid.trim();
    if (target.isEmpty || !account.wifiConnectOnLogin || !wifiSupported) {
      await login();
      return;
    }

    _checkingWifiLogin = true;
    bool stillCurrent() =>
        !_disposed && !_logoutInFlight && identical(account, activeAccount);
    try {
      await _pollWifi();
      await _refreshWifiNetworks();
      if (!stillCurrent()) return;
      if (_routeForSsid(target) != null) {
        _autoLoginSsidDone = target;
        await login();
        return;
      }
      final needsPermission =
          !_wifi.permissionGranted && !_wifiNetworks.permissionGranted;
      if (needsPermission) {
        await WifiShell.requestPermission();
        await _pollWifi();
        await _refreshWifiNetworks();
        if (!stillCurrent()) return;
        if (_routeForSsid(target) != null) {
          _autoLoginSsidDone = target;
          await login();
          return;
        }
      }
      _pendingWifiAccount = account;
      _pendingWifiDeadline = DateTime.now().add(const Duration(seconds: 120));
      logs.add(wifiWaitingMessage, source: 'app/wifi');
      notifyListeners();
      if (!needsPermission &&
          !_wifiAssociated(target) &&
          !(currentSsid.isEmpty &&
              _wifiNetworks.networks.any((network) => network.ssid.isEmpty))) {
        await WifiShell.openPanel();
      }
    } finally {
      _checkingWifiLogin = false;
      if (stillCurrent()) _maybeContinueWifiLogin();
    }
  }

  /// 放弃「等待 Wi-Fi → 自动登录」。
  void cancelWaitingForWifi() {
    if (!waitingForWifi) return;
    logs.add('已取消等待 Wi-Fi ${maskSsid(waitingForWifiSsid)}', source: 'app/wifi');
    _clearWifiWait();
    notifyListeners();
  }

  void _clearWifiWait() {
    _pendingWifiAccount = null;
    _pendingWifiDeadline = null;
  }

  /// 一次性读取当前 SSID（账号编辑页的「用当前 Wi-Fi」用）。
  Future<String> probeWifiSsid() async {
    if (!WifiShell.supported) return '';
    _wifi = await WifiShell.status();
    notifyListeners();
    return _wifi.ssid;
  }

  /// 申请读取 SSID 的运行时权限，返回是否已获得。
  Future<bool> requestWifiPermission() async {
    if (!WifiShell.supported) return false;
    final granted = await WifiShell.requestPermission();
    _wifi = await WifiShell.status();
    notifyListeners();
    return granted || _wifi.permissionGranted;
  }

  void _restartWifiWatch() {
    _wifiTimer?.cancel();
    _wifiTimer = null;
    if (!identical(_pendingWifiAccount, activeAccount)) _clearWifiWait();
    final needed = wifiSupported && _config.accounts.any((a) => a.wifiEnabled);
    if (!needed) {
      unawaited(_wifiNetworkSubscription?.cancel());
      _wifiNetworkSubscription = null;
      _wifiNetworkRevision++;
      _wifiNetworks = WifiNetworkSnapshot.unsupported;
      _wifi = WifiStatus.unsupported;
      _clearWifiWait();
      return;
    }
    _wifiNetworkSubscription ??= (_wifiEvents ?? WifiShell.networkEvents)
        .listen(
          _onWifiNetworks,
          onError: (Object error) {
            logs.add(
              'Wi-Fi 状态监听失败：$error',
              level: LogLevel.warn,
              source: 'app/wifi',
            );
            _onWifiNetworks(WifiNetworkSnapshot.unsupported);
          },
        );
    unawaited(_pollWifi());
    _wifiTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(_pollWifi()),
    );
  }

  Future<void> _pollWifi() => wifiSupported
      ? (_wifiPoll ??= _readAndApplyWifiStatus())
      : Future.value();

  Future<void> _readAndApplyWifiStatus() async {
    try {
      final previous = _wifi;
      final next = await _readWifiStatus();
      if (_disposed) return;
      _wifi = next;
      _onWifiUpdated(previous, next);
    } finally {
      _wifiPoll = null;
    }
  }

  Future<void> _refreshWifiNetworks() async {
    final revision = _wifiNetworkRevision;
    final snapshot = await _readWifiNetworks();
    if (revision == _wifiNetworkRevision) _onWifiNetworks(snapshot);
  }

  void _onWifiUpdated(WifiStatus previous, WifiStatus next) {
    final changed =
        previous.ssid != next.ssid ||
        previous.enabled != next.enabled ||
        previous.permissionGranted != next.permissionGranted;

    if (previous.ssid != next.ssid && _wifiSessionSsid.isEmpty) {
      if (next.ssid.isEmpty) {
        logs.add(
          'Wi-Fi 已断开：${maskSsid(previous.ssid)}',
          level: LogLevel.warn,
          source: 'app/wifi',
        );
      } else {
        logs.add('Wi-Fi 已连接：${maskSsid(next.ssid)}', source: 'app/wifi');
      }
    }

    _maybeContinueWifiLogin();
    if (changed) notifyListeners();
  }

  SessionWifiRoute? _routeForSsid(String ssid, {SessionWifiRoute? previous}) =>
      selectWifiRoute(_wifiNetworks, ssid, previous: previous);

  void _onWifiNetworks(WifiNetworkSnapshot state) {
    if (_disposed || _wifiNetworkSubscription == null) return;
    _wifiNetworkRevision++;
    _wifiNetworks = state;
    _updateSessionWifi();
    _maybeContinueWifiLogin();
    notifyListeners();
  }

  void _updateSessionWifi() {
    final ssid = _wifiSessionSsid;
    if (ssid.isEmpty) return;
    final previous = _sentWifiRoute;
    final route = _routeForSsid(ssid, previous: previous);
    if (route == null ? previous == null : previous?.sameRoute(route) == true) {
      return;
    }
    if (route == null) {
      logs.add(
        '目标 Wi-Fi 暂不可用：保留会话票据，等待链路恢复'
        '（$_routeContext）',
        level: LogLevel.warn,
        source: 'app/wifi',
      );
    } else if (previous == null) {
      logs.add(
        '目标 Wi-Fi 已恢复：路由=${route.handle}，ipv4=${route.ipv4}',
        source: 'app/wifi',
      );
    } else if (!previous.sameRoute(route)) {
      logs.add(
        '切换目标 Wi-Fi 路由：SSID=${maskSsid(ssid)}，'
        'handle=${previous.handle}→${route.handle}，'
        'ipv4=${previous.ipv4}→${route.ipv4}',
        source: 'app/wifi',
      );
    }
    _sentWifiRoute = route;
    if (route != null) _lastSessionWifiHandle = route.handle;
    unawaited(_sendWifiRoute(_wifiSessionId, route));
  }

  Future<void> _sendWifiRoute(int sessionId, SessionWifiRoute? route) async {
    try {
      await _host.send('updateWifi', {
        'sessionId': sessionId,
        'route': route?.toMap(),
      });
    } catch (error) {
      if (_wifiSessionId == sessionId) {
        _fail('更新目标 Wi-Fi 失败：$error', stage: '更新 Wi-Fi 路由', source: 'app/wifi');
      }
    }
  }

  void _maybeContinueWifiLogin() {
    if (_logoutInFlight || _checkingWifiLogin) return;
    if (waitingForWifi) {
      if (!identical(_pendingWifiAccount, activeAccount)) {
        _clearWifiWait();
        return;
      }
      final target = waitingForWifiSsid;
      if (_routeForSsid(target) != null) {
        _clearWifiWait();
        // 先占位，避免同一个 tick 里 _maybeAutoLoginOnWifi 再派发一次登录。
        _autoLoginSsidDone = target;
        logs.add('Wi-Fi ${maskSsid(target)} 已可用，继续登录', source: 'app/wifi');
        unawaited(login());
      } else if (_pendingWifiDeadline != null &&
          DateTime.now().isAfter(_pendingWifiDeadline!)) {
        _clearWifiWait();
        _fail(
          !_wifi.permissionGranted && !_wifiNetworks.permissionGranted
              ? '无法识别目标 Wi-Fi：请授予精确位置权限后重试'
              : _wifiAssociated(target)
              ? '已连接 Wi-Fi ${maskSsid(target)}，但网络仍不可用，请检查 IP 地址和系统定位后重试'
              : '等待 Wi-Fi ${maskSsid(target)} 超时，请检查系统定位和 Wi-Fi 连接后重试',
          stage: '等待目标 Wi-Fi',
          source: 'app/wifi',
        );
      }
      return;
    }

    _maybeAutoLoginOnWifi();
  }

  void _maybeAutoLoginOnWifi() {
    final target = targetSsid;
    if (_disposed || _logoutInFlight || target.isEmpty) return;
    final route = _routeForSsid(target);
    final suppression = _wifiAutoLoginSuppression;
    if (suppression != null &&
        suppression.accountId == activeAccount?.id &&
        suppression.ssid == target) {
      // Redacted or temporarily unready links are not a new connection.
      if (route == null ||
          _wifiNetworks.networks.any(
            (link) => link.handle == suppression.handle,
          )) {
        return;
      }
      _wifiAutoLoginSuppression = null;
      _autoLoginSsidDone = '';
    }
    final matched = route != null;
    if (!matched && _autoLoginSsidDone == target) {
      // 离开目标 Wi-Fi 后清标记，下次再连回来可以重新触发一次。
      _autoLoginSsidDone = '';
    }
    final decision = decideWifiAutoLogin(
      target: target,
      current: matched ? target : '',
      alreadyHandled: _autoLoginSsidDone,
      autoLoginEnabled: activeAccount?.wifiAutoLogin ?? false,
      hasSession: _snapshot.isOnline,
      busy: _loginInFlight || _snapshot.isBusy,
    );
    switch (decision) {
      case WifiAutoLoginDecision.notOnTarget:
      case WifiAutoLoginDecision.alreadyHandled:
        return;
      case WifiAutoLoginDecision.disabled:
        _autoLoginSsidDone = target;
        logs.add(
          '已连上 ${maskSsid(target)}（该账号未开启 Wi-Fi 自动登录）',
          source: 'app/wifi',
        );
        return;
      case WifiAutoLoginDecision.keepSession:
        _autoLoginSsidDone = target;
        return;
      case WifiAutoLoginDecision.login:
        _autoLoginSsidDone = target;
        logs.add('检测到目标 Wi-Fi ${maskSsid(target)}，自动登录', source: 'app/wifi');
        unawaited(login());
        return;
    }
  }

  Future<void> login() async {
    if (_disposed) return;
    if (!_canLogin()) return;
    // 登录是同步阻塞的原生调用，重复派发会连做两次 term+auth，票据也会被用掉。
    if (_loginInFlight || _logoutInFlight) return;
    _loginInFlight = true;
    try {
      await _login();
    } catch (error) {
      if (_snapshot.isBusy) {
        _snapshot = const SessionSnapshot(phase: SessionPhase.error);
      }
      _fail('登录失败：$error', stage: '登录流程', source: 'app/login');
    } finally {
      _loginInFlight = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _login() async {
    final account = activeAccount;
    if (account == null) {
      _fail('请先添加账号', stage: '登录准备', source: 'app/login');
      return;
    }
    if (_snapshot.isBusy) return;
    if (_snapshot.isOnline) {
      _fail('已有账号在线，请先断开再登录其它账号', stage: '登录准备', source: 'app/login');
      return;
    }

    _snapshot = const SessionSnapshot(
      phase: SessionPhase.connecting,
      message: '正在读取凭据',
    );
    notifyListeners();
    logs.add(
      '登录阶段：准备（读取账号 ${maskAccount(account.account)} 的凭据）',
      source: 'app/login',
    );
    final password = await credentials.read(account.account) ?? '';
    if (_disposed) return;
    if (password.isEmpty) {
      _snapshot = const SessionSnapshot(phase: SessionPhase.error);
      _fail(
        '账号 ${maskAccount(account.account)} 没有保存密码，请重新输入',
        stage: '登录准备',
        source: 'app/login',
      );
      return;
    }

    _lastError = '';
    notifyListeners();
    logs.add(
      '开始登录：${maskAccount(account.account)}（${EsfMode.label(sessionMode)}'
      '${hasSessionModeOverride ? '，主页覆盖' : ''}；'
      '保活间隔 ${keepIntervalLabel(account.keepInterval)}；'
      '目标 Wi-Fi ${maskSsid(account.wifiSsid)}）',
      source: 'app/login',
    );

    try {
      final target = account.wifiSsid.trim();
      var route = _routeForSsid(target);
      if (wifiSupported &&
          target.isNotEmpty &&
          account.wifiConnectOnLogin &&
          route == null) {
        _snapshot = const SessionSnapshot(phase: SessionPhase.error);
        _fail(
          '目标 Wi-Fi ${maskSsid(target)} 尚不可用，无法开始认证。',
          stage: '登录准备',
          source: 'app/login',
        );
        return;
      }
      if (route != null) {
        if (!_nativeWifiRecovery) {
          _snapshot = const SessionSnapshot(phase: SessionPhase.error);
          _fail(
            '当前原生库不支持 Wi-Fi 会话恢复，请更新应用。',
            stage: '登录准备',
            source: 'app/login',
          );
          return;
        }
        if (account.keepEnabled) {
          await _setAndroidService(true, wifiLocation: true);
          route = _routeForSsid(target, previous: route);
          if (route == null || _disposed) {
            await _setAndroidService(false);
            _snapshot = const SessionSnapshot(phase: SessionPhase.error);
            _fail(
              '目标 Wi-Fi ${maskSsid(target)} 已断开，未开始认证。',
              stage: '登录准备',
              source: 'app/login',
            );
            return;
          }
        }
        _wifiSessionId++;
        _wifiSessionSsid = target;
        _sentWifiRoute = route;
        _lastSessionWifiHandle = route.handle;
      }
      logs.add(
        '登录阶段：取票与认证请求（账号 ${maskAccount(account.account)}；'
        '模式=${EsfMode.label(sessionMode)}；'
        '路由=${route == null ? '未绑定' : 'handle=${route.handle}, ipv4=${route.ipv4}'}）',
        source: 'app/login',
      );
      final result = await _host.send(
        'connect',
        SessionParams(
          account: account.account,
          password: password,
          clientId: _config.clientId,
          server: account.server,
          port: account.port,
          mscgip: account.mscgip,
          mode: sessionMode,
          mac: _config.savedMac,
          keepInterval: account.keepInterval,
          preTerm: account.preTerm,
          wifiRoute: route,
          wifiSessionId: _wifiSessionId,
        ).toMap(),
      );
      final ok = result['ok'] == true;
      if (!ok) {
        _clearWifiSession();
        await _setAndroidService(false);
        final message = result['errorMessage']?.toString() ?? '登录失败';
        final code = result['errorCode']?.toString() ?? '';
        final status = result['status'];
        final issue = route != null && status == EsfStatus.prepare
            ? '$message。目标 Wi-Fi 的门户或认证服务未能访问，请查看连接日志。'
            : message;
        _lastError = _decorateError(code, issue);
        logs.add(
          '登录失败（阶段：认证；状态=${EsfStatus.describe(status is int ? status : EsfStatus.unexpected)}；'
          '错误码=${code.isEmpty ? '无' : code}；账号=${maskAccount(account.account)}）：'
          '$_lastError',
          level: LogLevel.error,
          source: 'app/login',
        );
        notifyListeners();
        return;
      }

      if (route != null) {
        unawaited(_revalidateAuthenticatedWifi(_wifiSessionId, route.handle));
      }
      final mac = result['mac']?.toString() ?? '';
      if (mac.isNotEmpty && mac != _config.savedMac && !Platform.isWindows) {
        final nextConfig = _config.copyWith(savedMac: mac);
        try {
          await configRepository.save(nextConfig);
          _config = nextConfig;
        } catch (error) {
          logs.add(
            '登录成功，但保存 MAC 失败：$error',
            level: LogLevel.warn,
            source: 'app/login',
          );
        }
      }
      logs.add(
        '登录成功（账号=${maskAccount(account.account)}；'
        '状态=${_snapshot.phase.name}；路由=${route == null ? '未绑定' : 'handle=${route.handle}'}）',
        source: 'app/login',
      );
      if (account.keepEnabled) await startKeep();
    } catch (error) {
      _clearWifiSession();
      await _setAndroidService(false);
      if (_snapshot.isBusy) {
        _snapshot = const SessionSnapshot(phase: SessionPhase.error);
      }
      _fail('登录失败：$error', stage: '登录流程', source: 'app/login');
    }
  }

  Future<void> _revalidateAuthenticatedWifi(int sessionId, int handle) async {
    bool isCurrent() =>
        !_disposed &&
        !_logoutInFlight &&
        _wifiSessionId == sessionId &&
        _sentWifiRoute?.handle == handle;

    if (!isCurrent()) return;
    final args = {'handle': handle};
    try {
      final reachable = await _android.invokeMethod<bool>(
        'probeWifiInternet',
        args,
      );
      if (!isCurrent() || reachable == null) return;
      if (!reachable) {
        logs.add(
          '校园网认证成功，但目标 Wi-Fi 的公网探测未通过（路由=$_routeContext）',
          level: LogLevel.warn,
          source: 'app/wifi',
        );
        return;
      }
      final requested = await _android.invokeMethod<bool>(
        'requestWifiRevalidation',
        args,
      );
      if (isCurrent() && requested == true) {
        logs.add('已请求 Android 重新验证目标 Wi-Fi', source: 'app/wifi');
      }
    } on PlatformException catch (error) {
      if (isCurrent()) {
        logs.add(
          '目标 Wi-Fi 重新验证请求失败：${error.code}',
          level: LogLevel.warn,
          source: 'app/wifi',
        );
      }
    } on MissingPluginException {
      if (isCurrent()) {
        logs.add(
          '当前平台未提供 Wi-Fi 重新验证接口',
          level: LogLevel.warn,
          source: 'app/wifi',
        );
      }
    }
  }

  String _decorateError(String code, String message) {
    final hint = switch (code) {
      '102' =>
        '（已有在线会话：可先断开再登录。若反复出现，请确认原生库为 esurfing_c 1.2.1+，'
            '旧版本会把保存的 MAC 与另一块网卡的 IPv4 配对，服务端必然拒）',
      '105' => '（账号受限：到期/欠费/超流量，请勿反复重试）',
      '14' => '（无有效会话：请重新登录）',
      '1' => '（报文解析失败：可尝试切换 Windows/Android 模式）',
      _ => '',
    };
    return hint.isEmpty ? message : '$message$hint';
  }

  Future<void> logout() => _logout();

  Future<void> _logout({bool reconsiderWifi = true}) async {
    if (_loginInFlight || _logoutInFlight || _snapshot.isBusy) return;
    _logoutInFlight = true;
    final account = activeAccount;
    final ssid = targetSsid;
    final handle =
        _routeForSsid(ssid, previous: _sentWifiRoute)?.handle ??
        (_wifiSessionSsid == ssid ? _lastSessionWifiHandle : null);
    if (account != null && handle != null && ssid.isNotEmpty) {
      _wifiAutoLoginSuppression = (
        accountId: account.id,
        ssid: ssid,
        handle: handle,
      );
    }
    logs.add(
      '手动断开：账号=${account == null ? '无' : maskAccount(account.account)}；'
      '阶段=${_snapshot.phase.name}；角色=${_snapshot.isOnline ? '在线' : '未在线'}；'
      '网络绑定=$_routeContext',
      source: 'app/session',
    );
    _clearWifiWait();
    _clearWifiSession();
    _lastError = '';
    notifyListeners();
    try {
      final result = await _host.send('disconnect');
      if (result['ok'] != true) {
        _fail(
          '本地会话已关闭，但服务器注销失败：'
          '${result['errorMessage'] ?? result['errorCode'] ?? '未知错误'}',
          stage: '断开连接',
          source: 'app/session',
        );
        return;
      }

      logs.add('已断开连接', source: 'app/session');
    } catch (error) {
      _fail('断开失败：$error', stage: '断开连接', source: 'app/session');
    } finally {
      try {
        await _setAndroidService(false);
      } finally {
        _logoutInFlight = false;
        if (reconsiderWifi) _maybeAutoLoginOnWifi();
      }
    }
  }

  void _clearWifiSession() {
    _wifiSessionId++;
    _wifiSessionSsid = '';
    _sentWifiRoute = null;
    _lastSessionWifiHandle = null;
  }

  Future<void> startKeep() async {
    logs.add(
      '启动保活：${_keepConfigSummary()}；网络绑定=$_routeContext；'
      '当前状态=${_snapshot.phase.name}（保活运行=${_snapshot.keepRunning}）；'
      '账号=$_accountContext',
      source: 'app/keep',
    );
    try {
      final result = await _host.send('startKeep');
      if (!_keepServiceStarted) {
        await _setAndroidService(
          true,
          wifiLocation: _wifiSessionSsid.isNotEmpty,
        );
      }
      logs.add(
        '保活已启动（结果：running=${result['running'] ?? _snapshot.keepRunning}；'
        '状态=${_snapshot.phase.name}；账号=$_accountContext）',
        source: 'app/keep',
      );
    } catch (error) {
      _fail('保活启动失败：$error', stage: '启动保活', source: 'app/keep');
    }
  }

  Future<void> stopKeep() async {
    logs.add(
      '停止保活：当前状态=${_snapshot.phase.name}；'
      '保活运行=${_snapshot.keepRunning}；网络绑定=$_routeContext；'
      '账号=$_accountContext',
      source: 'app/keep',
    );
    try {
      final result = await _host.send('stopKeep');
      await _setAndroidService(false);
      logs.add(
        '保活已停止（结果：running=${result['running'] ?? false}；'
        '状态=${_snapshot.phase.name}）',
        source: 'app/keep',
      );
    } catch (error) {
      _fail('保活停止失败：$error', stage: '停止保活', source: 'app/keep');
    }
  }

  /// 前台服务只负责持有进程，真正保活在 SessionHost。
  Future<void> _setAndroidService(
    bool running, {
    bool wifiLocation = false,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      if (running) {
        final scoped = await _android.invokeMethod<bool>(
          'startSessionService',
          {'wifiLocation': wifiLocation},
        );
        _keepServiceStarted = true;
        if (wifiLocation && scoped != true) {
          logs.add(
            '未能在前台取得 Wi-Fi 识别权限；后台重连可能需要先打开应用。',
            level: LogLevel.warn,
            source: 'app/android',
          );
        }
      } else {
        _keepServiceStarted = false;
        await _android.invokeMethod<void>('stopSessionService');
      }
    } on PlatformException catch (error) {
      logs.add(
        '前台服务调用失败：${error.message}',
        level: LogLevel.warn,
        source: 'app/android',
      );
    } on MissingPluginException {
      // 非 Android 壳或测试环境。
    }
  }

  /// 保存/更新账号资料。返回 false 表示被在线会话或校验挡住，没有写入。
  Future<bool> saveAccount({
    String? id,
    required String account,
    required String password,
    String displayName = '',
    String server = '',
    int port = 0,
    String mscgip = '',
    int mode = EsfMode.auto,
    bool autoConnect = false,
    bool keepEnabled = true,
    double keepInterval = 0,
    bool preTerm = true,
    String wifiSsid = '',
    bool wifiAutoLogin = false,
    bool wifiConnectOnLogin = true,
  }) async {
    if (id != null && isAccountLocked(id)) {
      _fail('该账号正在使用中，请先断开连接再修改配置', stage: '修改账号', source: 'app/account');
      return false;
    }
    final existing = id == null
        ? null
        : _config.accounts.where((a) => a.id == id).firstOrNull;
    final profile = AccountProfile(
      id: existing?.id ?? DateTime.now().microsecondsSinceEpoch.toString(),
      account: account,
      displayName: displayName,
      server: server,
      port: port,
      mscgip: mscgip,
      mode: EsfMode.normalize(mode),
      autoConnect: autoConnect,
      keepEnabled: keepEnabled,
      keepInterval: keepInterval,
      preTerm: preTerm,
      wifiSsid: wifiSsid.trim(),
      wifiAutoLogin: wifiAutoLogin,
      wifiConnectOnLogin: wifiConnectOnLogin,
    );
    if (password.isNotEmpty) {
      await credentials.write(account, password);
    }

    final list = [..._config.accounts];
    final index = list.indexWhere((a) => a.id == profile.id);
    if (index >= 0) {
      list[index] = profile;
    } else {
      list.add(profile);
    }
    final nextConfig = _config.copyWith(
      accounts: list,
      activeAccountId: activeAccount?.id ?? profile.id,
    );
    await configRepository.save(nextConfig);
    _config = nextConfig;
    logs.add('已保存账号：${maskAccount(profile.account)}', source: 'app/account');
    _restartWifiWatch();
    notifyListeners();
    return true;
  }

  Future<void> deleteAccount(String id) async {
    if (isAccountLocked(id)) {
      _fail('该账号正在使用中，请先断开连接再删除', stage: '删除账号', source: 'app/account');
      return;
    }
    final target = _config.accounts.where((a) => a.id == id).firstOrNull;
    if (target == null) return;
    final list = _config.accounts.where((a) => a.id != id).toList();
    final nextConfig = _config.copyWith(
      accounts: list,
      activeAccountId: list.isEmpty
          ? ''
          : (_config.activeAccountId == id ? list.first.id : null),
    );
    await configRepository.save(nextConfig);
    _config = nextConfig;
    logs.add('已删除账号：${maskAccount(target.account)}', source: 'app/account');
    if (!list.any((profile) => profile.account == target.account)) {
      await credentials.delete(target.account);
    }
    _restartWifiWatch();
    notifyListeners();
  }

  /// 切换活动账号。已连接时会先断开（UI 会先弹确认）。
  Future<void> setActiveAccount(String id) async {
    if (_snapshot.isBusy || _loginInFlight) {
      _fail('操作进行中，请稍后再切换账号', stage: '切换账号', source: 'app/account');
      return;
    }
    if (_config.activeAccountId == id) return;
    if (_snapshot.isOnline) {
      await _logout(reconsiderWifi: false);
      if (_snapshot.isOnline || _snapshot.isBusy) return;
    }
    final nextConfig = _config.copyWith(activeAccountId: id);
    await configRepository.save(nextConfig);
    _config = nextConfig;
    // 换了账号就换了目标 Wi-Fi，允许在新目标上重新触发一次自动登录。
    _autoLoginSsidDone = '';
    _wifiAutoLoginSuppression = null;
    _restartWifiWatch();
    notifyListeners();
  }

  /// 主页选择只作为「本次登录」的模式覆盖，不写回账号配置。
  /// 优先级：主页覆盖 > 账号配置 > 平台默认。
  Future<void> setSessionMode(int mode) async {
    if (_snapshot.isBusy || _snapshot.isOnline) {
      _fail(
        _snapshot.isOnline ? '已连接，请先断开再修改客户端模式' : '连接进行中，请等本次操作结束后再切换客户端模式',
        stage: '切换客户端模式',
        source: 'app/account',
      );
      return;
    }
    final target = EsfMode.normalize(mode);
    final accountMode = EsfMode.normalize(activeAccount?.mode ?? EsfMode.auto);
    if (target == accountMode) {
      clearSessionMode();
      return;
    }
    if (_sessionMode == target) return;
    _sessionMode = target;
    logs.add('本次登录使用 ${EsfMode.label(target)}（不修改账号配置）', source: 'app/account');
    notifyListeners();
  }

  /// 取消主页覆盖，回落到账号自身的客户端模式。
  void clearSessionMode() {
    if (_sessionMode == null) return;
    if (_snapshot.isBusy || _snapshot.isOnline) {
      _fail('已连接，请先断开再修改客户端模式', stage: '切换客户端模式', source: 'app/account');
      return;
    }
    _sessionMode = null;
    logs.add(
      '已回落到账号的客户端模式：${EsfMode.label(sessionMode)}',
      source: 'app/account',
    );
    notifyListeners();
  }

  Future<void> updateUi(UiConfig ui) async {
    final nextConfig = _config.copyWith(ui: ui);
    await configRepository.save(nextConfig);
    _config = nextConfig;
    logs.minLevel = LogLevelX.parse(ui.logLevel, fallback: logs.minLevel);
    notifyListeners();
  }

  /// 切换日志页的显示级别并持久化到 `ui.logLevel`。
  Future<void> setLogLevel(LogLevel level) async {
    final previous = logs.minLevel;
    await updateUi(_config.ui.copyWith(logLevel: level.name));
    if (previous != level) {
      logs.add(
        '切换日志显示级别：${previous.label} → ${level.label}',
        source: 'app/logs',
      );
    }
  }

  void _onCoreLog(SessionLog log) {
    if (_disposed) return;
    final text = log.text.trimRight();
    if (text.isEmpty) return;
    final module = log.module.trim();
    logs.add(
      text,
      level: logLevelFromCore(log.level),
      source: 'core/${module.isEmpty ? 'core' : module}',
    );
  }

  void _onState(SessionSnapshot state) {
    if (_disposed) return;
    final previous = _snapshot;
    final keyChanged =
        previous.phase != state.phase ||
        previous.isOnline != state.isOnline ||
        previous.keepRunning != state.keepRunning ||
        previous.errorCode != state.errorCode ||
        previous.errorText != state.errorText ||
        previous.message != state.message;
    _snapshot = state;
    if (state.errorText.isNotEmpty) _lastError = state.errorText;
    if (keyChanged) {
      final level = switch (state.phase) {
        SessionPhase.error => LogLevel.error,
        SessionPhase.wifiWaiting => LogLevel.warn,
        SessionPhase.idle when previous.isOnline && !_logoutInFlight =>
          LogLevel.warn,
        _
            when state.errorText.isNotEmpty &&
                state.errorText != previous.errorText =>
          LogLevel.error,
        _ => LogLevel.info,
      };
      final reason = state.errorText.isNotEmpty
          ? state.errorText
          : (state.message.isEmpty ? '无' : state.message);
      final code = state.errorCode.isEmpty ? '' : '；错误码=${state.errorCode}';
      logs.add(
        '会话状态变化：${previous.phase.name}→${state.phase.name}'
        '（${previous.phase.label}→${state.phase.label}）；'
        'online=${previous.isOnline}→${state.isOnline}；'
        'keepRunning=${previous.keepRunning}→${state.keepRunning}；'
        '原因=$reason$code；账号=$_accountContext；路由=$_routeContext',
        level: level,
        source: 'app/state',
      );
    }
    notifyListeners();
  }

  void _onEvent(SessionEvent event) {
    if (_disposed) return;
    if (_structuredCoreLogs) return;
    if (event.text.isEmpty) return;
    final level = switch (event.kind) {
      EsfEventKind.error => LogLevel.error,
      EsfEventKind.block => LogLevel.warn,
      EsfEventKind.log ||
      EsfEventKind.banner ||
      EsfEventKind.step ||
      EsfEventKind.status => LogLevel.info,
      _ => LogLevel.info,
    };
    logs.add(
      '[${EsfEventKind.name(event.kind)}] ${event.text}',
      level: level,
      source: 'core/event',
    );
  }

  void _fail(String message, {String stage = '操作', String source = 'app'}) {
    if (_disposed) return;
    _lastError = message;
    logs.add(
      '$message（阶段：$stage；状态=${_snapshot.phase.name}；'
      '账号=$_accountContext）',
      level: LogLevel.error,
      source: source,
    );
    notifyListeners();
  }

  void clearError() {
    _lastError = '';
    notifyListeners();
  }

  Future<void> shutdown() => _shutdownFuture ??= _shutdown();

  Future<void> _shutdown() async {
    logs.add(
      '应用关闭：停止会话宿主（状态=${_snapshot.phase.name}；'
      '保活运行=${_snapshot.keepRunning}；账号=$_accountContext）',
      source: 'app/lifecycle',
    );
    _disposed = true;
    _wifiTimer?.cancel();
    await _wifiNetworkSubscription?.cancel();
    await _stateSubscription?.cancel();
    await _eventSubscription?.cancel();
    await _logSubscription?.cancel();
    await _host.dispose();
    logs.add('应用关闭：会话宿主已停止', source: 'app/lifecycle');
  }

  @override
  void dispose() {
    unawaited(shutdown());
    super.dispose();
  }
}
