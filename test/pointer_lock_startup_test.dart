import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointer_lock/pointer_lock.dart';
import 'package:pointer_lock/src/pointer_lock_channel.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const methods = MethodChannel('pointer_lock');
  const events = MethodChannel('pointer_lock_session');
  late List<String> calls;

  setUp(() {
    calls = [];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(methods,
        (call) async {
      calls.add(call.method);
      return null;
    });
  });
  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(methods, null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(events, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('native subscription failure reaches the stream and restores the cursor',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(events, (_) async {
      throw PlatformException(code: 'UNAVAILABLE');
    });
    final errors = <Object>[];
    final subscription = ChannelPointerLock()
        .createSession(
          windowsMode: PointerLockWindowsMode.capture,
          cursor: PointerLockCursor.hidden,
          unlockOnPointerUp: true,
        )
        .listen((_) {}, onError: errors.add);
    await Future<void>.delayed(Duration.zero);
    await subscription.cancel();
    expect(errors.single, isA<PlatformException>());
    expect(calls, ['hidePointer', 'showPointer']);
  });

  test('canceling during native startup releases a late lock', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final ready = Completer<void>();
    final eventCalls = <String>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(events,
        (call) async {
      eventCalls.add(call.method);
      if (call.method == 'listen') await ready.future;
      return null;
    });
    var locked = false;
    final subscription = ChannelPointerLock()
        .createSession(
          windowsMode: PointerLockWindowsMode.capture,
          cursor: PointerLockCursor.hidden,
          unlockOnPointerUp: true,
          onLock: () => locked = true,
        )
        .listen((_) {});
    await Future<void>.delayed(Duration.zero);
    final cancel = subscription.cancel();
    ready.complete();
    await cancel;
    expect(locked, false);
    expect(eventCalls, ['listen', 'cancel']);
    expect(calls, ['hidePointer', 'showPointer']);
  });

  test('a new native drag waits for the previous unlock', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final unlocking = Completer<void>();
    var listens = 0;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(events,
        (call) async {
      if (call.method == 'listen') listens++;
      if (call.method == 'cancel' && listens == 1) await unlocking.future;
      return null;
    });
    final platform = ChannelPointerLock();
    StreamSubscription<PointerLockMoveEvent> start() => platform
        .createSession(
          windowsMode: PointerLockWindowsMode.capture,
          cursor: PointerLockCursor.hidden,
          unlockOnPointerUp: true,
        )
        .listen((_) {});
    final first = start();
    await Future<void>.delayed(Duration.zero);
    final cancel = first.cancel();
    final second = start();
    await Future<void>.delayed(Duration.zero);
    expect(listens, 1);
    unlocking.complete();
    await cancel;
    await Future<void>.delayed(Duration.zero);
    expect(listens, 2);
    expect(calls, ['hidePointer', 'showPointer', 'hidePointer']);
    await second.cancel();
    expect(calls.last, 'showPointer');
  });

  test('Linux capability lookup failure reaches the stream', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(methods,
        (call) async {
      if (call.method == 'linuxUseNativeSession') {
        throw PlatformException(code: 'UNAVAILABLE');
      }
      return null;
    });
    final errors = <Object>[];
    final subscription = ChannelPointerLock()
        .createSession(
          windowsMode: PointerLockWindowsMode.capture,
          cursor: PointerLockCursor.normal,
          unlockOnPointerUp: true,
        )
        .listen((_) {}, onError: errors.add);
    await Future<void>.delayed(Duration.zero);
    await subscription.cancel();
    expect(errors.single, isA<PlatformException>());
  });
}
