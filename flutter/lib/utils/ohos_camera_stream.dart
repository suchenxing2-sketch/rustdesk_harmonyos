import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../common.dart';
import '../models/platform_model.dart';

const int kReskCameraPort = 21121;
const String _kReskActionToken = 'reboot-2026';
const MethodChannel _kPlatformChannel =
    MethodChannel('com.carriez.flutter_hbb/platform');

/// Controls automatic HarmonyOS camera streaming to the PC virtual camera
/// receiver (`camera_receiver.py` on port 21121).
class OhosCameraStreamController {
  OhosCameraStreamController._();

  static bool autoEnabled = true;
  static String position = 'front';
  static bool streaming = false;

  static Future<String?> _resolveDirectPcHost() async {
    try {
      final raw = await bind.mainGetOption(key: 'custom-rendezvous-server');
      var s = raw.trim();
      for (final prefix in ['https://', 'http://', 'wss://', 'ws://']) {
        if (s.startsWith(prefix)) {
          s = s.substring(prefix.length);
        }
      }
      var host = s.split('/').first.trim();
      if (host.isEmpty || host.contains('trycloudflare.com')) {
        return null;
      }
      if (host.startsWith('[')) {
        final end = host.indexOf(']');
        host = end > 1 ? host.substring(1, end) : '';
      } else if (':'.allMatches(host).length == 1) {
        host = host.split(':').first;
      }
      return host.isEmpty ? null : host;
    } catch (_) {
      return null;
    }
  }

  /// Automatically start streaming when a remote desktop session connects
  /// over Plan 1 (direct LAN). Safe no-op on cloud mode or non-OHOS.
  static Future<bool> startAutoIfDirect() async {
    if (!isOhos || !autoEnabled) return false;
    return start();
  }

  static Future<bool> start({String? overridePosition}) async {
    if (!isOhos) return false;
    final host = await _resolveDirectPcHost();
    if (host == null) {
      return false;
    }
    if (overridePosition != null) {
      position = overridePosition == 'back' ? 'back' : 'front';
    }
    try {
      final ok = await _kPlatformChannel.invokeMethod<bool>(
        'startCameraStream',
        <String, Object>{
          'host': host,
          'port': kReskCameraPort,
          'token': _kReskActionToken,
          'position': position,
          'quality': 72,
        },
      );
      streaming = ok == true;
      return streaming;
    } catch (_) {
      streaming = false;
      return false;
    }
  }

  static Future<void> stop() async {
    if (!isOhos) return;
    streaming = false;
    try {
      await _kPlatformChannel.invokeMethod<void>('stopCameraStream');
    } catch (_) {
    }
  }

  static Future<bool> switchLens() async {
    if (!isOhos) return false;
    position = position == 'front' ? 'back' : 'front';
    if (!streaming) return true;
    try {
      final ok = await _kPlatformChannel.invokeMethod<bool>(
        'switchCameraStream',
        <String, Object>{'position': position},
      );
      streaming = ok == true;
      return streaming;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>?> getState() async {
    if (!isOhos) return null;
    try {
      final raw = await _kPlatformChannel
          .invokeMethod<Map<Object?, Object?>>('getCameraStreamState');
      if (raw == null) return null;
      final out = <String, dynamic>{};
      raw.forEach((k, v) => out['$k'] = v);
      streaming = out['streaming'] == true;
      return out;
    } catch (_) {
      return null;
    }
  }
}

Future<void> showOhosCameraStreamSheet(BuildContext context) async {
  if (!isOhos) return;
  await OhosCameraStreamController.getState();
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    builder: (ctx) => _CameraStreamSheet(),
  );
}

class _CameraStreamSheet extends StatefulWidget {
  @override
  State<_CameraStreamSheet> createState() => _CameraStreamSheetState();
}

class _CameraStreamSheetState extends State<_CameraStreamSheet> {
  Timer? _timer;
  bool _busy = false;
  bool _streaming = OhosCameraStreamController.streaming;
  String _position = OhosCameraStreamController.position;
  bool _auto = OhosCameraStreamController.autoEnabled;
  double _fps = 0;
  String _error = '';

  @override
  void initState() {
    super.initState();
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    final s = await OhosCameraStreamController.getState();
    if (!mounted || s == null) return;
    setState(() {
      _streaming = s['streaming'] == true;
      _position = (s['position'] as String?) ?? _position;
      _fps = (s['fps'] as num?)?.toDouble() ?? 0;
      _error = (s['error'] as String?) ?? '';
    });
  }

  Future<void> _toggleStream() async {
    if (_busy) return;
    setState(() => _busy = true);
    if (_streaming) {
      await OhosCameraStreamController.stop();
      showToast('已停止摄像头推流');
    } else {
      final ok = await OhosCameraStreamController.start();
      showToast(ok ? '已开启摄像头推流' : '开启失败，请确认直连网络及相机权限');
    }
    await _refresh();
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _switchLens() async {
    if (_busy) return;
    setState(() => _busy = true);
    await OhosCameraStreamController.switchLens();
    await _refresh();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final lensLabel = _position == 'front' ? '前置镜头' : '后置镜头';
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  _streaming ? Icons.videocam : Icons.videocam_off,
                  color: _streaming ? Colors.green : Colors.grey,
                ),
                const SizedBox(width: 8),
                Text(
                  _streaming
                      ? '摄像头推流中 · ${_fps.toStringAsFixed(1)} fps'
                      : '摄像头未推流',
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w600),
                ),
                const Spacer(),
                Text(lensLabel, style: const TextStyle(color: Colors.grey)),
              ],
            ),
            if (_error.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(_error,
                  style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
            ],
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('远程连接时自动切换摄像头'),
              subtitle: const Text('断链或退出远程桌面后自动停用并归还'),
              value: _auto,
              onChanged: (v) {
                setState(() => _auto = v);
                OhosCameraStreamController.autoEnabled = v;
              },
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: _busy ? null : _toggleStream,
                    icon: Icon(_streaming ? Icons.stop : Icons.play_arrow),
                    label: Text(_streaming ? '立即停止' : '立即开启'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : _switchLens,
                    icon: const Icon(Icons.cameraswitch),
                    label: Text(_position == 'front' ? '切到后置' : '切到前置'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
