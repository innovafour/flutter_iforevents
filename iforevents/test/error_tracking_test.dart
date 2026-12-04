import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:iforevents/iforevents.dart';
import 'package:package_info_plus/package_info_plus.dart';

class _Hit {
  _Hit(this.path, this.headers, this.body);
  final String path;
  final Map<String, String> headers;
  final Map<String, dynamic> body;
}

void main() {
  late HttpServer server;
  late String baseUrl;
  final hits = <_Hit>[];
  var status = 202;
  late Directory storageDir;
  final nativeCalls = <MethodCall>[];
  var pending = <Map<String, String>>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = null;
    storageDir = await Directory.systemTemp.createTemp(
      'iforevents_errors_test',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => storageDir.path,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('iforevents/errors'),
      (call) async {
        nativeCalls.add(call);
        if (call.method == 'pending') return pending;
        return null;
      },
    );
    PackageInfo.setMockInitialValues(
      appName: 'Shop',
      packageName: 'com.shop.app',
      version: '2.1.0',
      buildNumber: '45',
      buildSignature: '',
    );
    await GetStorage.init();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final raw = await utf8.decoder.bind(req).join();
      final headers = <String, String>{};
      req.headers.forEach((k, v) => headers[k] = v.join(','));
      hits.add(
        _Hit(
          req.uri.path,
          headers,
          raw.isEmpty ? {} : jsonDecode(raw) as Map<String, dynamic>,
        ),
      );
      req.response.statusCode = req.uri.path == '/v1/events/error'
          ? status
          : 202;
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        status == 429 ? '{"details":{"retry_after_seconds":30}}' : '{}',
      );
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
    await storageDir.delete(recursive: true);
  });

  setUp(() async {
    hits.clear();
    nativeCalls.clear();
    pending = [];
    status = 202;
    IforeventsErrors.resetForTests();
    await GetStorage().erase();
  });

  List<Map<String, dynamic>> errors() => hits
      .where((h) => h.path == '/v1/events/error')
      .map((h) => h.body)
      .toList();

  Future<void> settle() async {
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<IforeventsErrors> start([ErrorTrackingConfig? config]) =>
      IforeventsErrors.init(
        config ?? ErrorTrackingConfig(projectKey: 'pk_test', baseUrl: baseUrl),
        installHandlers: false,
      );

  test(
    'sends a caught error with its trace, scope, breadcrumbs and the default release',
    () async {
      final tracker = await start();
      tracker.setTag('plan', 'pro');
      tracker.setUser(email: 'ada@shop.example');
      tracker.addBreadcrumb(Breadcrumb(category: 'ui.tap', message: 'Pay'));
      late StackTrace stack;
      try {
        throw StateError('cart is empty');
      } catch (e, s) {
        stack = s;
        final id = await tracker.captureException(
          e,
          stackTrace: s,
          tags: {'step': 'pay'},
        );
        expect(id, matches(RegExp(r'^[0-9a-f-]{36}$')));
      }
      await settle();
      final ev = errors().single;
      expect(ev['release'], 'com.shop.app@2.1.0+45');
      expect(ev['platform'], 'dart');
      expect(ev['level'], 'error');
      expect(ev['tags'], {'plan': 'pro', 'step': 'pay'});
      expect(ev['user'], {'email': 'ada@shop.example'});
      expect(ev['session_id'], tracker.sessionId);
      expect(ev['contexts']['app'], {
        'identifier': 'com.shop.app',
        'name': 'Shop',
        'version': '2.1.0',
        'build': '45',
      });
      expect(ev['breadcrumbs'][0], containsPair('message', 'Pay'));
      final ex = (ev['exception'] as List).single as Map;
      expect(ex['type'], 'StateError');
      expect(ex['value'], 'Bad state: cart is empty');
      expect(ex['mechanism'], {'type': 'generic', 'handled': true});
      expect(
        (ex['stacktrace']['frames'] as List).last['abs_path'],
        contains('error_tracking_test.dart'),
      );
      expect(stack, isNotNull);
      final session = hits.firstWhere(
        (h) => h.path == '/v1/events/error/session',
      );
      expect(session.body, {
        'session_id': tracker.sessionId,
        'release': 'com.shop.app@2.1.0+45',
        'environment': 'production',
        'platform': 'dart',
      });
      expect(
        hits
            .firstWhere((h) => h.path == '/v1/events/error')
            .headers['x-project-key'],
        'pk_test',
      );
    },
  );

  test(
    'drops duplicates, ignored and sampled errors and keeps to the budget',
    () async {
      final tracker = await start(
        ErrorTrackingConfig(
          projectKey: 'pk_test',
          baseUrl: baseUrl,
          ignoreErrors: ['RenderFlex overflowed'],
          maxEventsPerMinute: 3,
        ),
      );
      final same = Exception('same');
      await tracker.captureException(same);
      await tracker.captureException(same);
      await tracker.captureException(Exception('loop'));
      await tracker.captureException(Exception('loop'));
      await tracker.captureException(
        FlutterError('A RenderFlex overflowed by 20 pixels'),
      );
      await tracker.captureMessage('m1');
      await tracker.captureMessage('m2');
      await settle();
      expect(
        errors().map((e) => e['exception']?[0]?['value'] ?? e['message']),
        ['same', 'loop', 'm1'],
      );
    },
  );

  test('lets beforeSend change or drop events', () async {
    final tracker = await start(
      ErrorTrackingConfig(
        projectKey: 'pk_test',
        baseUrl: baseUrl,
        beforeSend: (event, error) => error.toString().contains('secret')
            ? null
            : {
                ...event,
                'tags': {'scrubbed': 'yes'},
              },
      ),
    );
    await tracker.captureException(Exception('secret token'));
    await tracker.captureException(Exception('shown'));
    await settle();
    expect(errors().single['tags'], {'scrubbed': 'yes'});
  });

  test(
    'keeps errors that failed to send and sends them on the next launch',
    () async {
      status = 503;
      var tracker = await start();
      await tracker.captureException(Exception('offline'));
      await settle();
      expect(
        GetStorage().read<List<dynamic>>('iforevents_error_queue'),
        hasLength(1),
      );
      status = 202;
      hits.clear();
      IforeventsErrors.resetForTests();
      tracker = await start();
      await settle();
      expect(errors().single['exception'][0]['value'], 'offline');
      expect(
        GetStorage().read<List<dynamic>>('iforevents_error_queue'),
        isNull,
      );
    },
  );

  test('backs off after a 429 and sends nothing while disabled', () async {
    status = 429;
    final tracker = await start();
    await tracker.captureException(Exception('a'));
    await tracker.captureException(Exception('b'));
    await settle();
    expect(errors(), hasLength(1));
    tracker.setEnabled(false);
    expect(await tracker.captureException(Exception('c')), isNull);
  });

  test(
    'sends native crashes from the last launch and deletes them once accepted',
    () async {
      pending = [
        {
          'id': 'crash-1',
          'json': jsonEncode({
            'timestamp': '2026-12-04T10:00:00Z',
            'platform': 'java',
            'level': 'fatal',
            'release': 'com.shop.app@2.1.0+44',
            'session_id': 'previous-launch',
            'user': {'id': 'user-9'},
            'exception': [
              {
                'type': 'java.lang.IllegalStateException',
                'value': 'boom',
                'mechanism': {
                  'type': 'UncaughtExceptionHandler',
                  'handled': false,
                },
                'stacktrace': {
                  'frames': [
                    {
                      'module': 'com.shop.app.MainActivity',
                      'function': 'onCreate',
                      'filename': 'MainActivity.kt',
                      'lineno': 12,
                    },
                  ],
                },
              },
            ],
            'contexts': {
              'os': {'name': 'Android', 'version': '15'},
            },
          }),
        },
      ];
      final tracker = await start();
      await settle();
      final ev = errors().single;
      expect(ev['release'], 'com.shop.app@2.1.0+44');
      expect(ev['session_id'], 'previous-launch');
      expect(ev['contexts']['os'], {'name': 'Android', 'version': '15'});
      expect(ev['contexts']['app'], isNotNull);
      expect(ev['sdk'], {
        'name': 'iforevents.flutter',
        'version': iforeventsLibraryVersion,
      });
      expect(
        hits
            .firstWhere((h) => h.path == '/v1/events/error')
            .headers['x-user-id'],
        'user-9',
      );
      final install = nativeCalls.firstWhere((c) => c.method == 'install');
      expect(install.arguments, containsPair('session_id', tracker.sessionId));
      expect(
        install.arguments,
        containsPair('release', 'com.shop.app@2.1.0+45'),
      );
      expect(nativeCalls.where((c) => c.method == 'delete').single.arguments, {
        'id': 'crash-1',
      });
    },
  );

  test(
    'captures Flutter and platform dispatcher errors and keeps the previous handlers',
    () async {
      final seen = <FlutterErrorDetails>[];
      final previous = FlutterError.onError;
      FlutterError.onError = seen.add;
      try {
        await IforeventsErrors.init(
          ErrorTrackingConfig(
            projectKey: 'pk_test',
            baseUrl: baseUrl,
            captureIsolateErrors: false,
          ),
        );
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: Exception('layout broke'),
            stack: StackTrace.current,
            library: 'rendering',
          ),
        );
        FlutterError.reportError(
          FlutterErrorDetails(exception: Exception('quiet'), silent: true),
        );
        final handled = PlatformDispatcher.instance.onError!(
          ArgumentError('bad input'),
          StackTrace.current,
        );
        expect(handled, isTrue);
        await settle();
        expect(seen.map((d) => d.exception.toString()), [
          'Exception: layout broke',
          'Exception: quiet',
        ]);
        final events = errors();
        expect(events.map((e) => e['exception'][0]['mechanism']), [
          {'type': 'FlutterError', 'handled': false},
          {'type': 'PlatformDispatcher.onError', 'handled': false},
        ]);
        expect(events[0]['extra'], {'library': 'rendering'});
      } finally {
        FlutterError.onError = previous;
        PlatformDispatcher.instance.onError = null;
      }
    },
  );

  test('records analytics calls and Dio requests as breadcrumbs', () async {
    final tracker = await start();
    final dio = Dio(BaseOptions(baseUrl: baseUrl, validateStatus: (_) => true))
      ..interceptors.add(IforeventsDioBreadcrumbs());
    await dio.get<dynamic>('/api/cart', queryParameters: {'token': 'secret'});
    tracker.addBreadcrumb(
      Breadcrumb(category: 'track', message: 'checkout_started'),
    );
    await tracker.captureMessage(
      'after the request',
      level: ErrorLevel.warning,
    );
    await settle();
    final crumbs = (errors().single['breadcrumbs'] as List).cast<Map>();
    expect(crumbs[0]['message'], 'GET $baseUrl/api/cart [202]');
    expect(crumbs[0]['data'], containsPair('status_code', 202));
    expect(crumbs.toString(), isNot(contains('secret')));
    expect(errors().single['level'], 'warning');
  });
}
