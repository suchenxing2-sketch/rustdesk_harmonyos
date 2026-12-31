import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show ImageByteFormat, Offset;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Compact 1D projections of the central region of a remote video frame.
/// Used to measure true pixel scroll displacement without fixed px/notch guesses.
class _FrameProjection {
  final int width;
  final int height;
  final Float64List rowMean; // length = height
  final Float64List colMean; // length = width

  const _FrameProjection({
    required this.width,
    required this.height,
    required this.rowMean,
    required this.colMean,
  });
}

/// Estimates real remote-desktop scroll displacement by comparing lightweight
/// downsampled frames taken before and shortly after wheel scroll events.
///
/// Zero cost when idle or when no annotation strokes exist.
class OhosScrollTracker {
  static const double _kPixelRatio = 0.25;
  static const Duration _kSettleDelay = Duration(milliseconds: 160);
  static const Duration _kMaxBurstWait = Duration(milliseconds: 280);
  static const double _kMinNcc = 0.72;
  static const double _kZeroStickyNcc = 0.96;

  final GlobalKey videoBoundaryKey;
  final double Function() getCanvasScale;
  final bool Function() hasStrokes;
  final void Function(Offset canvasDelta) onScrollDelta;

  _FrameProjection? _before;
  double _pendingDxNotches = 0;
  double _pendingDyNotches = 0;
  int _burstStartMs = 0;
  bool _capturing = false;
  bool _disposed = false;
  Timer? _settleTimer;

  OhosScrollTracker({
    required this.videoBoundaryKey,
    required this.getCanvasScale,
    required this.hasStrokes,
    required this.onScrollDelta,
  });

  void reset() {
    _settleTimer?.cancel();
    _settleTimer = null;
    _before = null;
    _pendingDxNotches = 0;
    _pendingDyNotches = 0;
    _burstStartMs = 0;
  }

  void dispose() {
    _disposed = true;
    reset();
  }

  void onWheelScroll(double dxNotches, double dyNotches) {
    if (_disposed || !hasStrokes()) return;
    if (dxNotches == 0 && dyNotches == 0) return;

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_burstStartMs == 0) {
      _burstStartMs = nowMs;
      unawaited(_captureBefore());
    }
    _pendingDxNotches += dxNotches;
    _pendingDyNotches += dyNotches;

    _settleTimer?.cancel();
    final elapsed = nowMs - _burstStartMs;
    if (elapsed >= _kMaxBurstWait.inMilliseconds) {
      unawaited(_measureAndApply());
      return;
    }
    _settleTimer = Timer(_kSettleDelay, () {
      unawaited(_measureAndApply());
    });
  }

  Future<void> _captureBefore() async {
    if (_capturing || _disposed) return;
    _capturing = true;
    try {
      final proj = await _grabProjection();
      if (!_disposed && (_pendingDxNotches != 0 || _pendingDyNotches != 0)) {
        _before = proj;
      }
    } finally {
      _capturing = false;
    }
  }

  Future<void> _measureAndApply() async {
    _settleTimer?.cancel();
    _settleTimer = null;
    if (_disposed || !hasStrokes()) {
      reset();
      return;
    }
    final before = _before;
    final dxNotches = _pendingDxNotches;
    final dyNotches = _pendingDyNotches;
    _pendingDxNotches = 0;
    _pendingDyNotches = 0;
    _burstStartMs = 0;

    if (before == null || _capturing) {
      _before = null;
      return;
    }

    _capturing = true;
    try {
      final after = await _grabProjection();
      if (_disposed || after == null) {
        _before = null;
        return;
      }
      if (after.width != before.width || after.height != before.height) {
        _before = null;
        return;
      }

      final scale = getCanvasScale();
      final denom = _kPixelRatio * (scale > 0.001 ? scale : 1.0);
      double shiftX = 0;
      double shiftY = 0;

      if (dyNotches.abs() >= dxNotches.abs() && dyNotches != 0) {
        // Positive dyNotches => PC scrolls up => existing content moves DOWN (+y).
        final maxShift = (after.height * 0.45).round().clamp(16, 160);
        final minS = dyNotches > 0 ? 0 : -maxShift;
        final maxS = dyNotches > 0 ? maxShift : 0;
        shiftY = _bestShift(before.rowMean, after.rowMean, minS, maxS);
      } else if (dxNotches != 0) {
        // Positive dxNotches => content moves RIGHT (+x).
        final maxShift = (after.width * 0.45).round().clamp(16, 160);
        final minS = dxNotches > 0 ? 0 : -maxShift;
        final maxS = dxNotches > 0 ? maxShift : 0;
        shiftX = _bestShift(before.colMean, after.colMean, minS, maxS);
      }

      _before = null;
      if (shiftX != 0 || shiftY != 0) {
        onScrollDelta(Offset(shiftX / denom, shiftY / denom));
      }
    } finally {
      _capturing = false;
    }
  }

  /// Finds integer shift `s` in `[minShift, maxShift]` maximizing normalized
  /// cross-correlation so `after[i] ≈ before[i - s]`.
  static double _bestShift(
    Float64List before,
    Float64List after,
    int minShift,
    int maxShift,
  ) {
    final n = before.length;
    if (n < 32) return 0;

    final ncc0 = _ncc(before, after, 0);
    if (ncc0 >= _kZeroStickyNcc) {
      // Page didn't move (e.g. already at top/bottom edge).
      return 0;
    }

    int bestS = 0;
    double bestScore = ncc0;
    for (int s = minShift; s <= maxShift; s++) {
      if (s == 0) continue;
      final score = _ncc(before, after, s);
      if (score > bestScore) {
        bestScore = score;
        bestS = s;
      }
    }

    if (bestScore < _kMinNcc || bestS == 0) {
      return 0;
    }
    return bestS.toDouble();
  }

  static double _ncc(Float64List before, Float64List after, int shift) {
    final n = before.length;
    final start = math.max(0, shift);
    final end = math.min(n, n + shift);
    final count = end - start;
    if (count < n * 0.45) return -1.0;

    double sumB = 0;
    double sumA = 0;
    for (int i = start; i < end; i++) {
      sumB += before[i - shift];
      sumA += after[i];
    }
    final meanB = sumB / count;
    final meanA = sumA / count;

    double num = 0;
    double denB = 0;
    double denA = 0;
    for (int i = start; i < end; i++) {
      final db = before[i - shift] - meanB;
      final da = after[i] - meanA;
      num += db * da;
      denB += db * db;
      denA += da * da;
    }
    final den = math.sqrt(denB * denA);
    if (den <= 1e-6) return -1.0;
    return num / den;
  }

  Future<_FrameProjection?> _grabProjection() async {
    final boundary = videoBoundaryKey.currentContext?.findRenderObject()
        as RenderRepaintBoundary?;
    if (boundary == null || !boundary.hasSize) return null;
    if (boundary.size.width < 40 || boundary.size.height < 40) return null;

    final img = await boundary.toImage(pixelRatio: _kPixelRatio);
    try {
      final w = img.width;
      final h = img.height;
      final byteData = await img.toByteData(format: ImageByteFormat.rawRgba);
      if (byteData == null) return null;
      final bytes = byteData.buffer.asUint8List();

      // Crop central region to ignore taskbars, scrollbars, and edges.
      final x0 = (w * 0.14).round();
      final x1 = (w * 0.86).round();
      final y0 = (h * 0.14).round();
      final y1 = (h * 0.86).round();
      final cw = x1 - x0;
      final ch = y1 - y0;
      if (cw < 24 || ch < 24) return null;

      final rowMean = Float64List(ch);
      final colMean = Float64List(cw);
      final stride = w * 4;

      for (int y = 0; y < ch; y++) {
        final rowBase = (y0 + y) * stride;
        double rSum = 0;
        for (int x = 0; x < cw; x++) {
          final idx = rowBase + (x0 + x) * 4;
          // Fast integer luma approximation.
          final luma = (bytes[idx] * 77 +
                  bytes[idx + 1] * 150 +
                  bytes[idx + 2] * 29) >>
              8;
          rSum += luma;
          colMean[x] += luma;
        }
        rowMean[y] = rSum / cw;
      }
      for (int x = 0; x < cw; x++) {
        colMean[x] /= ch;
      }

      return _FrameProjection(
        width: cw,
        height: ch,
        rowMean: rowMean,
        colMean: colMean,
      );
    } catch (_) {
      return null;
    } finally {
      img.dispose();
    }
  }
}
