@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:pointer_lock/pointer_lock.dart';
import 'package:pointer_lock/src/pointer_lock_web.dart';
import 'package:web/web.dart' as web;

@JS('Object.defineProperty')
external void _defineProperty(
    JSObject target, JSString name, JSObject descriptor);

void main() {
  for (final entry in webSessionCases.entries) {
    test(entry.key, entry.value);
  }
}

// Also callable from a built Flutter web probe on Windows, where Flutter's
// Chrome test runner currently fails to resolve its SDK URLs.
final webSessionCases = <String, Future<void> Function()>{
  'confirmed lock emits movement and ends on mouse-up': () =>
      _withBrowser((browser) async {
        var confirmed = false;
        var ended = false;
        final moves = <PointerLockMoveEvent>[];
        final subscription = browser
            .session(onLock: () => confirmed = true)
            .listen(moves.add, onDone: () => ended = true);
        _check(!confirmed, 'A pending request must not claim lock');
        browser.grant();
        _check(confirmed, 'Lock change must confirm acquisition');
        browser.body.dispatchEvent(web.PointerEvent(
            'pointermove',
            web.PointerEventInit(
                pointerType: 'mouse', movementX: 9, movementY: -4)));
        await _flush();
        _check(
            moves.length == 1 &&
                moves.single.delta.dx == 9 &&
                moves.single.delta.dy == -4,
            'Locked deltas were lost');
        browser.body.dispatchEvent(web.PointerEvent('pointerup',
            web.PointerEventInit(pointerType: 'mouse', button: 0)));
        await _flush();
        _check(ended && browser.exits == 1,
            'Mouse-up must release the lock and end');
        await subscription.cancel();
      }),
  'promise rejection reaches the stream': () => _withBrowser((browser) async {
        final errors = <Object>[];
        var ended = false;
        final subscription = browser
            .session()
            .listen((_) {}, onError: errors.add, onDone: () => ended = true);
        browser.request.completeError(StateError('Denied'));
        await _flush();
        _check(
            errors.length == 1 && ended, 'Promise rejection was not delivered');
        await subscription.cancel();
      }),
  'legacy error event reaches the stream': () => _withBrowser((browser) async {
        browser.legacy = true;
        final errors = <Object>[];
        final subscription =
            browser.session().listen((_) {}, onError: errors.add);
        web.document.dispatchEvent(web.Event('pointerlockerror'));
        await _flush();
        _check(errors.length == 1, 'Legacy denial was not delivered');
        await subscription.cancel();
      }),
  'mouse-up before acquisition releases a late grant': () =>
      _withBrowser((browser) async {
        var confirmed = false;
        var ended = false;
        browser
            .session(onLock: () => confirmed = true)
            .listen((_) {}, onDone: () => ended = true);
        browser.body.dispatchEvent(web.PointerEvent('pointerup',
            web.PointerEventInit(pointerType: 'mouse', button: 0)));
        await _flush();
        browser.grant();
        await _flush();
        _check(ended && !confirmed && browser.exits == 1 && !browser.locked,
            'A late lock survived mouse-up');
      }),
  'cancellation releases a late legacy grant': () =>
      _withBrowser((browser) async {
        browser.legacy = true;
        var confirmed = false;
        final subscription =
            browser.session(onLock: () => confirmed = true).listen((_) {});
        await subscription.cancel();
        browser.grant();
        await _flush();
        _check(!confirmed && browser.exits == 1 && !browser.locked,
            'A late legacy lock survived cancellation');
      }),
  'blur releases an active lock': () => _withBrowser((browser) async {
        var ended = false;
        browser.session().listen((_) {}, onDone: () => ended = true);
        browser.grant();
        web.window.dispatchEvent(web.Event('blur'));
        await _flush();
        _check(ended && browser.exits == 1, 'Blur left a lock active');
      }),
  'missing pointer lock is detected before requesting': () =>
      _withBrowser((browser) async {
        browser.body.setProperty('requestPointerLock'.toJS, null);
        _check(!browser.backend.isSupported,
            'Missing API was considered supported');
      }),
};

void _check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

Future<void> _flush() => Future<void>.delayed(Duration.zero);

Future<void> _withBrowser(Future<void> Function(_Browser) run) async {
  final browser = _Browser();
  try {
    await browser.backend.ensureInitialized();
    await run(browser);
  } finally {
    if (!browser.request.isCompleted) browser.request.complete(null);
    await _flush();
    browser.body.delete('requestPointerLock'.toJS);
    web.document.delete('exitPointerLock'.toJS);
    web.document.delete('pointerLockElement'.toJS);
  }
}

class _Browser {
  final backend = PointerLockWeb();
  final body = web.document.body!;
  final request = Completer<JSAny?>();
  bool legacy = false;
  bool locked = false;
  int exits = 0;

  _Browser() {
    _defineProperty(
        web.document,
        'pointerLockElement'.toJS,
        {
          'configurable': true,
          'get': (() => locked ? body : null).toJS,
        }.jsify() as JSObject);
    body.setProperty('requestPointerLock'.toJS,
        (() => legacy ? null : request.future.toJS).toJS);
    web.document.setProperty(
        'exitPointerLock'.toJS,
        (() {
          exits++;
          locked = false;
          web.document.dispatchEvent(web.Event('pointerlockchange'));
        }).toJS);
  }

  Stream<PointerLockMoveEvent> session({void Function()? onLock}) =>
      backend.createSession(
        windowsMode: PointerLockWindowsMode.capture,
        cursor: PointerLockCursor.hidden,
        unlockOnPointerUp: true,
        onLock: onLock,
      );

  void grant() {
    locked = true;
    web.document.dispatchEvent(web.Event('pointerlockchange'));
    if (!request.isCompleted) request.complete(null);
  }
}
