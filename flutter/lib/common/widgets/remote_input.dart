import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';

import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/input_model.dart';

import './gestures.dart';

class RawKeyFocusScope extends StatelessWidget {
  final FocusNode? focusNode;
  final ValueChanged<bool>? onFocusChange;
  final InputModel inputModel;
  final Widget child;

  RawKeyFocusScope({
    this.focusNode,
    this.onFocusChange,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    // https://github.com/flutter/flutter/issues/154053
    final useRawKeyEvents = isLinux && !isWeb;
    // FIXME: On Windows, `AltGr` will generate `Alt` and `Control` key events,
    // while `Alt` and `Control` are separated key events for en-US input method.
    return FocusScope(
        autofocus: true,
        child: Focus(
            autofocus: true,
            canRequestFocus: true,
            focusNode: focusNode,
            onFocusChange: onFocusChange,
            onKey: useRawKeyEvents
                ? (FocusNode data, RawKeyEvent event) =>
                    inputModel.handleRawKeyEvent(event)
                : null,
            onKeyEvent: useRawKeyEvents
                ? null
                : (FocusNode node, KeyEvent event) =>
                    inputModel.handleKeyEvent(event),
            child: child));
  }
}

// For virtual mouse when using the mouse mode on mobile.
// Special hold-drag mode: one finger holds a button (left/right button), another finger pans.
// This flag is to override the scale gesture to a pan gesture.
bool isSpecialHoldDragActive = false;
// Cache the last focal point to calculate deltas in special hold-drag mode.
Offset _lastSpecialHoldDragFocalPoint = Offset.zero;

// Mobile touch mode: a single-finger vertical swipe scrolls the remote screen
// with the mouse wheel (like scrolling on a phone). A mostly horizontal swipe
// is ignored: finger operation has no mouse-pointer drag any more. A physical
// mouse keeps its own pointer path (see RawPointerMouseRegion).
enum _OneFingerSwipeMode { none, undecided, scroll, scrollX, ignored }

/// Shared latch set by the always-mounted OHOS 3-finger Listener in
/// remote_page.dart so 1-finger, 2-finger, and 3-finger vertical recognizers
/// stay completely silent until all fingers leave the screen.
bool ohosThreeFingerGestureLocked = false;

class RawTouchGestureDetectorRegion extends StatefulWidget {
  final Widget child;
  final FFI ffi;
  final bool isCamera;
  /// When true on HarmonyOS, single-finger swipe sends left-button drag
  /// (desktop box-select) instead of scroll wheel.
  final bool ohosDragSelectMode;
  /// When true on HarmonyOS (e.g. annotation pen-only mode), only finger
  /// [PointerDeviceKind.touch] events are accepted by this detector so stylus
  /// strokes never leak through as clicks/scrolls/drags on the remote PC.
  final bool ohosTouchOnly;
  late final InputModel inputModel = ffi.inputModel;
  late final FfiModel ffiModel = ffi.ffiModel;

  RawTouchGestureDetectorRegion({
    required this.child,
    required this.ffi,
    this.isCamera = false,
    this.ohosDragSelectMode = false,
    this.ohosTouchOnly = false,
  });

  @override
  State<RawTouchGestureDetectorRegion> createState() =>
      _RawTouchGestureDetectorRegionState();
}

/// touchMode only:
///   Tap -> left click at the tapped spot
///   LongPress -> right click at the pressed spot
///   (mobile, desktop peer) OneFinger vertical swipe -> mouse wheel scroll,
///     horizontal swipe -> ignored (no pointer drag by finger)
///   TwoFinger -> pan / zoom canvas
///
/// mouseMode only:
///   DoubleFiner -> right click
///   HoldDrag -> left drag
class _RawTouchGestureDetectorRegionState
    extends State<RawTouchGestureDetectorRegion> {
  Offset _cacheLongPressPosition = Offset(0, 0);
  // Timestamp of the last long press event.
  int _cacheLongPressPositionTs = 0;
  double _mouseScrollIntegral = 0; // mouse scroll speed controller
  double _scale = 1;

  // One-finger swipe-to-scroll tuning (logical pixels / seconds).
  // A wheel notch moves the remote content about 60 remote pixels. Converting
  // that through the canvas scale (logical pixels per remote pixel) makes the
  // content follow the finger about 1:1, the way scrolling feels on the pad.
  static const double _kRemotePixelsPerWheelNotch = 60.0;
  // Movement needed before deciding between scroll and drag.
  static const double _kSwipeDecisionSlop = 12.0;
  // Fling (inertia) after lifting the finger: kept short and capped so a quick
  // swipe glides a little instead of throwing the page far away.
  static const double _kSwipeFlingMinVelocity = 400.0;
  static const double _kSwipeFlingMaxVelocity = 2000.0;
  static const double _kSwipeFlingStopVelocity = 80.0;
  static const double _kSwipeFlingDecayPerSecond = 8.0;
  static const Duration _kSwipeFlingInterval = Duration(milliseconds: 16);

  double get _swipePixelsPerNotch =>
      (_kRemotePixelsPerWheelNotch * ffi.canvasModel.scale).clamp(8.0, 200.0);

  _OneFingerSwipeMode _oneFingerSwipeMode = _OneFingerSwipeMode.none;
  Offset _oneFingerSwipeStart = Offset.zero;
  Timer? _swipeFlingTimer;
  double _swipeFlingVelocity = 0; // logical px/s along active swipe axis
  bool _swipeFlingHorizontal = false;
  int _swipeFlingLastMs = 0;

  // Workaround tap down event when two fingers are used to scale(mobile)
  TapDownDetails? _lastTapDownDetails;

  PointerDeviceKind? lastDeviceKind;

  // For touch mode, onDoubleTap
  // `onDoubleTap()` does not provide the position of the tap event.
  Offset _lastPosOfDoubleTapDown = Offset.zero;
  bool _touchModePanStarted = false;
  Offset _doubleFinerTapPosition = Offset.zero;

  // For mouse mode, we need to block the events when the cursor is in a blocked area.
  // So we need to cache the last tap down position.
  Offset? _lastTapDownPositionForMouseMode;
  // Cache global position for onTap (which lacks position info).
  Offset? _lastTapDownGlobalPosition;

  FFI get ffi => widget.ffi;
  FfiModel get ffiModel => widget.ffiModel;
  InputModel get inputModel => widget.inputModel;
  bool get handleTouch => (isDesktop || isWebDesktop) || ffiModel.touchMode;
  SessionID get sessionId => ffi.sessionId;
  bool get canvasLocked => isMobile && ffi.canvasModel.locked;
  // Mobile touch mode with a desktop peer: one-finger swipe scrolls by default.
  // On HarmonyOS, users can toggle drag-select mode to send left-button drag
  // (desktop rubber-band box selection) instead of scrolling.
  bool get _singleFingerScrollEnabled =>
      isMobile &&
      !(isOhos && widget.ohosDragSelectMode) &&
      ffiModel.touchMode &&
      !ffiModel.isPeerMobile;

  @override
  void dispose() {
    _stopSwipeFling();
    super.dispose();
  }

  void _stopSwipeFling() {
    _swipeFlingTimer?.cancel();
    _swipeFlingTimer = null;
    _swipeFlingVelocity = 0;
  }

  // Convert finger travel (logical px along y) into wheel notches.
  // Positive dy (finger moves down) scrolls the content down, like a phone.
  void _emitWheelForDelta(double dy) {
    if (dy == 0) return;
    _mouseScrollIntegral += dy / _swipePixelsPerNotch;
    while (_mouseScrollIntegral >= 1) {
      _mouseScrollIntegral -= 1;
      inputModel.scroll(1);
    }
    while (_mouseScrollIntegral <= -1) {
      _mouseScrollIntegral += 1;
      inputModel.scroll(-1);
    }
  }

  // Convert finger travel (logical px along x) into horizontal wheel notches.
  // Positive dx (finger moves right) scrolls content with the finger, like a phone.
  void _emitWheelXForDelta(double dx) {
    if (dx == 0) return;
    _mouseScrollIntegral += dx / _swipePixelsPerNotch;
    while (_mouseScrollIntegral >= 1) {
      _mouseScrollIntegral -= 1;
      inputModel.scrollX(1);
    }
    while (_mouseScrollIntegral <= -1) {
      _mouseScrollIntegral += 1;
      inputModel.scrollX(-1);
    }
  }

  void _startSwipeFling(double velocity, {bool horizontal = false}) {
    _stopSwipeFling();
    if (velocity.abs() < _kSwipeFlingMinVelocity) return;
    _swipeFlingHorizontal = horizontal;
    _swipeFlingVelocity =
        velocity.clamp(-_kSwipeFlingMaxVelocity, _kSwipeFlingMaxVelocity);
    _swipeFlingLastMs = DateTime.now().millisecondsSinceEpoch;
    _swipeFlingTimer = Timer.periodic(_kSwipeFlingInterval, (timer) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final dt = (now - _swipeFlingLastMs) / 1000.0;
      _swipeFlingLastMs = now;
      if (dt <= 0) return;
      _swipeFlingVelocity *= exp(-_kSwipeFlingDecayPerSecond * dt);
      if (_swipeFlingVelocity.abs() < _kSwipeFlingStopVelocity) {
        _stopSwipeFling();
        return;
      }
      if (_swipeFlingHorizontal) {
        _emitWheelXForDelta(_swipeFlingVelocity * dt);
      } else {
        _emitWheelForDelta(_swipeFlingVelocity * dt);
      }
    });
  }

  // Decide on the first real movement whether the swipe scrolls vertically
  // or horizontally. No button is ever pressed by a finger drag.
  _OneFingerSwipeMode _resolveOneFingerSwipe(DragUpdateDetails d) {
    final total = d.localPosition - _oneFingerSwipeStart;
    if (total.distance < _kSwipeDecisionSlop) {
      return _OneFingerSwipeMode.undecided;
    }
    if (total.dy.abs() >= total.dx.abs()) {
      _oneFingerSwipeMode = _OneFingerSwipeMode.scroll;
      _mouseScrollIntegral = 0;
    } else {
      _oneFingerSwipeMode = _OneFingerSwipeMode.scrollX;
      _mouseScrollIntegral = 0;
    }
    return _oneFingerSwipeMode;
  }

  @override
  Widget build(BuildContext context) {
    return RawGestureDetector(
      key: ValueKey<bool>(widget.ohosTouchOnly),
      child: widget.child,
      gestures: makeGestures(context),
    );
  }

  bool isNotTouchBasedDevice() {
    if (widget.ohosTouchOnly) return false;
    return !kTouchBasedDeviceKinds.contains(lastDeviceKind);
  }

  // Mobile, mouse mode.
  // Check if should block the mouse tap event (`_lastTapDownPositionForMouseMode`).
  bool shouldBlockMouseModeEvent() {
    return _lastTapDownPositionForMouseMode != null &&
        ffi.cursorModel.shouldBlock(_lastTapDownPositionForMouseMode!.dx,
            _lastTapDownPositionForMouseMode!.dy);
  }

  bool get _ohosThreeFingerBlocked => isOhos && ohosThreeFingerGestureLocked;

  onTapDown(TapDownDetails d) async {
    if (isOhos && widget.ohosTouchOnly) {
      debugPrint(
          'ohosTouchOnly onTapDown kind=${d.kind} pos=${d.localPosition} blocked=$_ohosThreeFingerBlocked touch=${ffiModel.touchMode}');
    }
    if (_ohosThreeFingerBlocked) return;
    _stopSwipeFling();
    lastDeviceKind = d.kind;
    _lastTapDownGlobalPosition = d.globalPosition;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      // Desktop or mobile "Touch mode"
      _lastTapDownDetails = d;
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onTapUp(TapUpDetails d) async {
    final TapDownDetails? lastTapDownDetails = _lastTapDownDetails;
    _lastTapDownDetails = null;
    if (_ohosThreeFingerBlocked) return;
    if (isNotTouchBasedDevice()) {
      return;
    }
    // Filter duplicate touch tap events on iOS (Magic Mouse issue).
    if (inputModel.shouldIgnoreTouchTap(d.globalPosition)) {
      return;
    }
    if (handleTouch) {
      final isMoved =
          await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
      if (isMoved) {
        // If pan already handled 'down', don't send it again.
        if (lastTapDownDetails != null && !_touchModePanStarted) {
          await inputModel.tapDown(MouseButtons.left);
        }
        await inputModel.tapUp(MouseButtons.left);
        // Let the page decide whether the soft keyboard should follow this tap
        // (e.g. the tapped spot turned out to be a text field).
        ffiModel.onRemoteTap?.call(d.localPosition);
      }
    }
  }

  onTap() async {
    if (_ohosThreeFingerBlocked) return;
    if (isNotTouchBasedDevice()) {
      return;
    }
    // Filter duplicate touch tap events on iOS (Magic Mouse issue).
    final lastPos = _lastTapDownGlobalPosition;
    if (lastPos != null && inputModel.shouldIgnoreTouchTap(lastPos)) {
      return;
    }
    if (!handleTouch) {
      // Cannot use `_lastTapDownDetails` because Flutter calls `onTapUp` before `onTap`, clearing the cached details.
      // Using `_lastTapDownPositionForMouseMode` instead.
      if (shouldBlockMouseModeEvent()) {
        return;
      }
      // Mobile, "Mouse mode"
      await inputModel.tap(MouseButtons.left);
    }
  }

  onDoubleTapDown(TapDownDetails d) async {
    if (_ohosThreeFingerBlocked) return;
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onDoubleTap() async {
    if (_ohosThreeFingerBlocked) return;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (ffiModel.touchMode && ffi.cursorModel.lastIsBlocked) {
      return;
    }
    if (handleTouch &&
        !ffi.cursorModel.isInRemoteRect(_lastPosOfDoubleTapDown)) {
      return;
    }
    // Check if the position is in a blocked area when using the mouse mode.
    if (!handleTouch) {
      if (shouldBlockMouseModeEvent()) {
        return;
      }
    }
    await inputModel.tap(MouseButtons.left);
    await inputModel.tap(MouseButtons.left);
  }

  onLongPressDown(LongPressDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      _cacheLongPressPosition = d.localPosition;
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }
      _cacheLongPressPositionTs = DateTime.now().millisecondsSinceEpoch;
      if (ffiModel.isPeerMobile) {
        await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
        await inputModel.tapDown(MouseButtons.left);
      }
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onLongPressUp() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      await inputModel.tapUp(MouseButtons.left);
    }
  }

  // for mobiles
  onLongPress() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!ffi.ffiModel.isPeerMobile) {
      if (handleTouch) {
        final isMoved = await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
        if (!isMoved) {
          return;
        }
      } else {
        if (shouldBlockMouseModeEvent()) {
          return;
        }
      }
      await inputModel.tap(MouseButtons.right);
    } else {
      // It's better to send a message to tell the controlled device that the long press event is triggered.
      // We're now using a `TimerTask` in `InputService.kt` to decide whether to trigger the long press event.
      // It's not accurate and it's better to use the same detection logic in the controlling side.
    }
  }

  onLongPressMoveUpdate(LongPressMoveUpdateDetails d) async {
    if (!ffiModel.isPeerMobile || isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    }
  }

  onDoubleFinerTapDown(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    _doubleFinerTapPosition = d.localPosition;
    // ignore for desktop and mobile
  }

  onDoubleFinerTap(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }

    // mobile mouse mode or desktop touch screen
    final isMobileMouseMode = isMobile && !ffiModel.touchMode;
    // We can't use `d.localPosition` here because it's always (0, 0) on desktop.
    final isDesktopInRemoteRect = (isDesktop || isWebDesktop) &&
        ffi.cursorModel.isInRemoteRect(_doubleFinerTapPosition);
    if (isMobileMouseMode || isDesktopInRemoteRect) {
      await inputModel.tap(MouseButtons.right);
    }
  }

  onHoldDragStart(DragStartDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      if (isSpecialHoldDragActive) return;
      await inputModel.sendMouse('down', MouseButtons.left);
    }
  }

  onHoldDragUpdate(DragUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      if (isSpecialHoldDragActive) return;
      await ffi.cursorModel.updatePan(d.delta, d.localPosition, handleTouch);
    }
  }

  onHoldDragEnd(DragEndDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      await inputModel.sendMouse('up', MouseButtons.left);
    }
  }

  onOneFingerPanStart(BuildContext context, DragStartDetails d) async {
    final TapDownDetails? lastTapDownDetails = _lastTapDownDetails;
    _lastTapDownDetails = null;
    lastDeviceKind = d.kind ?? lastDeviceKind;
    if (isOhos && widget.ohosTouchOnly) {
      debugPrint(
          'ohosTouchOnly onOneFingerPanStart kind=${d.kind} last=$lastDeviceKind scroll=$_singleFingerScrollEnabled pos=${d.localPosition}');
    }
    if (isNotTouchBasedDevice()) {
      return;
    }
    _oneFingerSwipeMode = _OneFingerSwipeMode.none;
    _stopSwipeFling();
    if (handleTouch) {
      if (_singleFingerScrollEnabled) {
        // Mobile touch mode: scroll with a vertical swipe, drag with a
        // horizontal one. Decided on the first update, no button pressed yet.
        final startPos = lastTapDownDetails?.localPosition ?? d.localPosition;
        if (ffi.cursorModel.shouldBlock(startPos.dx, startPos.dy)) {
          return;
        }
        if (!ffi.cursorModel.isInRemoteRect(startPos)) {
          return;
        }
        _oneFingerSwipeStart = startPos;
        _mouseScrollIntegral = 0;
        _touchModePanStarted = true;
        _oneFingerSwipeMode = _OneFingerSwipeMode.undecided;
        // Put the remote cursor under the finger so the wheel scrolls the
        // window under the finger.
        ffi.cursorModel.move(startPos.dx, startPos.dy);
        return;
      }
      if (lastTapDownDetails != null) {
        await ffi.cursorModel.move(lastTapDownDetails.localPosition.dx,
            lastTapDownDetails.localPosition.dy);
      }
      if (ffi.cursorModel.shouldBlock(d.localPosition.dx, d.localPosition.dy)) {
        return;
      }
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }

      _touchModePanStarted = true;
      if (isDesktop || isWebDesktop) {
        ffi.cursorModel.trySetRemoteWindowCoords();
      }

      // Workaround for the issue that the first pan event is sent a long time after the start event.
      // If the time interval between the start event and the first pan event is less than 500ms,
      // we consider to use the long press position as the start position.
      //
      // TODO: We should find a better way to send the first pan event as soon as possible.
      if (DateTime.now().millisecondsSinceEpoch - _cacheLongPressPositionTs <
          500) {
        await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
      }
      // In relative mouse mode, skip mouse down - only send movement via sendMobileRelativeMouseMove
      if (!inputModel.relativeMouseMode.value) {
        await inputModel.sendMouse('down', MouseButtons.left);
      }
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    } else {
      final offset = ffi.cursorModel.offset;
      final cursorX = offset.dx;
      final cursorY = offset.dy;
      final visible =
          ffi.cursorModel.getVisibleRect().inflate(1); // extend edges
      final size = MediaQueryData.fromView(View.of(context)).size;
      if (!visible.contains(Offset(cursorX, cursorY))) {
        await ffi.cursorModel.move(size.width / 2, size.height / 2);
      }
    }
  }

  onOneFingerPanUpdate(DragUpdateDetails d) async {
    if (_ohosThreeFingerBlocked) {
      _stopSwipeFling();
      _oneFingerSwipeMode = _OneFingerSwipeMode.none;
      _touchModePanStarted = false;
      return;
    }
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (_oneFingerSwipeMode == _OneFingerSwipeMode.undecided) {
      final mode = _resolveOneFingerSwipe(d);
      if (mode == _OneFingerSwipeMode.scroll) {
        _emitWheelForDelta(d.delta.dy);
      } else if (mode == _OneFingerSwipeMode.scrollX) {
        _emitWheelXForDelta(d.delta.dx);
      }
      return;
    }
    if (_oneFingerSwipeMode == _OneFingerSwipeMode.scroll) {
      _emitWheelForDelta(d.delta.dy);
      return;
    }
    if (_oneFingerSwipeMode == _OneFingerSwipeMode.scrollX) {
      _emitWheelXForDelta(d.delta.dx);
      return;
    }
    if (_oneFingerSwipeMode == _OneFingerSwipeMode.ignored) {
      return;
    }
    if (ffi.cursorModel.shouldBlock(d.localPosition.dx, d.localPosition.dy)) {
      return;
    }
    if (handleTouch && !_touchModePanStarted) {
      return;
    }
    // In relative mouse mode, send delta directly without position tracking.
    if (inputModel.relativeMouseMode.value) {
      await inputModel.sendMobileRelativeMouseMove(d.delta.dx, d.delta.dy);
    } else {
      await ffi.cursorModel.updatePan(d.delta, d.localPosition, handleTouch);
    }
  }

  onOneFingerPanEnd(DragEndDetails d) async {
    final swipeMode = _oneFingerSwipeMode;
    _oneFingerSwipeMode = _OneFingerSwipeMode.none;
    _touchModePanStarted = false;
    if (_ohosThreeFingerBlocked) {
      _stopSwipeFling();
      return;
    }
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isDesktop || isWebDesktop) {
      ffi.cursorModel.clearRemoteWindowCoords();
    }
    if (swipeMode == _OneFingerSwipeMode.scroll) {
      // Keep scrolling for a while after the finger lifts, like a phone fling.
      _startSwipeFling(d.velocity.pixelsPerSecond.dy);
      return;
    }
    if (swipeMode == _OneFingerSwipeMode.scrollX) {
      _startSwipeFling(d.velocity.pixelsPerSecond.dx, horizontal: true);
      return;
    }
    if (handleTouch) {
      // A swipe that was never classified, or was a horizontal swipe that
      // finger operation ignores, never pressed a button.
      if (swipeMode == _OneFingerSwipeMode.undecided ||
          swipeMode == _OneFingerSwipeMode.ignored) {
        return;
      }
      // In relative mouse mode, skip mouse up - matches the skipped mouse down in onOneFingerPanStart
      if (!inputModel.relativeMouseMode.value) {
        await inputModel.sendMouse('up', MouseButtons.left);
      }
    }
  }

  // Reset `_touchModePanStarted` if the one-finger pan gesture is cancelled
  // or rejected by the gesture arena. Without this, the flag can remain
  // stuck in the "started" state and cause issues such as the Magic Mouse
  // double-click problem on iPad with magic mouse.
  onOneFingerPanCancel() {
    _oneFingerSwipeMode = _OneFingerSwipeMode.none;
    _touchModePanStarted = false;
  }

  // scale + pan event
  onTwoFingerScaleStart(ScaleStartDetails d) {
    _stopSwipeFling();
    _lastTapDownDetails = null;
    // A second finger takes over: drop a pending one-finger swipe.
    _oneFingerSwipeMode = _OneFingerSwipeMode.none;
    _touchModePanStarted = false;
    if (_ohosThreeFingerBlocked) return;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isSpecialHoldDragActive) {
      // Initialize the last focal point to calculate deltas manually.
      _lastSpecialHoldDragFocalPoint = d.focalPoint;
    }
  }

  onTwoFingerScaleUpdate(ScaleUpdateDetails d) async {
    if (_ohosThreeFingerBlocked || (isOhos && d.pointerCount >= 3)) {
      _stopSwipeFling();
      return;
    }
    if (isNotTouchBasedDevice()) {
      return;
    }

    // If in special drag mode, perform a pan instead of a scale.
    if (isSpecialHoldDragActive) {
      // Calculate delta manually to avoid the jumpy behavior.
      final delta = d.focalPoint - _lastSpecialHoldDragFocalPoint;
      _lastSpecialHoldDragFocalPoint = d.focalPoint;
      await ffi.cursorModel.updatePan(delta * 2.0, d.focalPoint, handleTouch);
      return;
    }

    if (canvasLocked) return;

    if ((isDesktop || isWebDesktop)) {
      final scale = ((d.scale - _scale) * 1000).toInt();
      _scale = d.scale;

      if (scale != 0) {
        if (widget.isCamera) return;
        await bind.sessionSendPointer(
            sessionId: sessionId,
            msg: json.encode(
                PointerEventToRust(kPointerEventKindTouch, 'scale', scale)
                    .toJson()));
      }
    } else {
      // mobile
      ffi.canvasModel.updateScale(d.scale / _scale, d.focalPoint);
      _scale = d.scale;
      ffi.canvasModel.panX(d.focalPointDelta.dx);
      ffi.canvasModel.panY(d.focalPointDelta.dy);
    }
  }

  onTwoFingerScaleEnd(ScaleEndDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if ((isDesktop || isWebDesktop)) {
      if (widget.isCamera) return;
      await bind.sessionSendPointer(
          sessionId: sessionId,
          msg: json.encode(
              PointerEventToRust(kPointerEventKindTouch, 'scale', 0).toJson()));
    } else {
      // mobile
      _scale = 1;
      _oneFingerSwipeMode = _OneFingerSwipeMode.none;
      _touchModePanStarted = false;
      // No idea why we need to set the view style to "" here.
      // bind.sessionSetViewStyle(sessionId: sessionId, value: "");
    }
    if (_ohosThreeFingerBlocked) return;
    if (!isSpecialHoldDragActive) {
      await inputModel.sendMouse('up', MouseButtons.left);
    }
  }

  get onHoldDragCancel => null;
  get onThreeFingerVerticalDragUpdate =>
      (ffi.ffiModel.isPeerAndroid || isOhos)
          ? null
          : (d) {
          _mouseScrollIntegral += d.delta.dy / 4;
          if (_mouseScrollIntegral > 1) {
            inputModel.scroll(1);
            _mouseScrollIntegral = 0;
          } else if (_mouseScrollIntegral < -1) {
            inputModel.scroll(-1);
            _mouseScrollIntegral = 0;
          }
        };

  makeGestures(BuildContext context) {
    final supportedDevices = widget.ohosTouchOnly
        ? const <PointerDeviceKind>{PointerDeviceKind.touch}
        : null;
    return <Type, GestureRecognizerFactory>{
      // Official
      TapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              () => TapGestureRecognizer(supportedDevices: supportedDevices),
              (instance) {
        instance
          ..onTapDown = onTapDown
          ..onTapUp = onTapUp
          ..onTap = onTap;
      }),
      DoubleTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleTapGestureRecognizer>(
              () => DoubleTapGestureRecognizer(
                  supportedDevices: supportedDevices), (instance) {
        instance
          ..onDoubleTapDown = onDoubleTapDown
          ..onDoubleTap = onDoubleTap;
      }),
      LongPressGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(
                  supportedDevices: supportedDevices), (instance) {
        instance
          ..onLongPressDown = onLongPressDown
          ..onLongPressUp = onLongPressUp
          ..onLongPress = onLongPress
          ..onLongPressMoveUpdate = onLongPressMoveUpdate;
      }),
      // Customized
      HoldTapMoveGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<HoldTapMoveGestureRecognizer>(
              () => HoldTapMoveGestureRecognizer(
                  supportedDevices: supportedDevices),
              (instance) => instance
                ..onHoldDragStart = onHoldDragStart
                ..onHoldDragUpdate = onHoldDragUpdate
                ..onHoldDragCancel = onHoldDragCancel
                ..onHoldDragEnd = onHoldDragEnd),
      DoubleFinerTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleFinerTapGestureRecognizer>(
              () => DoubleFinerTapGestureRecognizer(
                  supportedDevices: supportedDevices), (instance) {
        instance
          ..onDoubleFinerTap = onDoubleFinerTap
          ..onDoubleFinerTapDown = onDoubleFinerTapDown;
      }),
      CustomTouchGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<CustomTouchGestureRecognizer>(
              () => CustomTouchGestureRecognizer(
                  supportedDevices: supportedDevices), (instance) {
        instance.onOneFingerPanStart =
            (DragStartDetails d) => onOneFingerPanStart(context, d);
        instance
          ..onOneFingerPanUpdate = onOneFingerPanUpdate
          ..onOneFingerPanEnd = onOneFingerPanEnd
          ..onOneFingerPanCancel = onOneFingerPanCancel
          ..onTwoFingerScaleStart = onTwoFingerScaleStart
          ..onTwoFingerScaleUpdate = onTwoFingerScaleUpdate
          ..onTwoFingerScaleEnd = onTwoFingerScaleEnd
          ..onThreeFingerVerticalDragUpdate = onThreeFingerVerticalDragUpdate;
      }),
    };
  }
}

class RawPointerMouseRegion extends StatelessWidget {
  final InputModel inputModel;
  final Widget child;
  final MouseCursor? cursor;
  final PointerEnterEventListener? onEnter;
  final PointerExitEventListener? onExit;
  final PointerDownEventListener? onPointerDown;
  final PointerUpEventListener? onPointerUp;
  final bool Function(Offset globalPosition)? blockPointerAt;

  RawPointerMouseRegion({
    this.onEnter,
    this.onExit,
    this.cursor,
    this.onPointerDown,
    this.onPointerUp,
    this.blockPointerAt,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: (evt) {
        if (blockPointerAt?.call(evt.position) == true) return;
        inputModel.onPointHoverImage(evt);
      },
      onPointerDown: (evt) {
        if (blockPointerAt?.call(evt.position) == true) return;
        onPointerDown?.call(evt);
        inputModel.onPointDownImage(evt);
      },
      onPointerUp: (evt) {
        if (blockPointerAt?.call(evt.position) == true) return;
        onPointerUp?.call(evt);
        inputModel.onPointUpImage(evt);
      },
      onPointerMove: (evt) {
        if (blockPointerAt?.call(evt.position) == true) return;
        inputModel.onPointMoveImage(evt);
      },
      onPointerSignal: (evt) {
        if (blockPointerAt?.call(evt.position) == true) return;
        inputModel.onPointerSignalImage(evt);
      },
      onPointerPanZoomStart: inputModel.onPointerPanZoomStart,
      onPointerPanZoomUpdate: inputModel.onPointerPanZoomUpdate,
      onPointerPanZoomEnd: inputModel.onPointerPanZoomEnd,
      child: MouseRegion(
        cursor: inputModel.isViewOnly
            ? MouseCursor.defer
            : (cursor ?? MouseCursor.defer),
        onEnter: onEnter,
        onExit: onExit,
        child: child,
      ),
    );
  }
}

class CameraRawPointerMouseRegion extends StatelessWidget {
  final InputModel inputModel;
  final Widget child;
  final PointerEnterEventListener? onEnter;
  final PointerExitEventListener? onExit;
  final PointerDownEventListener? onPointerDown;
  final PointerUpEventListener? onPointerUp;

  CameraRawPointerMouseRegion({
    this.onEnter,
    this.onExit,
    this.onPointerDown,
    this.onPointerUp,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: (evt) {
        final offset = evt.position;
        double x = offset.dx;
        double y = max(0.0, offset.dy);
        inputModel.handlePointerDevicePos(
            kPointerEventKindMouse, x, y, true, kMouseEventTypeDefault);
      },
      onPointerDown: (evt) {
        onPointerDown?.call(evt);
      },
      onPointerUp: (evt) {
        onPointerUp?.call(evt);
      },
      child: MouseRegion(
        cursor: MouseCursor.defer,
        onEnter: onEnter,
        onExit: onExit,
        child: child,
      ),
    );
  }
}
