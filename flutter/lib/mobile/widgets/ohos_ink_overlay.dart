import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';

/// A single ink stroke drawn on the local HarmonyOS whiteboard overlay.
class OhosInkStroke {
  final Color color;
  final double baseWidth;
  final List<Offset> points = <Offset>[];
  final List<double> pressures = <double>[];

  OhosInkStroke({
    required this.color,
    required this.baseWidth,
  });
}

/// Controller so strokes survive toggling the annotation bar on/off during
/// a single remote desktop session.
class OhosInkController {
  final List<OhosInkStroke> strokes = <OhosInkStroke>[];
  final ValueNotifier<int> revision = ValueNotifier<int>(0);
  Color color = const Color(0xFFEF4444); // Whiteboard red default
  double width = 4.0;
  bool eraser = false;
  bool penOnly = false; // false = stylus + finger both draw; true = pen draws, finger passes through

  void notify() => revision.value++;

  void undo() {
    if (strokes.isEmpty) return;
    strokes.removeLast();
    notify();
  }

  void clear() {
    if (strokes.isEmpty) return;
    strokes.clear();
    notify();
  }

  bool eraseAt(Offset pos, {double radius = 22.0}) {
    final r2 = radius * radius;
    final before = strokes.length;
    strokes.removeWhere((s) {
      for (final p in s.points) {
        final dx = p.dx - pos.dx;
        final dy = p.dy - pos.dy;
        if (dx * dx + dy * dy <= r2) {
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

  void dispose() {
    revision.dispose();
  }
}

/// Local zero-latency Seewo-whiteboard-style annotation overlay drawn directly
/// over the remote desktop canvas. Does not send ink to the PC.
class OhosInkOverlay extends StatefulWidget {
  final OhosInkController controller;
  final VoidCallback onClose;
  final Future<void> Function()? onSaveToGallery;
  final Future<void> Function()? onSendToPc;
  final VoidCallback? onResetFit;

  const OhosInkOverlay({
    super.key,
    required this.controller,
    required this.onClose,
    this.onSaveToGallery,
    this.onSendToPc,
    this.onResetFit,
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

  static const List<double> _widths = <double>[2.5, 4.5, 8.5];

  OhosInkStroke? _activeStroke;
  int? _activePointer;
  Offset? _toolbarPos; // null = centered near top
  bool _saving = false;

  bool _isStylus(PointerDeviceKind kind) =>
      kind == PointerDeviceKind.stylus ||
      kind == PointerDeviceKind.invertedStylus;

  bool _shouldAccept(PointerEvent e) {
    if (_isStylus(e.kind)) return true;
    if (widget.controller.penOnly) return false;
    return e.kind == PointerDeviceKind.touch;
  }

  double _normPressure(PointerEvent e) {
    if (!_isStylus(e.kind)) return 1.0;
    final p = e.pressure;
    if (p <= 0.0 || p.isNaN) return 1.0;
    return p.clamp(0.35, 1.8);
  }

  void _onPointerDown(PointerDownEvent e) {
    if (!_shouldAccept(e)) return;
    if (_activePointer != null && _activePointer != e.pointer) return;
    _activePointer = e.pointer;

    final isEraser =
        widget.controller.eraser || e.kind == PointerDeviceKind.invertedStylus;
    if (isEraser) {
      _activeStroke = null;
      widget.controller.eraseAt(e.localPosition);
      return;
    }

    final stroke = OhosInkStroke(
      color: widget.controller.color,
      baseWidth: widget.controller.width,
    );
    stroke.points.add(e.localPosition);
    stroke.pressures.add(_normPressure(e));
    _activeStroke = stroke;
    widget.controller.strokes.add(stroke);
    widget.controller.notify();
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (_activePointer != e.pointer) return;
    final isEraser =
        widget.controller.eraser || e.kind == PointerDeviceKind.invertedStylus;
    if (isEraser) {
      widget.controller.eraseAt(e.localPosition);
      return;
    }
    final stroke = _activeStroke;
    if (stroke == null) return;
    final last = stroke.points.isNotEmpty ? stroke.points.last : null;
    if (last != null) {
      final dx = e.localPosition.dx - last.dx;
      final dy = e.localPosition.dy - last.dy;
      if (dx * dx + dy * dy < 1.2) return;
    }
    stroke.points.add(e.localPosition);
    stroke.pressures.add(_normPressure(e));
    widget.controller.notify();
  }

  void _onPointerUp(PointerEvent e) {
    if (_activePointer != e.pointer) return;
    _activePointer = null;
    _activeStroke = null;
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final screen = MediaQuery.of(context).size;
    final defaultTop = MediaQuery.of(context).padding.top + 12.0;

    return Stack(
      children: [
        // Ink drawing surface (isolated RepaintBoundary so remote video is untouched)
        Positioned.fill(
          child: Listener(
            behavior:
                c.penOnly ? HitTestBehavior.translucent : HitTestBehavior.opaque,
            onPointerDown: _onPointerDown,
            onPointerMove: _onPointerMove,
            onPointerUp: _onPointerUp,
            onPointerCancel: _onPointerUp,
            child: RepaintBoundary(
              child: CustomPaint(
                painter: _OhosInkPainter(controller: c),
                size: Size.infinite,
              ),
            ),
          ),
        ),
        // Floating draggable whiteboard toolbar
        if (!_saving)
        Positioned(
          left: _toolbarPos?.dx,
          top: _toolbarPos?.dy ?? defaultTop,
          right: _toolbarPos == null ? 0 : null,
          child: Center(
            child: GestureDetector(
              onPanUpdate: (d) {
                setState(() {
                  final cur = _toolbarPos ??
                      Offset((screen.width - 420).clamp(12.0, 2000.0) * 0.5,
                          defaultTop);
                  _toolbarPos = Offset(
                    (cur.dx + d.delta.dx).clamp(4.0, (screen.width - 120).clamp(4.0, 4000.0)),
                    (cur.dy + d.delta.dy).clamp(4.0, (screen.height - 56).clamp(4.0, 4000.0)),
                  );
                });
              },
              child: Material(
                color: const Color(0xE01F2937),
                elevation: 8,
                borderRadius: BorderRadius.circular(24),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Drag handle hint
                        const Padding(
                          padding: EdgeInsets.only(right: 4),
                          child: Icon(Icons.drag_indicator,
                              color: Colors.white54, size: 18),
                        ),
                        // Color swatches
                        for (final col in _palette)
                          GestureDetector(
                            onTap: () => setState(() {
                              c.eraser = false;
                              c.color = col;
                            }),
                            child: Container(
                              margin: const EdgeInsets.symmetric(horizontal: 3),
                              width: 22,
                              height: 22,
                              decoration: BoxDecoration(
                                color: col,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: (!c.eraser && c.color == col)
                                      ? Colors.amberAccent
                                      : Colors.white38,
                                  width: (!c.eraser && c.color == col) ? 2.5 : 1,
                                ),
                              ),
                            ),
                          ),
                        const SizedBox(width: 6),
                        // Stroke widths
                        for (final w in _widths)
                          GestureDetector(
                            onTap: () => setState(() {
                              c.eraser = false;
                              c.width = w;
                            }),
                            child: Container(
                              margin: const EdgeInsets.symmetric(horizontal: 3),
                              width: 24,
                              height: 24,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: (!c.eraser && c.width == w)
                                    ? Colors.white24
                                    : Colors.transparent,
                                shape: BoxShape.circle,
                              ),
                              child: Container(
                                width: (w * 1.4).clamp(5.0, 14.0),
                                height: (w * 1.4).clamp(5.0, 14.0),
                                decoration: BoxDecoration(
                                  color: c.color == const Color(0xFF111827)
                                      ? Colors.white
                                      : c.color,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                          ),
                        const SizedBox(width: 4),
                        // Eraser
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 32, minHeight: 32),
                          tooltip: '橡皮擦',
                          color: c.eraser ? Colors.amberAccent : Colors.white,
                          icon: const Icon(Icons.cleaning_services, size: 19),
                          onPressed: () => setState(() => c.eraser = !c.eraser),
                        ),
                        // Pen-only vs Pen+Finger toggle
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 28),
                            foregroundColor:
                                c.penOnly ? Colors.lightBlueAccent : Colors.white70,
                          ),
                          onPressed: () =>
                              setState(() => c.penOnly = !c.penOnly),
                          child: Text(
                            c.penOnly ? '只认笔' : '笔+指',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        // Undo
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 32, minHeight: 32),
                          tooltip: '撤销',
                          color: Colors.white,
                          icon: const Icon(Icons.undo, size: 19),
                          onPressed: c.undo,
                        ),
                        // Clear all
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 32, minHeight: 32),
                          tooltip: '清空',
                          color: Colors.white,
                          icon: const Icon(Icons.delete_outline, size: 19),
                          onPressed: c.clear,
                        ),
                        // Save annotated screenshot to Gallery
                        if (widget.onSaveToGallery != null)
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                                minWidth: 32, minHeight: 32),
                            tooltip: '存图库',
                            color: Colors.lightGreenAccent,
                            icon: const Icon(Icons.save_alt, size: 19),
                            onPressed: () async {
                              setState(() => _saving = true);
                              await WidgetsBinding.instance.endOfFrame;
                              try {
                                await widget.onSaveToGallery!();
                              } finally {
                                if (mounted) setState(() => _saving = false);
                              }
                            },
                          ),
                        // Upload annotated screenshot directly to PC
                        if (widget.onSendToPc != null)
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                                minWidth: 32, minHeight: 32),
                            tooltip: '传电脑',
                            color: Colors.lightBlueAccent,
                            icon: const Icon(Icons.upload_file, size: 19),
                            onPressed: () async {
                              setState(() => _saving = true);
                              await WidgetsBinding.instance.endOfFrame;
                              try {
                                await widget.onSendToPc!();
                              } finally {
                                if (mounted) setState(() => _saving = false);
                              }
                            },
                          ),
                        // Reset remote canvas zoom/pan back to fit screen
                        if (widget.onResetFit != null)
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                                minWidth: 32, minHeight: 32),
                            tooltip: '复位画面',
                            color: Colors.white,
                            icon: const Icon(Icons.fit_screen, size: 19),
                            onPressed: widget.onResetFit,
                          ),
                        // Close whiteboard mode
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 32, minHeight: 32),
                          tooltip: '退出批注',
                          color: Colors.white70,
                          icon: const Icon(Icons.close, size: 19),
                          onPressed: widget.onClose,
                        ),
                      ],
                    ),
                  ),
                ),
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

  _OhosInkPainter({required this.controller})
      : super(repaint: controller.revision);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    for (final stroke in controller.strokes) {
      final pts = stroke.points;
      if (pts.isEmpty) continue;
      paint.color = stroke.color;

      if (pts.length == 1) {
        paint.style = PaintingStyle.fill;
        final w = stroke.baseWidth *
            (stroke.pressures.isNotEmpty ? stroke.pressures[0] : 1.0);
        canvas.drawCircle(pts[0], w * 0.5, paint);
        paint.style = PaintingStyle.stroke;
        continue;
      }

      // Draw smooth segments with subtle pressure-driven width modulation
      for (int i = 0; i < pts.length - 1; i++) {
        final p0 = pts[i];
        final p1 = pts[i + 1];
        final pr = i < stroke.pressures.length ? stroke.pressures[i] : 1.0;
        paint.strokeWidth = stroke.baseWidth * pr;
        if (i > 0 && i < pts.length - 1) {
          final prev = pts[i - 1];
          final m0 = Offset((prev.dx + p0.dx) * 0.5, (prev.dy + p0.dy) * 0.5);
          final m1 = Offset((p0.dx + p1.dx) * 0.5, (p0.dy + p1.dy) * 0.5);
          final path = Path()
            ..moveTo(m0.dx, m0.dy)
            ..quadraticBezierTo(p0.dx, p0.dy, m1.dx, m1.dy);
          canvas.drawPath(path, paint);
        } else {
          canvas.drawLine(p0, p1, paint);
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _OhosInkPainter oldDelegate) => false;
}
