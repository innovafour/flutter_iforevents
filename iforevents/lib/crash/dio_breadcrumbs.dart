import 'package:dio/dio.dart';
import 'package:iforevents/crash/error_tracking.dart';

/// A Dio interceptor that records every request as a breadcrumb (method,
/// url without its query, status and time), so an error shows the calls
/// that came before it.
///
/// ```dart
/// dio.interceptors.add(IforeventsDioBreadcrumbs());
/// ```
class IforeventsDioBreadcrumbs extends Interceptor {
  static const _startKey = 'iforevents_breadcrumb_start';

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
    final url = uri.hasScheme
        ? '${uri.scheme}://${uri.authority}${uri.path}'
        : uri.path;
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
