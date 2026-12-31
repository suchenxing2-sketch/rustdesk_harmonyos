import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';

/// Current remote canvas viewport transform (screen = canvas * scale + origin).
class OhosInkViewport {
  final Offset origin;
  final double scale;
  const OhosInkViewport({required this.origin, required this.scale});

  double get safeScale => scale > 0.001 ? scale : 1.0;

  Offset screenToCanvas(Offset screenPt) =>
      Offset((screenPt.dx - origin.dx) / safeScale,
          (screenPt.dy - origin.dy) / safeScale);
}

/// Eraser behavior mode on the local whiteboard overlay.
enum OhosEraserMode {
  /// True partial eraser: erases only the ink area touched (via BlendMode.clear).
  partial,

  /// Original whole-stroke eraser: removes any entire stroke touched.
  stroke,
}

/// A single ink or partial-eraser stroke stored in remote-canvas coordinates so
/// zooming and panning move the ink in exact lockstep with the remote desktop.
class OhosInkStroke {
  final Color color;
  final double width; // stored in canvas units
  final bool isEraser;
  final List<Offset> points = <Offset>[]; // stored in canvas coordinates

  OhosInkStroke({
    required this.color,
    required this.width,
    this.isEraser = false,
  });
}

/// Controller so strokes and tool settings survive toggling the annotation bar.
class OhosInkController {
  final List<OhosInkStroke> strokes = <OhosInkStroke>[];
  final ValueNotifier<int> revision = ValueNotifier<int>(0);
  Color color = const Color(0xFFEF4444); // Whiteboard red default
  double penWidth = 2.5; // screen px at drawing time (0.1 .. 10.0)
  double eraserWidth = 28.0; // screen px at erasing time (8 .. 72)
  bool eraserActive = false;
  OhosEraserMode eraserMode = OhosEraserMode.partial;
  bool penOnly = false; // true = stylus draws, fingers operate PC; false = stylus + finger draw
  bool showOnPc = false; // true = show accumulated strokes on PC transparent overlay
  bool remoteVisible = true; // false when bound PC app/desktop/tab is hidden or switched away
  Offset scrollOffset = Offset.zero; // accumulated canvas offset from scrolling
  GlobalKey? toolbarKey;

  /// Live eraser preview ring in screen coordinates (null when not dragging).
  Offset? activeEraserScreenPos;

  /// Handles stylus drawing/erasing when invoked from a parent Listener in
  /// penOnly mode (where the ink CustomPaint is wrapped in IgnorePointer so
  /// fingers go straight to the remote desktop with zero interference).
  OhosInkStroke? _externalActiveStroke;
  int? _externalActivePointer;

  void handleStylusDown(PointerDownEvent e, OhosInkViewport vp) {
    if (!penOnly) return;
    if (e.kind != PointerDeviceKind.stylus &&
        e.kind != PointerDeviceKind.invertedStylus) return;
    if (isGlobalPointOverToolbar(e.position)) return;
    if (_externalActivePointer != null && _externalActivePointer != e.pointer) {
      return;
    }
    _externalActivePointer = e.pointer;
    final scale = vp.safeScale;
    final canvasPos = vp.screenToCanvas(e.localPosition) - scrollOffset;
    final isEraser =
        eraserActive || e.kind == PointerDeviceKind.invertedStylus;
    if (isEraser) {
      activeEraserScreenPos = e.localPosition;
      if (eraserMode == OhosEraserMode.stroke) {
        _externalActiveStroke = null;
        eraseWholeStrokeAt(canvasPos,
            canvasRadius: (eraserWidth * 0.5) / scale);
        notify();
      } else {
        final s = OhosInkStroke(
          color: Colors.transparent,
          width: eraserWidth / scale,
          isEraser: true,
        );
        s.points.add(canvasPos);
        _externalActiveStroke = s;
        strokes.add(s);
        notify();
      }
      return;
    }
    activeEraserScreenPos = null;
    final stroke = OhosInkStroke(
      color: color,
      width: penWidth / scale,
      isEraser: false,
    );
    stroke.points.add(canvasPos);
    _externalActiveStroke = stroke;
    strokes.add(stroke);
    notify();
  }

  void handleStylusMove(PointerMoveEvent e, OhosInkViewport vp) {
    if (_externalActivePointer != e.pointer) return;
    final scale = vp.safeScale;
    final canvasPos = vp.screenToCanvas(e.localPosition) - scrollOffset;
    final isEraser =
        eraserActive || e.kind == PointerDeviceKind.invertedStylus;
    if (isEraser) {
      activeEraserScreenPos = e.localPosition;
      if (eraserMode == OhosEraserMode.stroke) {
        eraseWholeStrokeAt(canvasPos,
            canvasRadius: (eraserWidth * 0.5) / scale);
        notify();
        return;
      }
    }
    final stroke = _externalActiveStroke;
    if (stroke == null) return;
    if (stroke.points.isNotEmpty) {
      final last = stroke.points.last;
      final minDist = 1.0 / scale;
      final dx = canvasPos.dx - last.dx;
      final dy = canvasPos.dy - last.dy;
      if (dx * dx + dy * dy < minDist * minDist) {
        if (isEraser) notify();
        return;
      }
    }
    stroke.points.add(canvasPos);
    notify();
  }

  void handleStylusUp(PointerEvent e) {
    if (_externalActivePointer != e.pointer) return;
    _externalActivePointer = null;
    _externalActiveStroke = null;
    if (activeEraserScreenPos != null) {
      activeEraserScreenPos = null;
      notify();
    }
  }

  void notify() => revision.value++;

  bool isGlobalPointOverToolbar(Offset globalPos) {
    final box = toolbarKey?.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return false;
    final rect = (box.localToGlobal(Offset.zero) & box.size).inflate(4.0);
    return rect.contains(globalPos);
  }

  void addScrollDelta(Offset canvasDelta) {
    if (strokes.isEmpty) return;
    if (canvasDelta.dx == 0 && canvasDelta.dy == 0) return;
    scrollOffset += canvasDelta;
    notify();
  }

  void setScrollOffset(Offset offset) {
    if (scrollOffset == offset) return;
    scrollOffset = offset;
    notify();
  }

  void setRemoteVisible(bool visible) {
    if (remoteVisible == visible) return;
    remoteVisible = visible;
    notify();
  }

  void undo() {
    if (strokes.isEmpty) return;
    strokes.removeLast();
    notify();
  }

  void clear() {
    if (strokes.isEmpty && scrollOffset == Offset.zero && remoteVisible) return;
    strokes.clear();
    scrollOffset = Offset.zero;
    remoteVisible = true;
    notify();
  }

  /// Removes entire strokes whose geometry passes within [canvasRadius] of [canvasPos].
  bool eraseWholeStrokeAt(Offset canvasPos, {required double canvasRadius}) {
    final r2 = canvasRadius * canvasRadius;
    final before = strokes.length;
    strokes.removeWhere((s) {
      if (s.isEraser) return false;
      for (int i = 0; i < s.points.length; i++) {
        final p = s.points[i];
        final dx = p.dx - canvasPos.dx;
        final dy = p.dy - canvasPos.dy;
        if (dx * dx + dy * dy <= r2) {
          return true;
        }
        if (i > 0 && _distToSegmentSq(canvasPos, s.points[i - 1], p) <= r2) {
          return true;
        }
      }
      return false;
    });
    if (strokes.length != before) {
      notify();
      return true;
    }
    return false;
  }

  static double _distToSegmentSq(Offset p, Offset a, Offset b) {
    final vx = b.dx - a.dx;
    final vy = b.dy - a.dy;
    final wx = p.dx - a.dx;
    final wy = p.dy - a.dy;
    final lenSq = vx * vx + vy * vy;
    if (lenSq <= 0.0001) {
      return wx * wx + wy * wy;
    }
    final t = ((wx * vx + wy * vy) / lenSq).clamp(0.0, 1.0);
    final px = a.dx + t * vx;
    final py = a.dy + t * vy;
    final dx = p.dx - px;
    final dy = p.dy - py;
    return dx * dx + dy * dy;
  }

  void dispose() {
    revision.dispose();
  }
}

/// Local zero-latency Seewo-whiteboard-style annotation overlay anchored to the
/// remote desktop canvas transform (zoom & pan carry all ink strokes seamlessly).
class OhosInkOverlay extends StatefulWidget {
  final OhosInkController controller;
  final Listenable canvasListenable;
  final OhosInkViewport Function() getViewport;
  final VoidCallback onClose;
  final Future<void> Function()? onSaveToGallery;
  final Future<void> Function()? onSendToPc;
  final VoidCallback? onResetFit;
  final ValueChanged<bool>? onPenOnlyChanged;
  final ValueChanged<bool>? onToggleShowOnPc;
  final void Function(double scaleDelta, Offset focalPoint, Offset panDelta)?
      onTwoFingerTransform;

  const OhosInkOverlay({
    super.key,
    required this.controller,
    required this.canvasListenable,
    required this.getViewport,
    required this.onClose,
    this.onSaveToGallery,
    this.onSendToPc,
    this.onResetFit,
    this.onPenOnlyChanged,
    this.onToggleShowOnPc,
    this.onTwoFingerTransform,
  });

  @override
  State<OhosInkOverlay> createState() => _OhosInkOverlayState();
}

class _OhosInkOverlayState extends State<OhosInkOverlay> {
  static const List<Color> _palette = <Color>[
    Color(0xFFEF4444), // red
    Color(0xFF3B82F6), // blue
    Color(0xFFFACC15), // yellow
    Color(0xFF22C55E), // green
    Color(0xFF111827), // black
    Color(0xFFFFFFFF), // white
  ];

  // Thickest preset is 5.0, stepping downward; slider covers 0.1 .. 10.0 @ 0.1 step.
  static const List<double> _penPresets = <double>[1.0, 2.0, 3.5, 5.0];
  static const List<double> _eraserPresets = <double>[14.0, 26.0, 42.0, 60.0];

  OhosInkStroke? _activeStroke;
  int? _activePointer;
  Offset? _toolbarPos;
  bool _saving = false;
  // Expandable sub-panel under toolbar: null | 'pen' | 'eraser'
  String? _openPanel;

  // Built-in two-finger pinch-zoom & pan tracking so zooming works reliably
  // regardless of penOnly mode or connected Bluetooth mouse.
  final Map<int, Offset> _touchPoints = <int, Offset>{};
  double? _lastPinchDist;
  Offset? _lastPinchCenter;
  bool _pinching = false;
  final GlobalKey _toolbarKey = GlobalKey();
  late Listenable _mergedRepaint;

  @override
  void initState() {
    super.initState();
    widget.controller.toolbarKey = _toolbarKey;
    _mergedRepaint = Listenable.merge(
        <Listenable>[widget.controller.revision, widget.canvasListenable]);
  }

  @override
  void didUpdateWidget(covariant OhosInkOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      if (oldWidget.controller.toolbarKey == _toolbarKey) {
        oldWidget.controller.toolbarKey = null;
      }
      widget.controller.toolbarKey = _toolbarKey;
    }
    if (oldWidget.controller.revision != widget.controller.revision ||
        oldWidget.canvasListenable != widget.canvasListenable) {
      _mergedRepaint = Listenable.merge(
          <Listenable>[widget.controller.revision, widget.canvasListenable]);
    }
  }

  @override
  void dispose() {
    if (widget.controller.toolbarKey == _toolbarKey) {
      widget.controller.toolbarKey = null;
    }
    super.dispose();
  }

  bool _isStylus(PointerDeviceKind kind) =>
      kind == PointerDeviceKind.stylus ||
      kind == PointerDeviceKind.invertedStylus;

  bool _shouldDrawWith(PointerEvent e) {
    if (_isStylus(e.kind)) return true;
    if (widget.controller.penOnly) return false;
    return e.kind == PointerDeviceKind.touch && !_pinching;
  }

  void _cancelActiveStrokeIfTiny() {
    final s = _activeStroke;
    if (s != null && s.points.length <= 4) {
      widget.controller.strokes.remove(s);
    }
    _activePointer = null;
    _activeStroke = null;
    widget.controller.activeEraserScreenPos = null;
    widget.controller.notify();
  }

  void _updatePinchStateOnDown(PointerDownEvent e) {
    if (e.kind != PointerDeviceKind.touch) return;
    _touchPoints[e.pointer] = e.localPosition;
    if (_touchPoints.length >= 2) {
      if (_activePointer != null && _touchPoints.containsKey(_activePointer)) {
        _cancelActiveStrokeIfTiny();
      } else {
        widget.controller.activeEraserScreenPos = null;
      }
      _pinching = true;
      final pts = _touchPoints.values.take(2).toList();
      _lastPinchDist = (pts[0] - pts[1]).distance;
      _lastPinchCenter = (pts[0] + pts[1]) * 0.5;
    }
  }

  void _updatePinchOnMove(PointerMoveEvent e) {
    if (e.kind != PointerDeviceKind.touch) return;
    if (!_touchPoints.containsKey(e.pointer)) return;
    _touchPoints[e.pointer] = e.localPosition;
    if (_touchPoints.length < 2) return;
    final pts = _touchPoints.values.take(2).toList();
    final dist = (pts[0] - pts[1]).distance;
    final center = (pts[0] + pts[1]) * 0.5;
    if (_lastPinchDist != null &&
        _lastPinchCenter != null &&
        _lastPinchDist! > 10.0 &&
        dist > 10.0) {
      final scaleDelta = (dist / _lastPinchDist!).clamp(0.75, 1.35);
      final panDelta = center - _lastPinchCenter!;
      widget.onTwoFingerTransform?.call(scaleDelta, center, panDelta);
    }
    _lastPinchDist = dist;
    _lastPinchCenter = center;
  }

  void _updatePinchOnUp(PointerEvent e) {
    if (e.kind != PointerDeviceKind.touch) return;
    _touchPoints.remove(e.pointer);
    if (_touchPoints.length < 2) {
      _lastPinchDist = null;
      _lastPinchCenter = null;
      if (_touchPoints.isEmpty) {
        _pinching = false;
      }
    }
  }

  void _onPointerDown(PointerDownEvent e) {
    if (_openPanel != null) {
      setState(() => _openPanel = null);
    }
    // In penOnly mode, all touch gestures (1-finger control & 2-finger zoom/pan)
    // belong exclusively to the underlying RawTouchGestureDetectorRegion.
    if (!widget.controller.penOnly) {
      _updatePinchStateOnDown(e);
      if (_pinching) return;
    }
    if (!_shouldDrawWith(e)) return;
    if (_activePointer != null && _activePointer != e.pointer) return;
    _activePointer = e.pointer;

    final c = widget.controller;
    final vp = widget.getViewport();
    final scale = vp.safeScale;
    final canvasPos = vp.screenToCanvas(e.localPosition) - c.scrollOffset;

    final isEraser =
        c.eraserActive || e.kind == PointerDeviceKind.invertedStylus;
    if (isEraser) {
      c.activeEraserScreenPos = e.localPosition;
      if (c.eraserMode == OhosEraserMode.stroke) {
        _activeStroke = null;
        c.eraseWholeStrokeAt(canvasPos,
            canvasRadius: (c.eraserWidth * 0.5) / scale);
        c.notify();
      } else {
        final s = OhosInkStroke(
          color: Colors.transparent,
          width: c.eraserWidth / scale,
          isEraser: true,
        );
        s.points.add(canvasPos);
        _activeStroke = s;
        c.strokes.add(s);
        c.notify();
      }
      return;
    }

    c.activeEraserScreenPos = null;
    final stroke = OhosInkStroke(
      color: c.color,
      width: c.penWidth / scale,
      isEraser: false,
    );
    stroke.points.add(canvasPos);
    _activeStroke = stroke;
    c.strokes.add(stroke);
    c.notify();
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (!widget.controller.penOnly &&
        e.kind == PointerDeviceKind.touch &&
        _touchPoints.length >= 2) {
      _updatePinchOnMove(e);
      return;
    }
    if (_activePointer != e.pointer) return;

    final c = widget.controller;
    final vp = widget.getViewport();
    final scale = vp.safeScale;
    final canvasPos = vp.screenToCanvas(e.localPosition) - c.scrollOffset;

    final isEraser =
        c.eraserActive || e.kind == PointerDeviceKind.invertedStylus;
    if (isEraser) {
      c.activeEraserScreenPos = e.localPosition;
      if (c.eraserMode == OhosEraserMode.stroke) {
        c.eraseWholeStrokeAt(canvasPos,
            canvasRadius: (c.eraserWidth * 0.5) / scale);
        c.notify();
        return;
      }
    }

    final stroke = _activeStroke;
    if (stroke == null) return;
    if (stroke.points.isNotEmpty) {
      final last = stroke.points.last;
      final minDist = 1.0 / scale;
      final dx = canvasPos.dx - last.dx;
      final dy = canvasPos.dy - last.dy;
      if (dx * dx + dy * dy < minDist * minDist) {
        if (isEraser) c.notify();
        return;
      }
    }
    stroke.points.add(canvasPos);
    c.notify();
  }

  void _onPointerUp(PointerEvent e) {
    if (!widget.controller.penOnly) {
      _updatePinchOnUp(e);
    }
    if (_activePointer != e.pointer) return;
    _activePointer = null;
    _activeStroke = null;
    if (widget.controller.activeEraserScreenPos != null) {
      widget.controller.activeEraserScreenPos = null;
      widget.controller.notify();
    }
  }

  Widget _toolIcon({
    required IconData icon,
    required String tooltip,
    required Color color,
    required VoidCallback onPressed,
    bool active = false,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(14),
        splashFactory: NoSplash.splashFactory,
        highlightColor: Colors.white12,
        child: Container(
          width: 28,
          height: 28,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? Colors.white24 : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Icon(icon, size: 17, color: color),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final screen = MediaQuery.of(context).size;
    final defaultTop = MediaQuery.of(context).padding.top + 8.0;

    return Stack(
      children: [
        // Isolated ink drawing surface locked to the remote canvas viewport.
        // In penOnly mode, IgnorePointer guarantees fingers go straight to the
        // remote desktop with zero hit-test interference; stylus events are
        // routed from the parent Listener in remote_page.dart.
        Positioned.fill(
          child: IgnorePointer(
            ignoring: c.penOnly,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: _onPointerDown,
              onPointerMove: _onPointerMove,
              onPointerUp: _onPointerUp,
              onPointerCancel: _onPointerUp,
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _OhosInkPainter(
                    controller: c,
                    repaint: _mergedRepaint,
                    getViewport: widget.getViewport,
                  ),
                  size: Size.infinite,
                ),
              ),
            ),
          ),
        ),
        // Compact floating draggable whiteboard toolbar (opaque to stop leaks to PC)
        if (!_saving)
          Positioned(
            left: _toolbarPos?.dx,
            top: _toolbarPos?.dy ?? defaultTop,
            right: _toolbarPos == null ? 0 : null,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (_) {},
              onPointerMove: (_) {},
              onPointerUp: (_) {},
              onPointerCancel: (_) {},
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {},
                child: Column(
                  key: _toolbarKey,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                GestureDetector(
                  onPanUpdate: (d) {
                    setState(() {
                      final box = _toolbarKey.currentContext?.findRenderObject()
                          as RenderBox?;
                      final barW =
                          (box != null && box.hasSize) ? box.size.width : 420.0;
                      final barH =
                          (box != null && box.hasSize) ? box.size.height : 48.0;
                      final cur = _toolbarPos ??
                          ((box != null && box.hasSize)
                              ? box.localToGlobal(Offset.zero)
                              : Offset(
                                  (screen.width - barW).clamp(4.0, 4000.0),
                                  defaultTop,
                                ));
                      _toolbarPos = Offset(
                        (cur.dx + d.delta.dx).clamp(
                            4.0, (screen.width - barW).clamp(4.0, 4000.0)),
                        (cur.dy + d.delta.dy).clamp(
                            4.0, (screen.height - barH).clamp(4.0, 4000.0)),
                      );
                    });
                  },
                  child: Material(
                    color: const Color(0xE01F2937),
                    elevation: 6,
                    borderRadius: BorderRadius.circular(20),
                    clipBehavior: Clip.antiAlias,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.drag_indicator,
                                color: Colors.white54, size: 15),
                            const SizedBox(width: 4),
                            // Color swatches
                            for (final col in _palette)
                              GestureDetector(
                                onTap: () => setState(() {
                                  c.eraserActive = false;
                                  c.color = col;
                                }),
                                child: Container(
                                  margin: const EdgeInsets.symmetric(
                                      horizontal: 2.5),
                                  width: 18,
                                  height: 18,
                                  decoration: BoxDecoration(
                                    color: col,
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: (!c.eraserActive && c.color == col)
                                          ? Colors.amberAccent
                                          : Colors.white38,
                                      width: (!c.eraserActive && c.color == col)
                                          ? 2.0
                                          : 0.8,
                                    ),
                                  ),
                                ),
                              ),
                            const SizedBox(width: 6),
                            // Pen width popover trigger
                            _toolIcon(
                              icon: Icons.brush,
                              tooltip:
                                  '画笔粗细 (${c.penWidth.toStringAsFixed(1)}px)',
                              color: !c.eraserActive
                                  ? Colors.amberAccent
                                  : Colors.white70,
                              active: _openPanel == 'pen',
                              onPressed: () => setState(() {
                                c.eraserActive = false;
                                _openPanel =
                                    _openPanel == 'pen' ? null : 'pen';
                              }),
                            ),
                            // Eraser mode + width popover trigger
                            _toolIcon(
                              icon: c.eraserMode == OhosEraserMode.partial
                                  ? Icons.cleaning_services
                                  : Icons.auto_fix_normal,
                              tooltip: c.eraserMode == OhosEraserMode.partial
                                  ? '局部橡皮 (${c.eraserWidth.round()}px)'
                                  : '整笔橡皮 (${c.eraserWidth.round()}px)',
                              color: c.eraserActive
                                  ? Colors.amberAccent
                                  : Colors.white70,
                              active: _openPanel == 'eraser',
                              onPressed: () => setState(() {
                                if (!c.eraserActive) {
                                  c.eraserActive = true;
                                  _openPanel = 'eraser';
                                } else {
                                  _openPanel =
                                      _openPanel == 'eraser' ? null : 'eraser';
                                }
                              }),
                            ),
                            const SizedBox(width: 2),
                            // Pen-only vs Pen+Finger
                            InkWell(
                              borderRadius: BorderRadius.circular(10),
                              splashFactory: NoSplash.splashFactory,
                              onTap: () {
                                setState(() {
                                  c.penOnly = !c.penOnly;
                                  _touchPoints.clear();
                                  _lastPinchDist = null;
                                  _lastPinchCenter = null;
                                  _pinching = false;
                                });
                                widget.onPenOnlyChanged?.call(c.penOnly);
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 4),
                                child: Text(
                                  c.penOnly ? '只认笔' : '笔+指',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w500,
                                    color: c.penOnly
                                        ? Colors.lightBlueAccent
                                        : Colors.white70,
                                  ),
                                ),
                              ),
                            ),
                            if (widget.onToggleShowOnPc != null)
                              _toolIcon(
                                icon: c.showOnPc
                                    ? Icons.desktop_windows
                                    : Icons.desktop_windows_outlined,
                                tooltip: c.showOnPc
                                    ? '隐藏电脑批注'
                                    : '投到电脑显示',
                                color: c.showOnPc
                                    ? Colors.lightBlueAccent
                                    : Colors.white70,
                                active: c.showOnPc,
                                onPressed: () {
                                  final next = !c.showOnPc;
                                  setState(() => c.showOnPc = next);
                                  widget.onToggleShowOnPc!(next);
                                },
                              ),
                            _toolIcon(
                              icon: Icons.undo,
                              tooltip: '撤销',
                              color: Colors.white,
                              onPressed: c.undo,
                            ),
                            _toolIcon(
                              icon: Icons.delete_outline,
                              tooltip: '清空',
                              color: Colors.white,
                              onPressed: c.clear,
                            ),
                            if (widget.onSaveToGallery != null)
                              _toolIcon(
                                icon: Icons.save_alt,
                                tooltip: '存图库',
                                color: Colors.lightGreenAccent,
                                onPressed: () async {
                                  setState(() {
                                    _openPanel = null;
                                    _saving = true;
                                  });
                                  await WidgetsBinding.instance.endOfFrame;
                                  try {
                                    await widget.onSaveToGallery!();
                                  } finally {
                                    if (mounted) {
                                      setState(() => _saving = false);
                                    }
                                  }
                                },
                              ),
                            if (widget.onSendToPc != null)
                              _toolIcon(
                                icon: Icons.upload_file,
                                tooltip: '传电脑',
                                color: Colors.lightBlueAccent,
                                onPressed: () async {
                                  setState(() {
                                    _openPanel = null;
                                    _saving = true;
                                  });
                                  await WidgetsBinding.instance.endOfFrame;
                                  try {
                                    await widget.onSendToPc!();
                                  } finally {
                                    if (mounted) {
                                      setState(() => _saving = false);
                                    }
                                  }
                                },
                              ),
                            if (widget.onResetFit != null)
                              _toolIcon(
                                icon: Icons.fit_screen,
                                tooltip: '复位画面',
                                color: Colors.white,
                                onPressed: widget.onResetFit!,
                              ),
                            _toolIcon(
                              icon: Icons.visibility_off,
                              tooltip: '隐藏批注（保留笔迹）',
                              color: Colors.white70,
                              onPressed: widget.onClose,
                            ),
                            _toolIcon(
                              icon: Icons.close,
                              tooltip: '关闭并清空批注',
                              color: Colors.white70,
                              onPressed: () {
                                c.clear();
                                widget.onClose();
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                // Expandable Pen Width sub-panel (presets 1.0/2.0/3.5/5.0, slider 0.1..10.0 @ 0.1)
                if (_openPanel == 'pen')
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Material(
                      color: const Color(0xE81F2937),
                      elevation: 6,
                      borderRadius: BorderRadius.circular(16),
                      clipBehavior: Clip.antiAlias,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 6),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Text('笔粗细',
                                style: TextStyle(
                                    color: Colors.white70, fontSize: 11)),
                            const SizedBox(width: 6),
                            for (final w in _penPresets)
                              GestureDetector(
                                onTap: () => setState(() => c.penWidth = w),
                                child: Container(
                                  margin:
                                      const EdgeInsets.symmetric(horizontal: 3),
                                  width: 24,
                                  height: 24,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: (c.penWidth - w).abs() < 0.25
                                        ? Colors.white24
                                        : Colors.transparent,
                                    shape: BoxShape.circle,
                                  ),
                                  child: Container(
                                    width: (w * 2.4).clamp(3.0, 13.0),
                                    height: (w * 2.4).clamp(3.0, 13.0),
                                    decoration: BoxDecoration(
                                      color: c.color == const Color(0xFF111827)
                                          ? Colors.white
                                          : c.color,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                ),
                              ),
                            SizedBox(
                              width: 128,
                              height: 24,
                              child: SliderTheme(
                                data: SliderTheme.of(context).copyWith(
                                  trackHeight: 2.5,
                                  thumbShape: const RoundSliderThumbShape(
                                      enabledThumbRadius: 6),
                                  overlayShape: const RoundSliderOverlayShape(
                                      overlayRadius: 10),
                                ),
                                child: Slider(
                                  value: c.penWidth.clamp(0.1, 10.0),
                                  min: 0.1,
                                  max: 10.0,
                                  divisions: 99,
                                  onChanged: (v) => setState(
                                    () => c.penWidth =
                                        (v * 10).roundToDouble() / 10.0,
                                  ),
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 30,
                              child: Text(c.penWidth.toStringAsFixed(1),
                                  textAlign: TextAlign.right,
                                  style: const TextStyle(
                                      color: Colors.white, fontSize: 11)),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                // Expandable Eraser Mode + Width sub-panel
                if (_openPanel == 'eraser')
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Material(
                      color: const Color(0xE81F2937),
                      elevation: 6,
                      borderRadius: BorderRadius.circular(16),
                      clipBehavior: Clip.antiAlias,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 6),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            ChoiceChip(
                              label: const Text('局部橡皮',
                                  style: TextStyle(fontSize: 11)),
                              selected:
                                  c.eraserMode == OhosEraserMode.partial,
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                              onSelected: (_) => setState(() {
                                c.eraserActive = true;
                                c.eraserMode = OhosEraserMode.partial;
                              }),
                            ),
                            const SizedBox(width: 6),
                            ChoiceChip(
                              label: const Text('整笔橡皮',
                                  style: TextStyle(fontSize: 11)),
                              selected: c.eraserMode == OhosEraserMode.stroke,
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                              onSelected: (_) => setState(() {
                                c.eraserActive = true;
                                c.eraserMode = OhosEraserMode.stroke;
                              }),
                            ),
                            const SizedBox(width: 8),
                            for (final w in _eraserPresets)
                              GestureDetector(
                                onTap: () =>
                                    setState(() => c.eraserWidth = w),
                                child: Container(
                                  margin:
                                      const EdgeInsets.symmetric(horizontal: 2),
                                  width: 24,
                                  height: 24,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: (c.eraserWidth - w).abs() < 2.0
                                        ? Colors.white24
                                        : Colors.transparent,
                                    shape: BoxShape.circle,
                                  ),
                                  child: Container(
                                    width: (w * 0.25).clamp(5.0, 15.0),
                                    height: (w * 0.25).clamp(5.0, 15.0),
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                          color: Colors.white, width: 1.3),
                                    ),
                                  ),
                                ),
                              ),
                            SizedBox(
                              width: 100,
                              height: 24,
                              child: SliderTheme(
                                data: SliderTheme.of(context).copyWith(
                                  trackHeight: 2.5,
                                  thumbShape: const RoundSliderThumbShape(
                                      enabledThumbRadius: 6),
                                  overlayShape: const RoundSliderOverlayShape(
                                      overlayRadius: 10),
                                ),
                                child: Slider(
                                  value: c.eraserWidth.clamp(8.0, 72.0),
                                  min: 8.0,
                                  max: 72.0,
                                  divisions: 64,
                                  onChanged: (v) => setState(
                                      () => c.eraserWidth = v.roundToDouble()),
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 24,
                              child: Text('${c.eraserWidth.round()}',
                                  textAlign: TextAlign.right,
                                  style: const TextStyle(
                                      color: Colors.white, fontSize: 11)),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            ),
            ),
          ),
      ],
    );
  }
}

class _OhosInkPainter extends CustomPainter {
  final OhosInkController controller;
  final OhosInkViewport Function() getViewport;

  _OhosInkPainter({
    required this.controller,
    required Listenable repaint,
    required this.getViewport,
  }) : super(repaint: repaint);

  Path _buildSmoothPath(List<Offset> pts) {
    final path = Path();
    if (pts.isEmpty) return path;
    path.moveTo(pts[0].dx, pts[0].dy);
    if (pts.length == 2) {
      path.lineTo(pts[1].dx, pts[1].dy);
      return path;
    }
    for (int i = 1; i < pts.length - 1; i++) {
      final p0 = pts[i];
      final p1 = pts[i + 1];
      final mid = Offset((p0.dx + p1.dx) * 0.5, (p0.dy + p1.dy) * 0.5);
      path.quadraticBezierTo(p0.dx, p0.dy, mid.dx, mid.dy);
    }
    path.lineTo(pts.last.dx, pts.last.dy);
    return path;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final eraserPos = controller.activeEraserScreenPos;
    if (controller.strokes.isNotEmpty && controller.remoteVisible) {
      final vp = getViewport();
      final scale = vp.safeScale;

      // Keep saveLayer bounded to viewport size so GPU memory stays tiny at any zoom.
      canvas.saveLayer(Offset.zero & size, Paint());
      canvas.save();
      canvas.translate(vp.origin.dx, vp.origin.dy);
      canvas.scale(scale);
      if (controller.scrollOffset != Offset.zero) {
        canvas.translate(
            controller.scrollOffset.dx, controller.scrollOffset.dy);
      }

      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..isAntiAlias = true;

      for (final stroke in controller.strokes) {
        final pts = stroke.points;
        if (pts.isEmpty) continue;
        paint.blendMode =
            stroke.isEraser ? BlendMode.clear : BlendMode.srcOver;
        paint.color =
            stroke.isEraser ? const Color(0xFFFFFFFF) : stroke.color;
        paint.strokeWidth = stroke.width;

        if (pts.length == 1) {
          paint.style = PaintingStyle.fill;
          canvas.drawCircle(pts[0], stroke.width * 0.5, paint);
          paint.style = PaintingStyle.stroke;
          continue;
        }

        final path = _buildSmoothPath(pts);
        canvas.drawPath(path, paint);
      }

      canvas.restore();
      canvas.restore();
    }

    // Subtle live eraser ring preview in screen space
    if (eraserPos != null) {
      final r = controller.eraserWidth * 0.5;
      canvas.drawCircle(
        eraserPos,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = const Color(0xCCFFFFFF),
      );
      canvas.drawCircle(
        eraserPos,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.8
          ..color = const Color(0x88000000),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _OhosInkPainter oldDelegate) => false;
}
