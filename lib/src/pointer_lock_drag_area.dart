import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'pointer_lock.dart';

/// Relative dragging for controls such as knobs, drag fields and zoom controls.
///
/// Mouse drags use pointer lock when available. Touch, pen and failed lock
/// requests use ordinary pointer movement, bounded by the screen edges.
class PointerLockDragArea extends StatefulWidget {
  /// Which cursor to display while locked. Ignored on web and during fallback.
  final PointerLockCursor cursor;

  /// Which pointer locking approach to use on Windows.
  final PointerLockWindowsMode windowsMode;

  /// Whether mouse drags may request pointer lock. Other drags still work.
  final bool usePointerLock;

  /// Whether to accept a drag. Defaults to accepting the primary button.
  final bool Function(PointerLockDragAcceptDetails details) accept;

  /// Called when an accepted drag starts, including an unlocked drag.
  final void Function(PointerLockDragLockDetails details)? onLock;

  /// Called for relative movement. If absent, dragging is disabled.
  final void Function(PointerLockDragMoveDetails details)? onMove;

  /// Called when the drag ends or is canceled, including an unlocked drag.
  final void Function(PointerLockDragUnlockDetails details)? onUnlock;

  final Widget child;

  const PointerLockDragArea({
    super.key,
    this.cursor = PointerLockCursor.hidden,
    this.windowsMode = PointerLockWindowsMode.capture,
    this.usePointerLock = true,
    this.accept = _acceptDefault,
    this.onLock,
    this.onMove,
    this.onUnlock,
    required this.child,
  });

  @override
  State<PointerLockDragArea> createState() => _PointerLockDragAreaState();
}

class PointerLockDragMoveDetails {
  final PointerDownEvent trigger;
  final PointerLockMoveEvent move;

  PointerLockDragMoveDetails({required this.trigger, required this.move});
}

class PointerLockDragLockDetails {
  final PointerDownEvent trigger;

  PointerLockDragLockDetails({required this.trigger});
}

class PointerLockDragAcceptDetails {
  final PointerDownEvent trigger;

  PointerLockDragAcceptDetails({required this.trigger});
}

class PointerLockDragUnlockDetails {
  final PointerDownEvent trigger;
  final bool canceled;

  PointerLockDragUnlockDetails({required this.trigger, this.canceled = false});
}

bool _acceptDefault(PointerLockDragAcceptDetails details) {
  return details.trigger.buttons & kPrimaryButton > 0;
}

class _PointerLockDragAreaState extends State<PointerLockDragArea>
    with WidgetsBindingObserver {
  _Session? _session;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final session = _session;
    _session = null;
    unawaited(session?.subscription?.cancel());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _endDrag(canceled: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: widget.onMove == null ? null : _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: (event) => _onPointerEnd(event, canceled: false),
      onPointerCancel: (event) => _onPointerEnd(event, canceled: true),
      child: widget.child,
    );
  }

  void _onPointerDown(PointerDownEvent event) {
    if (_session != null ||
        !widget.accept(PointerLockDragAcceptDetails(trigger: event))) {
      return;
    }
    final session = _Session(event);
    _session = session;
    widget.onLock?.call(PointerLockDragLockDetails(trigger: event));

    if (!widget.usePointerLock ||
        event.kind != PointerDeviceKind.mouse ||
        !pointerLock.isSupported) {
      return;
    }

    // Browser lock retargets events to the document body. Windows capture and
    // Linux can also lose or synthesize Flutter up events; let the backend end.
    session.unlocksAutomatically = kIsWeb ||
        !pointerLock.reportsPointerUpDownEventsReliably(
            windowsMode: widget.windowsMode);
    session.attemptingLock = true;
    try {
      session.subscription = pointerLock
          .createSession(
            windowsMode: widget.windowsMode,
            cursor: widget.cursor,
            unlockOnPointerUp: session.unlocksAutomatically,
            onLock: () {
              if (_session == session && session.attemptingLock) {
                session.locked = true;
              }
            },
          )
          .listen(
            (move) {
              if (_session == session && session.attemptingLock) {
                _move(session, move);
              }
            },
            onError: (Object error, StackTrace stack) => _fallBack(session),
            onDone: () {
              if (_session == session && session.attemptingLock) {
                _endDrag(canceled: false);
              }
            },
          );
    } catch (_) {
      _fallBack(session);
    }
  }

  void _fallBack(_Session session) {
    if (_session != session) return;
    session.attemptingLock = false;
    session.locked = false;
    unawaited(session.subscription?.cancel());
    session.subscription = null;
  }

  void _onPointerMove(PointerMoveEvent event) {
    final session = _session;
    if (session != null &&
        !session.locked &&
        event.pointer == session.downEvent.pointer) {
      _move(session, PointerLockMoveEvent(delta: event.delta));
    }
  }

  void _move(_Session session, PointerLockMoveEvent move) {
    if (move.delta != Offset.zero) {
      widget.onMove?.call(
          PointerLockDragMoveDetails(trigger: session.downEvent, move: move));
    }
  }

  void _onPointerEnd(PointerEvent event, {required bool canceled}) {
    final session = _session;
    if (session == null || event.pointer != session.downEvent.pointer) return;
    // Native Windows capture synthesizes cancellation when taking over. Its
    // backend owns release; ordinary touch/pen drags never take this path.
    if (!kIsWeb &&
        canceled &&
        session.attemptingLock &&
        session.unlocksAutomatically) {
      return;
    }
    if (session.locked && session.unlocksAutomatically && !canceled) return;
    _endDrag(canceled: canceled);
  }

  void _endDrag({required bool canceled}) {
    final session = _session;
    if (session == null) return;
    _session = null;
    session.attemptingLock = false;
    unawaited(session.subscription?.cancel());
    widget.onUnlock?.call(PointerLockDragUnlockDetails(
        trigger: session.downEvent, canceled: canceled));
  }
}

class _Session {
  final PointerDownEvent downEvent;
  StreamSubscription<PointerLockMoveEvent>? subscription;
  bool unlocksAutomatically = false;
  bool attemptingLock = false;
  bool locked = false;

  _Session(this.downEvent);
}
