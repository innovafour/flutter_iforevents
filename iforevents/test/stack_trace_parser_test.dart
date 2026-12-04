import 'package:flutter_test/flutter_test.dart';
import 'package:iforevents/iforevents.dart';

const _symbolic =
    '''#0      CartPage.checkout (package:shop/cart/cart_page.dart:42:7)
#1      _CartPageState.build.<anonymous closure> (package:shop/cart/cart_page.dart:88:15)
#2      _InkResponseState.handleTap (package:flutter/src/material/ink_well.dart:1170:21)
<asynchronous suspension>
#3      _rootRun (dart:async/zone.dart:1525:47)
''';

const _nonSymbolic =
    '''*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***
pid: 19226, tid: 6103, name io.flutter.ui
os: android arch: arm64 comp: yes sim: no
build_id: 'BCA64ABFDFCC84D231BB8F1CCDBFBD8D'
isolate_dso_base: 7a0e0b4000, vm_dso_base: 7a0e0b4000
isolate_instructions: 7a0e1c3000, vm_instructions: 7a0e1b8000
    #00 abs 0000007a0e2ea2cb virt 00000000002362cb _kDartIsolateSnapshotInstructions+0xa72cb
    #01 abs 0000007a0e2ea100 virt 0000000000236100 _kDartIsolateSnapshotInstructions+0xa7100
''';

const _oldNonSymbolic = '''build_id: 'aa11'
isolate_dso_base: 1000, vm_dso_base: 1000
    #00 abs 0000000000001234 _kDartIsolateSnapshotInstructions+0x34
''';

void main() {
  test('parses symbolic VM traces oldest first and marks framework frames', () {
    final t = parseStackTrace(StackTrace.fromString(_symbolic));
    expect(t.isNative, isFalse);
    expect(t.frames.map((f) => f['function']), [
      '_rootRun',
      '_InkResponseState.handleTap',
      '_CartPageState.build.<fn>',
      'CartPage.checkout',
    ]);
    expect(t.frames.last, {
      'function': 'CartPage.checkout',
      'abs_path': 'package:shop/cart/cart_page.dart',
      'filename': 'package:shop/cart/cart_page.dart',
      'lineno': 42,
      'colno': 7,
      'platform': 'dart',
    });
    expect(t.frames[0]['in_app'], isFalse);
    expect(t.frames[1]['in_app'], isFalse);
  });

  test('turns AOT traces without symbols into addresses of the snapshot', () {
    final t = parseStackTrace(_nonSymbolic);
    expect(t.isNative, isTrue);
    expect(t.buildId, 'bca64abfdfcc84d231bb8f1ccdbfbd8d');
    expect(t.arch, 'arm64');
    expect(t.frames.map((f) => f['instruction_addr']), [
      '0x236100',
      '0x2362cb',
    ]);
    expect(t.frames.every((f) => f['addr_mode'] == 'rel:0'), isTrue);
    expect(t.debugMeta, {
      'images': [
        {
          'type': 'elf',
          'debug_id': 'bca64abfdfcc84d231bb8f1ccdbfbd8d',
          'code_id': 'bca64abfdfcc84d231bb8f1ccdbfbd8d',
          'arch': 'arm64',
        },
      ],
    });
  });

  test(
    'computes the snapshot address from the base on older Dart versions',
    () {
      final t = parseStackTrace(_oldNonSymbolic);
      expect(t.frames.single['instruction_addr'], '0x234');
    },
  );

  test('parses dart2js traces and empty ones', () {
    final t = parseStackTrace(
      'Error: boom\n    at Object.pay (https://shop.example/main.dart.js:120:15)',
    );
    expect(t.frames.single, {
      'function': 'Object.pay',
      'abs_path': 'https://shop.example/main.dart.js',
      'filename': '/main.dart.js',
      'lineno': 120,
      'colno': 15,
      'platform': 'javascript',
    });
    expect(parseStackTrace(null).frames, isEmpty);
    expect(parseStackTrace('').frames, isEmpty);
  });
}
