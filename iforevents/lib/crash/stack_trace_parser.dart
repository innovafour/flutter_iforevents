/// Parses Dart stack traces into the frames the IForevents error api takes
/// (Sentry's frame format), oldest first.
library;

/// The frames of a trace and, for an AOT trace without symbols, what the
/// api needs to symbolicate it.
class ParsedStackTrace {
  const ParsedStackTrace({
    required this.frames,
    this.buildId,
    this.arch,
    this.os,
  });

  /// Oldest first, as the api expects.
  final List<Map<String, dynamic>> frames;

  /// The build id of the Dart snapshot in a non-symbolic trace
  /// (`--split-debug-info` or `--dwarf-stack-traces`). Upload the
  /// `.symbols` files of that build to read it.
  final String? buildId;
  final String? arch;
  final String? os;

  bool get isNative => buildId != null;

  /// `debug_meta` of the event: the snapshot as image 0, which the frames
  /// address with `addr_mode: rel:0`.
  Map<String, dynamic>? get debugMeta => buildId == null
      ? null
      : {
          'images': [
            {
              'type': 'elf',
              'debug_id': buildId,
              'code_id': buildId,
              'arch': ?arch,
            },
          ],
        };
}

/// Frames kept per trace, counted from the one that threw.
const int maxFrames = 100;

final RegExp _symbolic = RegExp(r'^#\d+\s+(.+?)\s+\((.*)\)\s*$');
final RegExp _location = RegExp(r'^(.*?):(\d+)(?::(\d+))?$');
final RegExp _nativeFrame = RegExp(
  r'^#\d+\s+abs\s+([0-9a-fA-F]+)(?:\s+virt\s+([0-9a-fA-F]+))?(?:\s+(.*))?$',
);
final RegExp _buildId = RegExp(r"build_id:\s*'([0-9a-fA-F]+)'");
final RegExp _osArch = RegExp(r'os:\s*(\S+)\s+arch:\s*(\S+)');
final RegExp _dsoBase = RegExp(r'isolate_dso_base:\s*([0-9a-fA-F]+)');
final RegExp _v8 = RegExp(r'^at (?:(.+?) \()?(.+?):(\d+)(?::(\d+))?\)?$');

/// Parses `StackTrace.toString()` of the Dart VM (debug, profile and AOT
/// release builds, symbolic or not) and of dart2js on the web.
ParsedStackTrace parseStackTrace(Object? stackTrace) {
  final text = stackTrace?.toString() ?? '';
  if (text.trim().isEmpty) return const ParsedStackTrace(frames: []);
  final lines = text.split('\n');

  String? buildId;
  String? arch;
  String? os;
  int? dsoBase;
  final frames = <Map<String, dynamic>>[];

  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty || line == '<asynchronous suspension>') continue;
    if (frames.length >= maxFrames) break;

    final id = _buildId.firstMatch(line);
    if (id != null) {
      buildId = id.group(1)!.toLowerCase();
      continue;
    }
    final oa = _osArch.firstMatch(line);
    if (oa != null) {
      os = oa.group(1);
      arch = oa.group(2);
      continue;
    }
    final base = _dsoBase.firstMatch(line);
    if (base != null) {
      dsoBase = int.tryParse(base.group(1)!, radix: 16);
      continue;
    }

    final native = _nativeFrame.firstMatch(line);
    if (native != null) {
      final abs = int.tryParse(native.group(1)!, radix: 16);
      var virt = native.group(2) != null
          ? int.tryParse(native.group(2)!, radix: 16)
          : null;
      // Before Dart 3.2 traces printed only the absolute address.
      if (virt == null && abs != null && dsoBase != null) virt = abs - dsoBase;
      if (virt == null) continue;
      frames.add({
        'instruction_addr': '0x${virt.toRadixString(16)}',
        'addr_mode': 'rel:0',
        'platform': 'native',
        if (native.group(3) != null) 'function': native.group(3)!.trim(),
      });
      continue;
    }

    final symbolic = _symbolic.firstMatch(line);
    if (symbolic != null) {
      frames.add(_dartFrame(symbolic.group(1)!, symbolic.group(2)!));
      continue;
    }

    if (line.startsWith('at ')) {
      final js = _v8.firstMatch(line);
      if (js != null) {
        frames.add({
          if (js.group(1) != null) 'function': js.group(1),
          'abs_path': js.group(2),
          'filename': _jsPath(js.group(2)!),
          'lineno': int.parse(js.group(3)!),
          if (js.group(4) != null) 'colno': int.parse(js.group(4)!),
          'platform': 'javascript',
        });
      }
    }
  }

  return ParsedStackTrace(
    frames: frames.reversed.toList(),
    buildId: frames.any((f) => f['addr_mode'] == 'rel:0') ? buildId : null,
    arch: arch,
    os: os,
  );
}

Map<String, dynamic> _dartFrame(String function, String location) {
  final m = _location.firstMatch(location);
  final path = m?.group(1) ?? location;
  final frame = <String, dynamic>{
    'function': function.replaceAll('<anonymous closure>', '<fn>'),
    'abs_path': path,
    'filename': _dartFilename(path),
    if (m != null) 'lineno': int.parse(m.group(2)!),
    if (m?.group(3) != null) 'colno': int.parse(m!.group(3)!),
    'platform': 'dart',
  };
  if (!isInAppPath(path)) frame['in_app'] = false;
  return frame;
}

/// `package:shop/cart.dart` stays as it is; a file url keeps its path.
String _dartFilename(String path) {
  if (path.startsWith('file://')) return Uri.tryParse(path)?.path ?? path;
  return path;
}

String _jsPath(String url) {
  final uri = Uri.tryParse(url);
  return uri != null && uri.hasScheme && uri.host.isNotEmpty ? uri.path : url;
}

/// The SDK, Flutter and other packages are not the app's own code; the api
/// decides for the rest.
bool isInAppPath(String path) {
  return !(path.startsWith('dart:') ||
      path.startsWith('package:flutter/') ||
      path.startsWith('package:flutter_test/') ||
      path.startsWith('package:iforevents/') ||
      path == 'native' ||
      path.isEmpty);
}
