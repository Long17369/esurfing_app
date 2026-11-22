// This target is never used by production main and never reads stored accounts.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:esurfing_app/src/data/config_repository.dart';
import 'package:esurfing_app/src/data/credential_store.dart';
import 'package:esurfing_app/src/data/log_repository.dart';
import 'package:esurfing_app/src/ffi/esf_models.dart';
import 'package:esurfing_app/src/ffi/esf_types.dart';
import 'package:esurfing_app/src/platform/android_shell.dart';
import 'package:esurfing_app/src/platform/wifi_shell.dart';
import 'package:esurfing_app/src/state/app_controller.dart';
import 'package:esurfing_app/src/state/host_client.dart';
import 'package:esurfing_app/src/state/wifi_rules.dart';

import 'android_loopback_fixture.dart';

const _check = MethodChannel('esurfing/session-check');
const _android = MethodChannel('esurfing/android');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: _SessionCheck()));
}

class _SessionCheck extends StatefulWidget {
  const _SessionCheck();

  @override
  State<_SessionCheck> createState() => _SessionCheckState();
}

class _SessionCheckState extends State<_SessionCheck>
    with WidgetsBindingObserver {
  final _host = HostClient();
  final _logs = LogRepository();
  final _identity = DateTime.now().microsecondsSinceEpoch.toString();
  final _counts = <String, int>{};
  final _history = <String>[];
  late final StreamSubscription<void> _removalEvents;
  HttpServer? _server;
  Timer? _reporter;
  String _phase = 'starting';
  String _error = '';
  bool _running = false;
  bool _disposed = false;
  int _destroyCalls = 0;
  String _version = '';
  String _logCheck = '';
  Map<String, Object?>? _wifiLoginCheck;

  @override
  void initState() {
    super.initState();
    _removalEvents = AndroidShell.backgroundUiRemoved.listen(
      (_) => _destroyCalls++,
    );
    WidgetsBinding.instance.addObserver(this);
    _check.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'permission':
          await AndroidShell.requestNotificationPermission();
        case 'wifiPermission':
          await _android.invokeMethod<bool>('requestWifiPermission');
        case 'stop':
          _reporter?.cancel();
          await _host.dispose();
          await _android.invokeMethod<void>('stopSessionService');
          await _server?.close(force: true);
          _disposed = true;
          _running = false;
          _phase = 'disposed';
        case 'status':
          break;
        case 'hideOnly':
          await AndroidShell.setBackgroundUiSettings(true, 0);
        case 'destroyOnly':
          await AndroidShell.setBackgroundUiSettings(false, 1);
        case 'showRecents':
          await AndroidShell.setBackgroundUiSettings(false, 0);
        case 'readLogs':
          await _checkLogs(export: false);
          return;
        case 'exportLogs':
          await _checkLogs(export: true);
          return;
        case 'wifiLoginCheck':
          await _checkWifiLogin();
          return;
        default:
          throw StateError('Unknown isolated command ${call.method}');
      }
      await _report();
    });
    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      await AndroidShell.setBackgroundUiSettings(false, 1);
      await _logs.init();
      _logs.add('isolated-log-$_identity');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        final path = request.uri.path;
        _counts.update(path, (n) => n + 1, ifAbsent: () => 1);
        request.response.headers.set('Error-Code', '0');
        if (body == 'tarce log algo auto compstr null value') {
          request.response.add(base64Decode(loopbackLibrary));
        } else if (path.endsWith('ticket.cgi')) {
          request.response.write(loopbackTicket);
        }
        // Empty auth/keep/term bodies are valid with Error-Code: 0.
        await request.response.close();
      });
      await _host.start();
      final version = await _host.send('version');
      _version = '${version['version']}';
      if (version['compatibilityError'] != null) {
        throw StateError('${version['compatibilityError']}');
      }
      final connected = await _host.send(
        'connect',
        SessionParams(
          account: 'isolated-loopback-user',
          password: 'isolated-not-a-real-password',
          clientId: 'isolated-session-check',
          server: '127.0.0.1',
          port: server.port,
          mode: EsfMode.android,
          mac: '02:00:00:17:36:90',
          preTerm: false,
          keepInterval: 1,
        ).toMap(),
      );
      if (connected['ok'] != true) throw StateError('$connected');
      await _host.send('startKeep');
      await _android.invokeMethod<void>('startSessionService');
      _phase = 'keeping';
      _reporter = Timer.periodic(
        const Duration(seconds: 1),
        (_) => unawaited(_report()),
      );
      await _report();
    } catch (error) {
      _error = '$error';
      _phase = 'error';
      await _report();
    }
  }

  Future<void> _report() async {
    if (!_disposed && _phase == 'keeping') {
      _running = (await _host.send('keepRunning'))['running'] == true;
      await _android.invokeMethod<void>('updateNotification', {
        'text': 'Isolated native keep check',
      });
    }
    await _check.invokeMethod<void>(
      'evidence',
      jsonEncode({
        'host': _identity,
        'version': _version,
        'phase': _phase,
        'nativeKeepRunning': _running,
        'destroyCalls': _destroyCalls,
        'lifecycle': _history,
        'requests': _counts,
        'error': _error,
        'logCheck': _logCheck,
        'wifiLoginCheck': _wifiLoginCheck,
        'logPath': _logs.logFilePath,
      }),
    );
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _history.add(state.name);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_removalEvents.cancel());
    _reporter?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Isolated Android session check')),
    body: Column(
      children: [
        Text('$_phase\nhost=$_identity\nnative=$_running\n$_error\n$_logCheck'),
        TextButton(
          onPressed: () => _checkLogs(export: false),
          child: const Text('Check log history'),
        ),
        TextButton(
          onPressed: () => _checkLogs(export: true),
          child: const Text('Export test logs'),
        ),
      ],
    ),
  );

  Future<void> _checkLogs({required bool export}) async {
    try {
      if (export) {
        final saved = await _logs.withDocumentExport(
          (file, _) => AndroidShell.exportLogDocument(
            file.path,
            'esurfing-session-check-$_identity.txt',
          ),
        );
        _logCheck = saved ? 'saved' : 'cancelled';
      } else {
        final page = await _logs.readHistoryPage(0);
        _logCheck = page.entries.map((entry) => entry.message).join(',');
      }
    } catch (error) {
      _logCheck = 'error: $error';
    }
    await _report();
  }

  Future<void> _checkWifiLogin() async {
    final status = await WifiShell.status();
    final initial = await WifiShell.networkSnapshot();
    final route = selectWifiRoute(initial, status.ssid);
    final host = _RouteCheckHost();
    final evidence = <String, Object?>{
      'ssidKnown': status.ssid.isNotEmpty,
      'permissionGranted': initial.permissionGranted,
      'hasMatchingLink':
          status.ssid.isNotEmpty &&
          initial.networks.any((network) => network.ssid == status.ssid),
      'hasReadyIpv4Link': initial.networks.any((network) => network.ready),
      'initialRouteReady': route != null,
    };
    if (status.ssid.isNotEmpty) {
      final dir = await Directory.systemTemp.createTemp('wifi-login-check-');
      try {
        final repository = await ConfigRepository.open(directory: dir);
        await repository.save(
          AppConfig(
            clientId: 'isolated-route-check',
            activeAccountId: 'isolated',
            accounts: [
              AccountProfile(
                id: 'isolated',
                account: 'isolated-wifi-check',
                wifiSsid: status.ssid,
                keepEnabled: false,
              ),
            ],
          ),
        );
        final controller = AppController(
          configRepository: repository,
          credentials: _RouteCheckCredentials(),
          logs: _RouteCheckLogs(),
          host: host,
          // Delay event delivery so only the direct snapshot can provide the
          // actual device route during this simulated first click.
          wifiEvents: const Stream<WifiNetworkSnapshot>.empty(),
        );
        try {
          await controller.initialize();
          await controller.loginWithWifi();
          evidence['connects'] = host.connects;
          evidence['sameWifiRoute'] =
              route != null && host.route?.sameRoute(route) == true;
          evidence['waiting'] = controller.waitingForWifi;
        } finally {
          await controller.shutdown();
          controller.dispose();
        }
      } finally {
        await dir.delete(recursive: true);
      }
    }
    _wifiLoginCheck = evidence;
    await _report();
  }
}

class _RouteCheckCredentials extends CredentialStore {
  @override
  Future<String?> read(String account) async => 'not-a-real-password';
}

class _RouteCheckLogs extends LogRepository {
  @override
  Future<void> init() async {}
}

class _RouteCheckHost extends HostClient {
  int connects = 0;
  SessionWifiRoute? route;

  @override
  Future<void> start() async {}

  @override
  Future<Map<String, Object?>> send(
    String type, [
    Map<String, Object?> payload = const {},
  ]) async {
    if (type == 'version') return {'version': 'isolated', 'wifiRecovery': true};
    if (type == 'connect') {
      connects++;
      route = SessionParams.fromMap(payload).wifiRoute;
      // Stop at the authentication boundary; never contact this Wi-Fi.
      return {'ok': false, 'errorMessage': 'isolated route captured'};
    }
    return {};
  }
}
