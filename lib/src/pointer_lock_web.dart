import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:ui';

import 'package:flutter_web_plugins/flutter_web_plugins.dart';
import 'package:web/web.dart' as web;

import 'pointer_lock.dart';
import 'pointer_lock_platform_interface.dart';

class _GlobalPointerHandlers {
  final _moves = StreamController<web.PointerEvent>.broadcast(sync: true);
  final _ups = StreamController<web.PointerEvent>.broadcast(sync: true);

  // Firefox requires listeners to exist before the lock request.
  _GlobalPointerHandlers._() {
    const web.EventStreamProvider<web.PointerEvent>('pointermove')
        .forTarget(web.document.body)
        .listen(_moves.add);
    const web.EventStreamProvider<web.PointerEvent>('pointerup')
        .forTarget(web.document.body)
        .listen(_ups.add);
  }

  static final instance = _GlobalPointerHandlers._();
}

class PointerLockWeb extends PointerLockPlatform {
  static void registerWith(Registrar registrar) {
    PointerLockPlatform.instance = PointerLockWeb();
  }

  bool _initialized = false;

  @override
  bool get isSupported {
    final request =
        web.document.body?.getProperty<JSAny?>('requestPointerLock'.toJS);
    return request != null && request.isA<JSFunction>();
  }

  @override
  Future<void> ensureInitialized() async {
    _GlobalPointerHandlers.instance;
    _initialized = true;
  }

  @override
  Stream<PointerLockMoveEvent> createSession({
    required PointerLockWindowsMode windowsMode,
    required PointerLockCursor cursor,
    required bool unlockOnPointerUp,
    void Function()? onLock,
  }) {
    if (!_initialized) {
      throw StateError(
          'Call pointerLock.ensureInitialized() before creating a session.');
    }
    if (!isSupported) throw UnsupportedError('Pointer lock is unavailable.');

    final document = web.document;
    final body = document.body!;
    final controller = StreamController<PointerLockMoveEvent>();
    final subscriptions = <StreamSubscription>[];
    StreamSubscription? lockChanges;
    StreamSubscription? lockErrors;
    var active = true;
    var pending = true;
    var locked = false;

    void stopWatchingLock() {
      unawaited(lockChanges?.cancel());
      unawaited(lockErrors?.cancel());
    }

    void exitLock() {
      if (document.pointerLockElement == body) document.exitPointerLock();
    }

    void finish([Object? error, StackTrace? stack]) {
      if (!active) return;
      active = false;
      exitLock();
      for (final subscription in subscriptions) {
        unawaited(subscription.cancel());
      }
      // A request cannot be canceled. Keep watching until it settles so that
      // a late grant after pointer-up or disposal is immediately released.
      if (!pending) stopWatchingLock();
      if (error != null) controller.addError(error, stack);
      unawaited(controller.close());
    }

    lockChanges = web.EventStreamProviders.pointerLockChangeEvent
        .forTarget(document)
        .listen((_) {
      if (document.pointerLockElement == body) {
        pending = false;
        if (!active) {
          exitLock();
          stopWatchingLock();
        } else if (!locked) {
          locked = true;
          onLock?.call();
        }
      } else if (locked) {
        finish();
      }
    });
    lockErrors = web.EventStreamProviders.pointerLockErrorEvent
        .forTarget(document)
        .listen((_) {
      pending = false;
      finish(StateError('The browser denied pointer lock.'));
      if (!active) stopWatchingLock();
    });

    subscriptions
        .add(_GlobalPointerHandlers.instance._moves.stream.listen((event) {
      if (active && locked && event.pointerType == 'mouse') {
        controller.add(PointerLockMoveEvent(
            delta: Offset(
                event.movementX.toDouble(), event.movementY.toDouble())));
      }
    }));
    if (unlockOnPointerUp) {
      subscriptions
          .add(_GlobalPointerHandlers.instance._ups.stream.listen((event) {
        if (event.pointerType == 'mouse' && event.button == 0) finish();
      }));
    }
    subscriptions.add(web.EventStreamProviders.blurEvent
        .forTarget(web.window)
        .listen((_) => finish()));

    Future<void> requestLock() async {
      try {
        // Older implementations return undefined and report completion solely
        // through events. Newer implementations also return a promise.
        final result = body.requestPointerLock();
        if (!result.isUndefinedOrNull && result.isA<JSPromise>()) {
          await result.toDart;
          pending = false;
          if (!active) {
            exitLock();
            stopWatchingLock();
          }
        }
      } catch (error, stack) {
        pending = false;
        finish(error, stack);
        stopWatchingLock();
      }
    }

    controller.onListen = requestLock;
    controller.onCancel = finish;
    return controller.stream;
  }

  @override
  Future<void> hidePointer() async {}

  @override
  Future<void> showPointer() async {}

  @override
  Future<Offset> pointerPositionOnScreen() async =>
      Offset(web.window.screenX.toDouble(), web.window.screenY.toDouble());
}
