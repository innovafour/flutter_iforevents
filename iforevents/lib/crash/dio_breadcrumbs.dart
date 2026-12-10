import 'package:dio/dio.dart';
import 'package:iforevents/crash/error_tracking.dart';

/// A Dio interceptor that records every request as a breadcrumb (method,
/// url without its query, status and time), so an error shows the calls
/// that came before it.
///
/// Paths often carry ids or document numbers (`/users/1032456789`), so
/// they go through [sanitizePath] first: by default every segment that is
/// a number, a UUID or a long hex id becomes `:id`.
///
/// ```dart
/// dio.interceptors.add(IforeventsDioBreadcrumbs());
/// // Your own rule, or `(path) => path` to keep paths as they are:
/// dio.interceptors.add(IforeventsDioBreadcrumbs(
///   sanitizePath: (path) => path.replaceAll(RegExp(r'/docs/[^/]+'), '/docs/:doc'),
/// ));
/// ```
class IforeventsDioBreadcrumbs extends Interceptor {
  IforeventsDioBreadcrumbs({String Function(String path)? sanitizePath})
    : sanitizePath = sanitizePath ?? defaultSanitizePath;

  /// Rewrites the path of every request before it is recorded.
  final String Function(String path) sanitizePath;

  static const _startKey = 'iforevents_breadcrumb_start';

  static final RegExp _idSegment = RegExp(
    r'^(?:\d+|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}|[0-9a-fA-F]{24,})$',
  );

  /// Replaces every path segment that is a number, a UUID or a hex id of
  /// 24 characters or more with `:id`.
  static String defaultSanitizePath(String path) => path
      .split('/')
      .map((segment) => _idSegment.hasMatch(segment) ? ':id' : segment)
      .join('/');

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    options.extra[_startKey] = DateTime.now().millisecondsSinceEpoch;
    handler.next(options);
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    _record(response.requestOptions, response.statusCode ?? 0, null);
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    _record(err.requestOptions, err.response?.statusCode ?? 0, err.type.name);
    handler.next(err);
  }

  void _record(RequestOptions options, int status, String? error) {
    final tracker = IforeventsErrors.instance;
    if (tracker == null) return;
    final uri = options.uri;
    String path;
    try {
      path = sanitizePath(uri.path);
    } catch (_) {
      path = defaultSanitizePath(uri.path);
    }
    final url = uri.hasScheme ? '${uri.scheme}://${uri.authority}$path' : path;
    final started = options.extra[_startKey];
    final ms = started is int
        ? DateTime.now().millisecondsSinceEpoch - started
        : null;
    final level = status == 0 || status >= 500
        ? ErrorLevel.error
        : status >= 400
        ? ErrorLevel.warning
        : ErrorLevel.info;
    tracker.addBreadcrumb(
      Breadcrumb(
        type: 'http',
        category: 'http',
        level: level,
        message:
            '${options.method} $url [${status == 0 ? (error ?? 'failed') : status}]',
        data: {
          'method': options.method,
          'url': url,
          'status_code': status,
          'duration_ms': ?ms,
        },
      ),
    );
  }
}
