import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:iforevents/iforevents.dart';
import 'package:iforevents/models/iforevents_api_config.dart';

/// A Dio transport that answers from a script: a status code, or an
/// exception to throw (a lost connection, a failed host lookup).
class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.script);

  /// Each request takes the next answer; the last one repeats.
  final List<Object> script;
  final List<RequestOptions> requests = [];
  final List<Map<String, dynamic>> bodies = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (requestStream != null) {
      final raw = await utf8.decoder
          .bind(requestStream.map((b) => b.toList()))
          .join();
      bodies.add(raw.isEmpty ? {} : jsonDecode(raw) as Map<String, dynamic>);
    } else {
      bodies.add(Map<String, dynamic>.from(options.data as Map? ?? {}));
    }
    final answer =
        script[requests.length - 1 < script.length
            ? requests.length - 1
            : script.length - 1];
    if (answer is int) {
      return ResponseBody.fromString(
        answer == 502 ? '<html>Bad Gateway</html>' : '{"status":"ok"}',
        answer,
        headers: {
          Headers.contentTypeHeader: [
            answer == 502 ? 'text/html' : Headers.jsonContentType,
          ],
        },
      );
    }
    if (answer is DioException Function(RequestOptions)) throw answer(options);
    throw answer;
  }

  @override
  void close({bool force = false}) {}
}

DioException _connectionError(RequestOptions options) =>
    DioException.connectionError(
      requestOptions: options,
      reason: "Failed host lookup: 'api.iforevents.com'",
    );

void main() {
  late Directory storageDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    storageDir = await Directory.systemTemp.createTemp('iforevents_timer');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => storageDir.path,
        );
    await GetStorage.init();
  });

  tearDownAll(() async {
    await storageDir.delete(recursive: true);
  });

  setUp(() async {
    IForeventsAPIIntegration.resetSingleton();
    await GetStorage().erase();
  });

  tearDown(IForeventsAPIIntegration.resetSingleton);

  IForeventsAPIIntegration build(
    _FakeAdapter adapter, {
    bool throwOnError = false,
    int batchIntervalMs = 40,
  }) {
    return IForeventsAPIIntegration(
      config: IForeventsAPIConfig(
        projectKey: 'pk_test',
        baseUrl: 'https://api.iforevents.test',
        batchSize: 20,
        batchIntervalMs: batchIntervalMs,
        maxRetries: 1,
        retryDelayMs: 1,
        throwOnError: throwOnError,
      ),
      dio: Dio()..httpClientAdapter = adapter,
    );
  }

  Future<void> wait(Duration d) => Future<void>.delayed(d);

  for (final throwOnError in [false, true]) {
    test('a 502 or a lost connection in a timer batch never reaches the zone '
        '(throwOnError: $throwOnError)', () async {
      // 502, then a failed host lookup, on every request and retry.
      final adapter = _FakeAdapter([502, _connectionError]);
      final zoneErrors = <Object>[];
      late IForeventsAPIIntegration integration;

      // The zone stands in for PlatformDispatcher.onError: in 0.2.1 the
      // timer's unawaited send threw here and Crashlytics filed it as a
      // fatal crash.
      await runZonedGuarded(() async {
        integration = build(adapter, throwOnError: throwOnError);
        await integration.init();
        // Below the batch size: only the timer sends these.
        await integration.track(event: const TrackEvent(eventName: 'a'));
        await integration.track(event: const TrackEvent(eventName: 'b'));
        await wait(const Duration(milliseconds: 400));
        // Stop the timer and let a send in flight finish.
        integration.dispose();
        await wait(const Duration(milliseconds: 100));
      }, (error, stack) => zoneErrors.add(error));

      expect(zoneErrors, isEmpty);
      // The timer did send (and fail) several times...
      expect(adapter.requests.length, greaterThanOrEqualTo(3));
      expect(
        adapter.requests.every((r) => r.path.endsWith('/events/batch')),
        isTrue,
      );
      // ...and the events are still queued, in order.
      expect(integration.queuedEventsCount, 2);
      expect((adapter.bodies.last['events'] as List).map((e) => e['name']), [
        'a',
        'b',
      ]);
    });
  }

  test('the timer sends a partial batch once the API is back', () async {
    final adapter = _FakeAdapter([502, 502, 202]);
    final integration = build(adapter);
    await integration.init();
    await integration.track(event: const TrackEvent(eventName: 'a'));
    await wait(const Duration(milliseconds: 400));
    expect(integration.queuedEventsCount, 0);
    expect((adapter.bodies.last['events'] as List).single['name'], 'a');
  });

  test('flush keeps the events and throws only with throwOnError', () async {
    final adapter = _FakeAdapter([_connectionError]);
    var integration = build(adapter, batchIntervalMs: 3600000);
    await integration.init();
    await integration.track(event: const TrackEvent(eventName: 'a'));
    await integration.flush(); // does not throw
    expect(integration.queuedEventsCount, 1);

    IForeventsAPIIntegration.resetSingleton();
    integration = build(adapter, throwOnError: true, batchIntervalMs: 3600000);
    await integration.init();
    await integration.track(event: const TrackEvent(eventName: 'b'));
    await expectLater(
      integration.flush(),
      throwsA(isA<IForeventsAPIException>()),
    );
    expect(integration.queuedEventsCount, 1);
  });

  test('track with throwOnError surfaces a failed full batch to the caller '
      'and keeps it queued', () async {
    final adapter = _FakeAdapter([502]);
    IForeventsAPIIntegration.resetSingleton();
    final integration = IForeventsAPIIntegration(
      config: const IForeventsAPIConfig(
        projectKey: 'pk_test',
        baseUrl: 'https://api.iforevents.test',
        batchSize: 2,
        batchIntervalMs: 3600000,
        enableRetry: false,
        throwOnError: true,
      ),
      dio: Dio()..httpClientAdapter = adapter,
    );
    await integration.init();
    await integration.track(event: const TrackEvent(eventName: 'a'));
    await expectLater(
      integration.track(event: const TrackEvent(eventName: 'b')),
      throwsA(
        isA<IForeventsAPIException>().having(
          (e) => e.statusCode,
          'status',
          502,
        ),
      ),
    );
    expect(integration.queuedEventsCount, 2);
  });

  test('reset completes when the flush fails, and the queued events keep '
      'the previous user', () async {
    final adapter = _FakeAdapter([_connectionError]);
    final integration = build(adapter, batchIntervalMs: 3600000);
    await integration.init();
    await integration.identify(
      event: const IdentifyEvent(customID: 'user-1', properties: {}),
    );
    final oldAnon = integration.anonymousId;
    await integration.track(event: const TrackEvent(eventName: 'before'));

    await integration.reset();
    // 0.2.1 aborted the reset here: the next user kept user-1's id.
    expect(integration.userId, startsWith('anon_'));
    expect(integration.isIdentified, isFalse);
    expect(integration.queuedEventsCount, 1);

    await integration.track(event: const TrackEvent(eventName: 'after'));
    adapter.script
      ..clear()
      ..add(202);
    adapter.requests.clear();
    adapter.bodies.clear();
    await integration.flush();

    expect(adapter.requests, hasLength(2));
    expect(adapter.requests[0].headers['X-User-Id'], 'user-1');
    expect(adapter.bodies[0]['anonymous_id'], oldAnon);
    expect((adapter.bodies[0]['events'] as List).single['name'], 'before');
    expect(adapter.requests[1].headers['X-User-Id'], integration.userId);
    expect(adapter.bodies[1]['anonymous_id'], integration.anonymousId);
    expect((adapter.bodies[1]['events'] as List).single['name'], 'after');
    expect(integration.queuedEventsCount, 0);
  });

  test('every SDK request is marked as internal', () async {
    final adapter = _FakeAdapter([202]);
    final integration = build(adapter, batchIntervalMs: 3600000);
    await integration.init();
    await integration.track(event: const TrackEvent(eventName: 'a'));
    await integration.flush();
    expect(adapter.requests.single.extra[iforeventsInternalRequestKey], isTrue);
  });
}
