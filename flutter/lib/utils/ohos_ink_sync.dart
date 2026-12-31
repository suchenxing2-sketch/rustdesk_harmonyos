import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../common.dart';
import '../models/platform_model.dart';
import '../mobile/widgets/ohos_ink_overlay.dart';

const int _kInkSyncPort = 21120;
const String _kInkSyncToken = 'reboot-2026';

/// Silently syncs Pad whiteboard strokes to the PC helper service (:21120) and
/// polls PC-measured true screen scroll offsets so ink tracks scrolling cleanly
/// without Pad-side video frame capture or ghosting.
class OhosInkSync {
  final OhosInkController controller;
  final Size Function() getCanvasSize;

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(milliseconds: 1500);

  Timer? _syncDebounce;
  Timer? _pollTimer;
  bool _disposed = false;
  bool _syncInFlight = false;
  bool _syncPending = false;
  bool _pollInFlight = false;
  bool _clearing = false;
  bool _applyingRemoteScroll = false;
  int _lastSeq = -1;
  int _lastStrokeCount = 0;
  bool _serverHasStrokes = false;
  String? _cachedHost;
  DateTime? _hostCheckedAt;
  DateTime? _backoffUntil;

  OhosInkSync({
    required this.controller,
    required this.getCanvasSize,
  }) {
    controller.revision.addListener(_onControllerRevision);
    _pollTimer =
        Timer.periodic(const Duration(milliseconds: 45), (_) => _pollDelta());
  }

  void dispose() {
    _disposed = true;
    _syncDebounce?.cancel();
    _syncDebounce = null;
    _pollTimer?.cancel();
    _pollTimer = null;
    controller.revision.removeListener(_onControllerRevision);
    _client.close(force: true);
  }

  void _onControllerRevision() {
    if (_disposed || _applyingRemoteScroll) return;
    final count = controller.strokes.length;
    if (count == 0 && _lastStrokeCount > 0) {
      _lastStrokeCount = 0;
      _serverHasStrokes = false;
      unawaited(clearPc());
      return;
    }
    _lastStrokeCount = count;
    scheduleSync();
  }

  void scheduleSync({bool immediate = false}) {
    if (_disposed) return;
    _syncDebounce?.cancel();
    if (immediate) {
      unawaited(_pushStrokes());
      return;
    }
    _syncDebounce = Timer(const Duration(milliseconds: 110), () {
      unawaited(_pushStrokes());
    });
  }

  Future<void> toggleShowOnPc(bool show) async {
    if (_disposed) return;
    controller.showOnPc = show;
    controller.notify();
    if (show && controller.strokes.isNotEmpty) {
      await _pushStrokes();
    }
    final res = await _postJson('/ink/toggle-pc', {'show': show});
    if (res != null && res['showOnPc'] is bool && !_disposed) {
      final serverShow = res['showOnPc'] as bool;
      if (controller.showOnPc != serverShow) {
        controller.showOnPc = serverShow;
        controller.notify();
      }
    }
  }

  Future<void> clearPc() async {
    if (_disposed) return;
    _clearing = true;
    _syncDebounce?.cancel();
    try {
      final res = await _postJson('/ink/clear', const {});
      if (res != null && res['seq'] is num) {
        _lastSeq = (res['seq'] as num).toInt();
      }
    } finally {
      _clearing = false;
    }
  }

  Future<void> _pushStrokes() async {
    if (_disposed || _clearing) return;
    if (_syncInFlight) {
      _syncPending = true;
      return;
    }
    _syncInFlight = true;
    try {
      final sz = getCanvasSize();
      final cw = sz.width > 10 ? sz.width : 1920.0;
      final ch = sz.height > 10 ? sz.height : 1080.0;
      final strokesJson = <Map<String, dynamic>>[];
      for (final s in controller.strokes) {
        if (s.points.isEmpty) continue;
        final pts = <List<double>>[];
        for (final p in s.points) {
          pts.add(<double>[
            double.parse(p.dx.toStringAsFixed(1)),
            double.parse(p.dy.toStringAsFixed(1)),
          ]);
        }
        final argb = s.color.value;
        final hex =
            '#${argb.toRadixString(16).padLeft(8, '0').toUpperCase()}';
        strokesJson.add(<String, dynamic>{
          'c': hex,
          'w': double.parse(s.width.toStringAsFixed(2)),
          'e': s.isEraser,
          'p': pts,
        });
      }
      final res = await _postJson('/ink/sync', <String, dynamic>{
        'canvasW': cw,
        'canvasH': ch,
        'showOnPc': controller.showOnPc,
        'strokes': strokesJson,
      });
      if (res != null && ((res['strokeCount'] as num?)?.toInt() ?? 0) > 0) {
        _serverHasStrokes = true;
      }
    } finally {
      _syncInFlight = false;
      if (_syncPending && !_disposed && !_clearing) {
        _syncPending = false;
        unawaited(_pushStrokes());
      }
    }
  }

  Future<void> _pollDelta() async {
    if (_disposed || _pollInFlight || _clearing) return;
    if (controller.strokes.isEmpty) return;
    final now = DateTime.now();
    if (_backoffUntil != null && now.isBefore(_backoffUntil!)) return;

    _pollInFlight = true;
    try {
      final res = await _getJson('/ink/delta');
      if (_disposed || _clearing || res == null) return;
      final visible = res['visible'];
      if (visible is bool && controller.remoteVisible != visible) {
        _applyingRemoteScroll = true;
        try {
          controller.setRemoteVisible(visible);
        } finally {
          _applyingRemoteScroll = false;
        }
      }
      final serverCount = (res['strokeCount'] as num?)?.toInt();
      if (serverCount != null && serverCount > 0) {
        _serverHasStrokes = true;
      } else if (serverCount == 0 &&
          _serverHasStrokes &&
          controller.strokes.isNotEmpty &&
          !_syncInFlight &&
          !_syncPending) {
        _applyingRemoteScroll = true;
        try {
          _lastStrokeCount = 0;
          _serverHasStrokes = false;
          controller.clear();
        } finally {
          _applyingRemoteScroll = false;
        }
        return;
      }
      final seq = (res['seq'] as num?)?.toInt();
      if (seq == null) return;
      if (_lastSeq == -1) {
        _lastSeq = seq;
        return;
      }
      if (seq != _lastSeq) {
        _lastSeq = seq;
        final ox = (res['scrollOffsetX'] as num?)?.toDouble() ?? 0.0;
        final oy = (res['scrollOffsetY'] as num?)?.toDouble() ?? 0.0;
        if (controller.strokes.isNotEmpty) {
          _applyingRemoteScroll = true;
          try {
            controller.setScrollOffset(Offset(ox, oy));
          } finally {
            _applyingRemoteScroll = false;
          }
        }
      }
    } finally {
      _pollInFlight = false;
    }
  }

  Future<String?> _resolveHost() async {
    final now = DateTime.now();
    if (_cachedHost != null &&
        _hostCheckedAt != null &&
        now.difference(_hostCheckedAt!).inSeconds < 15) {
      return _cachedHost;
    }
    try {
      final raw = await bind.mainGetOption(key: 'custom-rendezvous-server');
      var s = raw.trim();
      for (final prefix in const ['https://', 'http://', 'wss://', 'ws://']) {
        if (s.startsWith(prefix)) {
          s = s.substring(prefix.length);
        }
      }
      var host = s.split('/').first.trim();
      if (host.isEmpty || host.contains('trycloudflare.com')) {
        _cachedHost = null;
        _hostCheckedAt = now;
        return null;
      }
      if (host.startsWith('[')) {
        final end = host.indexOf(']');
        host = end > 1 ? host.substring(1, end) : '';
      } else if (':'.allMatches(host).length == 1) {
        host = host.split(':').first;
      }
      _cachedHost = host.isEmpty ? null : host;
      _hostCheckedAt = now;
      return _cachedHost;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> _getJson(String path) async {
    final host = await _resolveHost();
    if (host == null) {
      _backoffUntil = DateTime.now().add(const Duration(seconds: 3));
      return null;
    }
    try {
      final uri = Uri.http('$host:$_kInkSyncPort', path);
      final req = await _client.getUrl(uri).timeout(
            const Duration(milliseconds: 1200),
          );
      req.headers.set('X-Resk-Action', _kInkSyncToken);
      final resp = await req.close().timeout(
            const Duration(milliseconds: 1200),
          );
      final body = await utf8.decoder.bind(resp).join();
      if (resp.statusCode != 200) return null;
      _backoffUntil = null;
      return jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      _backoffUntil = DateTime.now().add(const Duration(seconds: 2));
      return null;
    }
  }

  Future<Map<String, dynamic>?> _postJson(
    String path,
    Map<String, dynamic> payload,
  ) async {
    final host = await _resolveHost();
    if (host == null) {
      _backoffUntil = DateTime.now().add(const Duration(seconds: 3));
      return null;
    }
    try {
      final uri = Uri.http('$host:$_kInkSyncPort', path);
      final req = await _client.postUrl(uri).timeout(
            const Duration(milliseconds: 1500),
          );
      req.headers.set('X-Resk-Action', _kInkSyncToken);
      req.headers.contentType = ContentType.json;
      final bytes = utf8.encode(jsonEncode(payload));
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(
            const Duration(milliseconds: 1500),
          );
      final body = await utf8.decoder.bind(resp).join();
      if (resp.statusCode != 200) return null;
      _backoffUntil = null;
      return jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      _backoffUntil = DateTime.now().add(const Duration(seconds: 2));
      return null;
    }
  }
}
