import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get_storage/get_storage.dart';
import 'package:iforevents/crash/isolate_errors_stub.dart'
    if (dart.library.io) 'package:iforevents/crash/isolate_errors_io.dart';
import 'package:iforevents/crash/stack_trace_parser.dart';
import 'package:iforevents/integration/iforevents.dart';
import 'package:iforevents/models/errors.dart';
import 'package:iforevents/iforevents.dart' show Iforevents;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:uuid/uuid.dart';

/// Severity of an error event.
enum ErrorLevel { fatal, error, warning, info, debug }

/// Something that happened before an error: a screen, a tap, a request,
/// a tracked event.
class Breadcrumb {
  Breadcrumb({
    this.message,
    this.category,
    this.type,
    this.level,
    this.data,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now().toUtc();

  final String? message;

  /// `navigation`, `http`, `track`, `ui.tap`, `console`, ... free-form.
  final String? category;

  /// `default`, `navigation`, `http`, `user`, `debug`, `error`.
  final String? type;
  final ErrorLevel? level;
  final Map<String, dynamic>? data;
  final DateTime timestamp;

  Map<String, dynamic> toJson() => {
    'timestamp': timestamp.toIso8601String(),
    'message': ?message,
    'category': ?category,
    'type': ?type,
    if (level != null) 'level': level!.name,
    if (data != null && data!.isNotEmpty) 'data': data,
  };
}

/// Configuration of error tracking.
class ErrorTrackingConfig {
  const ErrorTrackingConfig({
    required this.projectKey,
    this.baseUrl = 'https://api.iforevents.com',
    this.release,
    this.dist,
    this.environment = 'production',
    this.sampleRate = 1.0,
    this.maxBreadcrumbs = 50,
    this.maxEventsPerMinute = 30,
    this.captureFlutterErrors = true,
    this.capturePlatformErrors = true,
    this.captureIsolateErrors = true,
    this.captureNativeCrashes = true,
    this.reportSilentFlutterErrors = false,
    this.ignoreErrors = const [],
    this.beforeSend,
    this.enableLogging = false,
    this.enabled = true,
    this.ignoreSdkErrors = true,
    this.scrubber,
  });

  /// Whether sending starts on [IforeventsErrors.init]. With false the
  /// handlers are installed but nothing leaves the device (no session, no
  /// queued errors, no pending native crashes, no new errors) until
  /// [IforeventsErrors.setEnabled] is called with true, for example once
  /// the user has given consent.
  final bool enabled;

  /// Drop the SDK's own delivery failures ([IForeventsAPIException] and
  /// errors of its own requests) instead of reporting them as issues of
  /// the app; they are kept as a warning breadcrumb.
  final bool ignoreSdkErrors;

  /// Rewrites every text of an event before [beforeSend]: the message, the
  /// exception values, breadcrumb messages and data, and extra. Use it to
  /// mask emails, document numbers or tokens:
  /// `scrubber: (text) => text.replaceAll(RegExp(r'\d{6,}'), '[number]')`.
  final String Function(String text)? scrubber;

  /// Public project write key (the same one analytics uses).
  final String projectKey;
  final String baseUrl;

  /// The build. Default `<package name>@<version>+<build number>`, the
  /// value to upload symbols and obfuscation maps with.
  final String? release;
  final String? dist;
  final String environment;

  /// Share of errors sent, 0 to 1.
  final double sampleRate;

  /// Breadcrumbs kept and sent with each error (at most 100).
  final int maxBreadcrumbs;

  /// Errors sent per minute at most; the rest are dropped.
  final int maxEventsPerMinute;

  /// `FlutterError.onError`: errors in build, layout and paint.
  final bool captureFlutterErrors;

  /// `PlatformDispatcher.onError`: uncaught errors of the root isolate.
  final bool capturePlatformErrors;

  /// Errors of the root isolate reported through an error listener.
  final bool captureIsolateErrors;

  /// Android (JVM) and iOS (signals, NSException) crashes, sent on the next
  /// launch.
  final bool captureNativeCrashes;

  /// Also send Flutter errors marked silent (image loading, ...).
  final bool reportSilentFlutterErrors;

  /// Errors whose `Type: message` contains one of these strings are dropped.
  final List<Pattern> ignoreErrors;

  /// Change or drop (return null) an event before it is sent.
  final FutureOr<Map<String, dynamic>?> Function(
    Map<String, dynamic> event,
    Object? error,
  )?
  beforeSend;

  final bool enableLogging;
}

/// Error tracking for Flutter apps: Dart errors from Flutter, the platform
/// dispatcher and zones, native Android and iOS crashes (sent on the next
/// launch), breadcrumbs, and a session per launch for crash-free rates.
/// Events go to `/v1/events/error` and show up on the Errors page.
///
/// ```dart
/// await iforevents.init(integrations: [IForeventsAPIIntegration(config: apiConfig)]);
/// await IforeventsErrors.init(ErrorTrackingConfig(projectKey: 'pk_...'));
/// runApp(const MyApp());
/// ```
class IforeventsErrors {
  IforeventsErrors._(this.config, this._dio, this._storage);

  static IforeventsErrors? _instance;

  /// The running instance, or null before [init].
  static IforeventsErrors? get instance => _instance;

  static const MethodChannel _channel = MethodChannel('iforevents/errors');
  static const String _queueKey = 'iforevents_error_queue';
  static const int _maxQueued = 30;

  final ErrorTrackingConfig config;
  final Dio _dio;
  final GetStorage? _storage;

  final List<Breadcrumb> _breadcrumbs = [];
  final Map<String, String> _tags = {};
  final Map<String, dynamic> _extra = {};
  final Map<String, Map<String, dynamic>> _contexts = {};
  Map<String, String>? _user;
  late String _release;
  late final String sessionId = const Uuid().v4();
  final List<DateTime> _sent = [];
  DateTime _blockedUntil = DateTime.fromMillisecondsSinceEpoch(0);
  String? _lastSignature;
  DateTime? _lastSignatureAt;
  final Expando<bool> _seen = Expando('iforevents_seen');
  final Set<Future<void>> _pending = {};
  late bool _enabled = config.enabled;
  bool _sessionSent = false;
  bool _sessionStarting = false;
  bool _sendingQueued = false;
  bool _sendingNative = false;
  bool _nativeInstalled = false;

  /// The release events carry.
  String get release => _release;

  /// Starts error tracking. Call it once, after `Iforevents.init` so the
  /// session carries the analytics user id, and before `runApp`.
  static Future<IforeventsErrors> init(
    ErrorTrackingConfig config, {
    @visibleForTesting Dio? dio,
    @visibleForTesting bool installHandlers = true,
    @visibleForTesting GetStorage? storage,
  }) async {
    if (_instance != null) return _instance!;
    final client = Dio(
      BaseOptions(
        baseUrl: config.baseUrl.replaceAll(RegExp(r'/+$'), ''),
        connectTimeout: const Duration(seconds: 10),
        sendTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 10),
        validateStatus: (_) => true,
      ),
    );
    final tracker = IforeventsErrors._(
      config,
      dio ?? client,
      storage ?? _openStorage(),
    );
    _instance = tracker;
    await tracker._setUp(installHandlers);
    return tracker;
  }

  /// Forgets the instance (tests).
  @visibleForTesting
  static void resetForTests() {
    _instance = null;
  }

  static GetStorage? _openStorage() {
    try {
      return GetStorage();
    } catch (_) {
      return null;
    }
  }

  Future<void> _setUp(bool installHandlers) async {
    _release = config.release ?? await _defaultRelease();
    _contexts.addAll(await _deviceContexts());
    if (installHandlers) _installHandlers();
    if (config.captureNativeCrashes && !kIsWeb) {
      // Native handlers only write crashes to disk; sending them waits
      // for _resume, like everything else.
      unawaited(_installNative().then((_) => _enabled ? _sendNative() : null));
    }
    if (_enabled) _resume(withNative: false);
  }

  /// Starts what was waiting for sending to be enabled: the session (once
  /// per launch), the offline queue and the pending native crashes.
  void _resume({bool withNative = true}) {
    if (!_sessionSent) unawaited(_startSession());
    unawaited(_sendQueued());
    if (withNative && _nativeInstalled) unawaited(_sendNative());
  }

  // --- scope ------------------------------------------------------------------

  void addBreadcrumb(Breadcrumb breadcrumb) {
    if (!_enabled) return;
    _breadcrumbs.add(breadcrumb);
    final max = config.maxBreadcrumbs.clamp(0, 100);
    if (_breadcrumbs.length > max) {
      _breadcrumbs.removeRange(0, _breadcrumbs.length - max);
    }
  }

  void clearBreadcrumbs() => _breadcrumbs.clear();

  void setTag(String key, String value) => _tags[key] = value;

  void setExtra(String key, Object? value) => _extra[key] = value;

  /// A named context (`app`, `device`, or your own); null removes it.
  void setContext(String name, Map<String, dynamic>? context) {
    if (context == null) {
      _contexts.remove(name);
    } else {
      _contexts[name] = Map.of(context);
    }
  }

  /// The user beyond the analytics id (email, username); null forgets it.
  void setUser({String? id, String? email, String? username}) {
    final user = {'id': ?id, 'email': ?email, 'username': ?username};
    _user = user.isEmpty ? null : user;
    _updateNative();
  }

  /// Stops (false) or resumes capturing and sending, for example until
  /// consent. While disabled nothing is captured or sent; queued errors and
  /// native crashes stay on the device. Enabling starts the session if it
  /// was not sent yet and sends what is pending.
  void setEnabled(bool enabled) {
    final was = _enabled;
    _enabled = enabled;
    if (enabled && !was) _resume();
  }

  bool get isEnabled => _enabled;

  // --- capture ------------------------------------------------------------------

  /// Sends an error you caught. Returns the event id, or null when it was
  /// dropped (disabled, sampled, ignored, duplicate, over the budget).
  Future<String?> captureException(
    Object error, {
    StackTrace? stackTrace,
    ErrorLevel level = ErrorLevel.error,
    bool handled = true,
    String mechanism = 'generic',
    Map<String, String>? tags,
    Map<String, dynamic>? extra,
    List<String>? fingerprint,
  }) async {
    if (!_enabled) return null;
    // Called from error handlers nobody awaits: this must never throw.
    try {
      if (config.ignoreSdkErrors && _isSdkError(error)) {
        addBreadcrumb(
          Breadcrumb(
            type: 'error',
            category: 'iforevents',
            level: ErrorLevel.warning,
            message: 'iforevents delivery failed: ${_describe(error)}',
          ),
        );
        return null;
      }
      if (_isTrackable(error)) {
        if (_seen[error] == true) return null;
        _seen[error] = true;
      }
      final trace = parseStackTrace(
        stackTrace ?? (error is Error ? error.stackTrace : null),
      );
      final event = _baseEvent(
        level,
        tags: tags,
        extra: extra,
        fingerprint: fingerprint,
      );
      event['exception'] = [
        {
          'type': error.runtimeType.toString(),
          'value': _describe(error),
          'mechanism': {'type': mechanism, 'handled': handled},
          if (trace.frames.isNotEmpty) 'stacktrace': {'frames': trace.frames},
        },
      ];
      if (trace.debugMeta != null) event['debug_meta'] = trace.debugMeta;
      return await _send(event, error);
    } catch (e) {
      _log('captureException failed: $e');
      return null;
    }
  }

  /// Sends a message without an exception, `info` by default.
  Future<String?> captureMessage(
    String message, {
    ErrorLevel level = ErrorLevel.info,
    Map<String, String>? tags,
    Map<String, dynamic>? extra,
  }) async {
    if (!_enabled || message.isEmpty) return null;
    try {
      final event = _baseEvent(level, tags: tags, extra: extra);
      event['message'] = message;
      return await _send(event, message);
    } catch (e) {
      _log('captureMessage failed: $e');
      return null;
    }
  }

  /// Waits for the events being sent, at most [timeout].
  Future<void> flush({Duration timeout = const Duration(seconds: 3)}) async {
    if (_pending.isEmpty) return;
    await Future.wait(_pending.toList()).timeout(timeout, onTimeout: () => []);
  }

  /// Crashes the app natively, to check that native crashes arrive on the
  /// next launch. `kind` is `exception` (a JVM exception or NSException) or
  /// `signal` (iOS only: abort).
  Future<void> testNativeCrash({String kind = 'exception'}) async {
    await _channel.invokeMethod<void>('crash', {'kind': kind});
  }

  /// Runs [body] in a zone whose uncaught errors are sent, as Flutter's
  /// `runZonedGuarded` would report them.
  static R? runGuarded<R>(R Function() body) {
    return runZonedGuarded<R>(body, (error, stack) {
      if (kDebugMode) {
        FlutterError.dumpErrorToConsole(
          FlutterErrorDetails(exception: error, stack: stack),
        );
      }
      unawaited(
        _instance?.captureException(
          error,
          stackTrace: stack,
          handled: false,
          mechanism: 'runZonedGuarded',
        ),
      );
    });
  }

  // --- handlers -----------------------------------------------------------------

  void _installHandlers() {
    if (config.captureFlutterErrors) {
      final previous = FlutterError.onError;
      FlutterError.onError = (details) {
        if (!details.silent || config.reportSilentFlutterErrors) {
          final context = details.context?.toString();
          unawaited(
            captureException(
              details.exception,
              stackTrace: details.stack,
              handled: false,
              mechanism: 'FlutterError',
              extra: {
                'context': ?context,
                if (details.library != null) 'library': details.library,
              },
            ),
          );
        }
        if (previous != null) {
          previous(details);
        } else {
          FlutterError.presentError(details);
        }
      };
    }
    if (config.capturePlatformErrors) {
      final dispatcher = PlatformDispatcher.instance;
      final previous = dispatcher.onError;
      dispatcher.onError = (error, stack) {
        unawaited(
          captureException(
            error,
            stackTrace: stack,
            handled: false,
            mechanism: 'PlatformDispatcher.onError',
          ),
        );
        if (previous != null) return previous(error, stack);
        if (kDebugMode) {
          FlutterError.dumpErrorToConsole(
            FlutterErrorDetails(exception: error, stack: stack),
          );
        }
        return true;
      };
    }
    if (config.captureIsolateErrors && !kIsWeb) {
      listenToIsolateErrors((error, stack) {
        unawaited(
          captureException(
            error,
            stackTrace: stack,
            handled: false,
            mechanism: 'isolateError',
          ),
        );
      });
    }
  }

  // --- native -------------------------------------------------------------------

  Future<void> _installNative() async {
    try {
      await _channel.invokeMethod<void>('install', _nativeMeta());
      _nativeInstalled = true;
    } on MissingPluginException {
      // Desktop, tests, or the app was not rebuilt after adding the plugin.
    } catch (error) {
      _log('native crash reporting failed: $error');
    }
  }

  /// Sends the crashes the native side wrote on earlier launches. Stops
  /// when sending is disabled; what is left waits on the device.
  Future<void> _sendNative() async {
    if (_sendingNative || !_enabled) return;
    _sendingNative = true;
    try {
      final pending = await _channel.invokeListMethod<dynamic>('pending');
      for (final item in pending ?? const []) {
        if (!_enabled) break;
        if (item is! Map) continue;
        final id = item['id']?.toString();
        final json = item['json']?.toString();
        if (id == null || json == null) continue;
        final event = _fromNative(json);
        final ok = event == null
            ? true
            : await _post(
                '/v1/events/error',
                event,
                event['user']?['id']?.toString(),
              );
        // A crash that cannot be read is dropped; one that failed to send waits for the next launch.
        if (ok != false) {
          await _channel.invokeMethod<void>('delete', {'id': id});
        }
      }
    } on MissingPluginException {
      // Desktop, tests, or the app was not rebuilt after adding the plugin.
    } catch (error) {
      _log('sending native crashes failed: $error');
    } finally {
      _sendingNative = false;
    }
  }

  Map<String, dynamic> _nativeMeta() => {
    'release': _release,
    'dist': ?config.dist,
    'environment': config.environment,
    'session_id': sessionId,
    'user_id': ?(_user?['id'] ?? IForeventsAPIIntegration.instance?.userId),
  };

  void _updateNative() {
    if (kIsWeb || !config.captureNativeCrashes) return;
    _channel.invokeMethod<void>('update', _nativeMeta()).catchError((_) {});
  }

  /// A crash the native side wrote, completed with what Dart knows.
  Map<String, dynamic>? _fromNative(String json) {
    try {
      final event = Map<String, dynamic>.from(jsonDecode(json) as Map);
      event['event_id'] ??= const Uuid().v4();
      event['level'] ??= 'fatal';
      event['environment'] ??= config.environment;
      event['release'] ??= _release;
      event['sdk'] = {
        'name': 'iforevents.flutter',
        'version': iforeventsLibraryVersion,
      };
      final contexts = Map<String, dynamic>.from(
        (event['contexts'] as Map?) ?? {},
      );
      for (final entry in _contexts.entries) {
        contexts.putIfAbsent(entry.key, () => entry.value);
      }
      event['contexts'] = contexts;
      _scrub(event);
      return event;
    } catch (_) {
      return null;
    }
  }

  // --- internals ----------------------------------------------------------------

  Map<String, dynamic> _baseEvent(
    ErrorLevel level, {
    Map<String, String>? tags,
    Map<String, dynamic>? extra,
    List<String>? fingerprint,
  }) {
    final userId = IForeventsAPIIntegration.instance?.userId;
    final user = <String, String>{'id': ?userId, ...?_user};
    final allTags = {..._tags, ...?tags};
    final allExtra = {..._extra, ...?extra};
    return {
      'event_id': const Uuid().v4(),
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'level': level.name,
      'platform': kIsWeb ? 'javascript' : 'dart',
      'release': _release,
      'dist': ?config.dist,
      'environment': config.environment,
      'session_id': sessionId,
      'sdk': {
        'name': 'iforevents.flutter',
        'version': iforeventsLibraryVersion,
      },
      'contexts': _contexts,
      if (allTags.isNotEmpty) 'tags': allTags,
      if (allExtra.isNotEmpty) 'extra': allExtra,
      if (user.isNotEmpty) 'user': user,
      'fingerprint': ?fingerprint,
      if (_breadcrumbs.isNotEmpty)
        'breadcrumbs': _breadcrumbs.map((b) => b.toJson()).toList(),
    };
  }

  Future<String?> _send(Map<String, dynamic> event, Object? original) async {
    final title = _title(event);
    for (final pattern in config.ignoreErrors) {
      if (title.contains(pattern)) return null;
    }
    if (config.sampleRate < 1 && Random().nextDouble() >= config.sampleRate) {
      return null;
    }
    final now = DateTime.now();
    final signature = '${event['level']}|$title|${_topFrame(event)}';
    if (_lastSignature == signature &&
        _lastSignatureAt != null &&
        now.difference(_lastSignatureAt!) < const Duration(minutes: 1)) {
      return null;
    }
    if (now.isBefore(_blockedUntil)) return null;
    _sent.removeWhere((t) => now.difference(t) >= const Duration(minutes: 1));
    if (_sent.length >= config.maxEventsPerMinute) {
      _log('error budget for this minute spent; dropped $title');
      return null;
    }
    _scrub(event);
    Map<String, dynamic>? finalEvent = event;
    if (config.beforeSend != null) {
      try {
        finalEvent = await config.beforeSend!(event, original);
      } catch (error) {
        _log('beforeSend failed: $error');
        finalEvent = event;
      }
    }
    if (finalEvent == null) return null;
    _lastSignature = signature;
    _lastSignatureAt = now;
    _sent.add(now);
    final userId = (finalEvent['user'] as Map?)?['id']?.toString();
    final future = _post('/v1/events/error', finalEvent, userId).then((
      ok,
    ) async {
      if (ok == null) await _enqueue(finalEvent!);
    });
    _pending.add(future);
    await future.whenComplete(() => _pending.remove(future));
    return finalEvent['event_id'] as String?;
  }

  Future<void> _startSession() async {
    if (_sessionStarting || _sessionSent) return;
    _sessionStarting = true;
    try {
      // Wait (briefly) for the analytics user id, so the session is counted
      // for the same user as the events.
      for (
        var i = 0;
        i < 10 && IForeventsAPIIntegration.instance?.userId == null;
        i++
      ) {
        if (IForeventsAPIIntegration.instance == null) break;
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      // Disabled meanwhile: the session goes when sending is enabled again.
      if (!_enabled) return;
      _sessionSent = true;
      await _post('/v1/events/error/session', {
        'session_id': sessionId,
        'release': _release,
        'environment': config.environment,
        'platform': kIsWeb ? 'javascript' : 'dart',
      }, null);
      _updateNative();
    } catch (error) {
      _log('session failed: $error');
    } finally {
      _sessionStarting = false;
    }
  }

  /// POSTs JSON. True when accepted, false when refused for good (4xx), null
  /// when it may work later (network, 5xx, rate limit, sending disabled).
  Future<bool?> _post(
    String path,
    Map<String, dynamic> body,
    String? userId,
  ) async {
    // The one gate every request goes through: nothing leaves the device
    // while sending is disabled.
    if (!_enabled) return null;
    final id = userId ?? IForeventsAPIIntegration.instance?.userId;
    try {
      final res = await _dio.post<dynamic>(
        path,
        data: jsonEncode(body, toEncodable: (o) => o.toString()),
        options: Options(
          headers: {
            'Content-Type': 'application/json',
            'X-Project-Key': config.projectKey,
            'X-User-Id': ?id,
          },
          extra: {iforeventsInternalRequestKey: true},
        ),
      );
      final status = res.statusCode ?? 0;
      if (status >= 200 && status < 300) return true;
      if (status == 429) {
        _blockedUntil = DateTime.now().add(_retryAfter(res));
        return null;
      }
      if (status >= 500) return null;
      _log('error api refused $path: $status ${res.data}');
      return false;
    } catch (error) {
      _log('$path failed: $error');
      return null;
    }
  }

  Duration _retryAfter(Response<dynamic> res) {
    final header = int.tryParse(res.headers.value('retry-after') ?? '');
    if (header != null && header > 0) return Duration(seconds: header);
    final data = res.data;
    if (data is Map) {
      final details = data['details'];
      final seconds = details is Map
          ? details['retry_after_seconds']
          : data['retry_after_seconds'];
      if (seconds is num && seconds > 0) {
        return Duration(seconds: seconds.toInt());
      }
    }
    return const Duration(minutes: 1);
  }

  Future<void> _enqueue(Map<String, dynamic> event) async {
    final storage = _storage;
    if (storage == null) return;
    try {
      final queue = List<String>.from(
        storage.read<List<dynamic>>(_queueKey) ?? const [],
      );
      queue.add(jsonEncode(event, toEncodable: (o) => o.toString()));
      while (queue.length > _maxQueued) {
        queue.removeAt(0);
      }
      await storage.write(_queueKey, queue);
    } catch (error) {
      _log('could not keep the error for later: $error');
    }
  }

  /// Sends what failed to send before (offline, server down).
  /// Stops when sending is disabled; the rest stays queued.
  Future<void> _sendQueued() async {
    final storage = _storage;
    if (storage == null || _sendingQueued || !_enabled) return;
    _sendingQueued = true;
    try {
      final queue = List<String>.from(
        storage.read<List<dynamic>>(_queueKey) ?? const [],
      );
      if (queue.isEmpty) return;
      await storage.remove(_queueKey);
      for (final raw in queue) {
        Map<String, dynamic> event;
        try {
          event = Map<String, dynamic>.from(jsonDecode(raw) as Map);
        } catch (_) {
          continue; // unreadable: dropped
        }
        final ok = await _post(
          '/v1/events/error',
          event,
          (event['user'] as Map?)?['id']?.toString(),
        );
        if (ok == null) await _enqueue(event);
      }
    } catch (error) {
      _log('queued errors failed: $error');
    } finally {
      _sendingQueued = false;
    }
  }

  /// Applies [ErrorTrackingConfig.scrubber] to the texts of [event].
  void _scrub(Map<String, dynamic> event) {
    final scrub = config.scrubber;
    if (scrub == null) return;
    Object? deep(Object? value) {
      if (value is String) return scrub(value);
      if (value is Map) {
        return value.map((k, v) => MapEntry(k.toString(), deep(v)));
      }
      if (value is List) return value.map(deep).toList();
      return value;
    }

    if (event['message'] is String) {
      event['message'] = scrub(event['message'] as String);
    }
    final exceptions = event['exception'];
    if (exceptions is List) {
      event['exception'] = [
        for (final ex in exceptions)
          if (ex is Map)
            {
              ...Map<String, dynamic>.from(ex),
              if (ex['value'] is String) 'value': scrub(ex['value'] as String),
            }
          else
            ex,
      ];
    }
    final breadcrumbs = event['breadcrumbs'];
    if (breadcrumbs is List) {
      event['breadcrumbs'] = [
        for (final b in breadcrumbs)
          if (b is Map)
            {
              ...Map<String, dynamic>.from(b),
              if (b['message'] is String)
                'message': scrub(b['message'] as String),
              if (b['data'] is Map) 'data': deep(b['data']),
            }
          else
            b,
      ];
    }
    if (event['extra'] is Map) event['extra'] = deep(event['extra']);
  }

  static Future<String> _defaultRelease() async {
    try {
      final info = await PackageInfo.fromPlatform();
      final build = info.buildNumber.isNotEmpty ? '+${info.buildNumber}' : '';
      final name = info.packageName.isNotEmpty ? '${info.packageName}@' : '';
      return '$name${info.version}$build';
    } catch (_) {
      return '';
    }
  }

  static Future<Map<String, Map<String, dynamic>>> _deviceContexts() async {
    final contexts = <String, Map<String, dynamic>>{
      'runtime': {'name': 'dart', 'version': _dartVersion()},
    };
    try {
      final device = await Iforevents.deviceData;
      contexts['device'] = {
        'type': kIsWeb
            ? 'web'
            : (device.platform == 'android' || device.platform == 'ios'
                  ? 'mobile'
                  : 'desktop'),
        if (device.brand.isNotEmpty) 'brand': device.brand,
        if (device.model.isNotEmpty) 'model': device.model,
      };
      contexts['os'] = {
        'name': _osName(device.platform),
        if (device.osVersion.isNotEmpty) 'version': device.osVersion,
      };
    } catch (_) {}
    try {
      final info = await PackageInfo.fromPlatform();
      contexts['app'] = {
        if (info.packageName.isNotEmpty) 'identifier': info.packageName,
        if (info.appName.isNotEmpty) 'name': info.appName,
        if (info.version.isNotEmpty) 'version': info.version,
        if (info.buildNumber.isNotEmpty) 'build': info.buildNumber,
      };
    } catch (_) {}
    return contexts;
  }

  static String _osName(String platform) {
    switch (platform) {
      case 'android':
        return 'Android';
      case 'ios':
        return 'iOS';
      case 'macos':
        return 'macOS';
      case 'windows':
        return 'Windows';
      case 'linux':
        return 'Linux';
      case 'web':
        return 'Web';
      default:
        return platform;
    }
  }

  static String _dartVersion() => dartVersion();

  void _log(String message) {
    if (config.enableLogging) developer.log(message, name: 'IforeventsErrors');
  }
}

/// A failure of the SDK's own delivery: reporting it would file every
/// outage of the network or the api as an issue of the app.
bool _isSdkError(Object error) =>
    error is IForeventsAPIException ||
    (error is DioException &&
        error.requestOptions.extra[iforeventsInternalRequestKey] == true);

bool _isTrackable(Object error) =>
    error is! String && error is! num && error is! bool && error is! Enum;

String _describe(Object error) {
  if (error is FlutterError) return error.message;
  final text = error.toString();
  final type = error.runtimeType.toString();
  // "Exception: boom" -> "boom"; the type is sent on its own.
  if (text.startsWith('$type: ')) return text.substring(type.length + 2);
  if (text.startsWith('Exception: ')) return text.substring(11);
  return text;
}

String _title(Map<String, dynamic> event) {
  final exceptions = event['exception'];
  if (exceptions is List && exceptions.isNotEmpty) {
    final ex = exceptions.last as Map;
    final value = ex['value']?.toString() ?? '';
    return value.isEmpty ? '${ex['type']}' : '${ex['type']}: $value';
  }
  return event['message']?.toString() ?? '';
}

String _topFrame(Map<String, dynamic> event) {
  final exceptions = event['exception'];
  if (exceptions is! List || exceptions.isEmpty) return '';
  final frames = (exceptions.last as Map)['stacktrace']?['frames'];
  if (frames is! List || frames.isEmpty) return '';
  final f = frames.last as Map;
  return '${f['abs_path'] ?? f['instruction_addr'] ?? ''}:${f['lineno'] ?? ''}';
}
