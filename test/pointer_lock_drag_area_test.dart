import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointer_lock/pointer_lock.dart';
import 'package:pointer_lock/src/pointer_lock_platform_interface.dart';

void main() {
  late PointerLockPlatform original;
  late _Backend backend;
  late List<Offset> moves;
  late List<PointerLockDragUnlockDetails> ends;
  late int starts;

  setUp(() {
    original = PointerLockPlatform.instance;
    PointerLockPlatform.instance = backend = _Backend();
    moves = [];
    ends = [];
    starts = 0;
  });
  tearDown(() => PointerLockPlatform.instance = original);

  Future<void> pumpArea(WidgetTester tester, {bool usePointerLock = true}) {
    return tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: PointerLockDragArea(
          usePointerLock: usePointerLock,
          onLock: (_) => starts++,
          onMove: (event) => moves.add(event.move.delta),
          onUnlock: ends.add,
          child: const SizedBox(width: 100, height: 100),
        ),
      ),
    ));
  }

  for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
    testWidgets('$kind drags outside the control without locking',
        (tester) async {
      await pumpArea(tester);
      final pointer =
          await tester.startGesture(const Offset(50, 50), kind: kind);
      await pointer.moveBy(const Offset(120, -20));
      await pointer.up();
      expect(backend.requests, 0);
      expect(moves, [const Offset(120, -20)]);
      expect(starts, 1);
      expect(ends.single.canceled, false);
    });
  }

  testWidgets('another finger cannot move or end the active drag',
      (tester) async {
    await pumpArea(tester);
    final first = await tester.startGesture(const Offset(20, 20), pointer: 1);
    final second = await tester.startGesture(const Offset(40, 40), pointer: 2);
    await second.moveBy(const Offset(10, 10));
    await second.up();
    expect(moves, isEmpty);
    expect(ends, isEmpty);
    await first.moveBy(const Offset(5, -10));
    await first.cancel();
    expect(moves, [const Offset(5, -10)]);
    expect(ends.single.canceled, true);
  });

  for (final disabled in [true, false]) {
    testWidgets(
        disabled
            ? 'disabled locking still drags'
            : 'unsupported locking still drags', (tester) async {
      backend.supported = disabled;
      await pumpArea(tester, usePointerLock: !disabled);
      final mouse = await tester.startGesture(const Offset(50, 50),
          kind: PointerDeviceKind.mouse);
      await mouse.moveBy(const Offset(10, 20));
      await mouse.up();
      expect(backend.requests, 0);
      expect(moves, [const Offset(10, 20)]);
      expect(ends, hasLength(1));
    });
  }

  testWidgets('movement switches to the lock stream only after confirmation',
      (tester) async {
    await pumpArea(tester);
    final mouse = await tester.startGesture(const Offset(50, 50),
        kind: PointerDeviceKind.mouse);
    await mouse.moveBy(const Offset(10, 0));
    backend.confirmLock!();
    await mouse.moveBy(const Offset(25, 0));
    backend.moves.add(PointerLockMoveEvent(delta: const Offset(7, -3)));
    await tester.pump();
    expect(moves, [const Offset(10, 0), const Offset(7, -3)]);
    await backend.moves.close();
    await tester.pump();
    expect(starts, 1);
    expect(ends, hasLength(1));
    await mouse.up();
    expect(ends, hasLength(1));
  });

  for (final synchronous in [true, false]) {
    testWidgets(
        synchronous
            ? 'a thrown request falls back'
            : 'a stream error continues the current drag', (tester) async {
      backend.throwOnRequest = synchronous;
      await pumpArea(tester);
      final mouse = await tester.startGesture(const Offset(50, 50),
          kind: PointerDeviceKind.mouse);
      if (!synchronous) {
        backend.confirmLock!();
        backend.moves.addError(StateError('Denied'));
        await tester.pump();
      }
      await mouse.moveBy(const Offset(10, -5));
      await mouse.up();
      expect(moves, [const Offset(10, -5)]);
      expect(starts, 1);
      expect(ends, hasLength(1));
    });
  }

  testWidgets('release while pending ignores late confirmation and movement',
      (tester) async {
    await pumpArea(tester);
    final mouse = await tester.startGesture(const Offset(50, 50),
        kind: PointerDeviceKind.mouse);
    await mouse.up();
    backend.confirmLock!();
    backend.moves.add(PointerLockMoveEvent(delta: const Offset(100, 100)));
    await tester.pump();
    expect(backend.canceled, true);
    expect(ends, hasLength(1));
    expect(moves, isEmpty);
  });

  testWidgets('native capture cancellation does not interrupt its drag',
      (tester) async {
    await pumpArea(tester);
    final mouse = await tester.startGesture(const Offset(50, 50),
        kind: PointerDeviceKind.mouse);
    await mouse.cancel();
    backend.confirmLock!();
    expect(ends, isEmpty);
    backend.moves.add(PointerLockMoveEvent(delta: const Offset(4, 0)));
    await tester.pump();
    await backend.moves.close();
    await tester.pump();
    expect(moves, [const Offset(4, 0)]);
    expect(ends, hasLength(1));
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.windows, TargetPlatform.linux}));

  testWidgets('losing application focus ends the drag', (tester) async {
    await pumpArea(tester);
    final pointer = await tester.startGesture(const Offset(50, 50));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(ends.single.canceled, true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await pointer.up();
    expect(ends, hasLength(1));
  });

  testWidgets('disposal cancels the session without calling removed controls',
      (tester) async {
    await pumpArea(tester);
    final mouse = await tester.startGesture(const Offset(50, 50),
        kind: PointerDeviceKind.mouse);
    await tester.pumpWidget(const SizedBox());
    backend.confirmLock!();
    backend.moves.add(PointerLockMoveEvent(delta: const Offset(100, 0)));
    await tester.pump();
    await mouse.up();
    expect(backend.canceled, true);
    expect(moves, isEmpty);
    expect(ends, isEmpty);
  });
}

class _Backend extends PointerLockPlatform {
  bool supported = true;
  bool throwOnRequest = false;
  bool canceled = false;
  int requests = 0;
  void Function()? confirmLock;
  late final moves =
      StreamController<PointerLockMoveEvent>(onCancel: () => canceled = true);

  @override
  bool get isSupported => supported;

  @override
  Stream<PointerLockMoveEvent> createSession({
    required PointerLockWindowsMode windowsMode,
    required PointerLockCursor cursor,
    required bool unlockOnPointerUp,
    void Function()? onLock,
  }) {
    requests++;
    if (throwOnRequest) throw UnsupportedError('Unavailable');
    confirmLock = onLock;
    return moves.stream;
  }
}
