import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../common.dart';
import '../models/platform_model.dart';

const int kReskCameraPort = 21121;
const String _kReskActionToken = 'reboot-2026';
const String _kCameraConfigRawUrl =
    'https://raw.githubusercontent.com/suchenxing2-sketch/rustdesk_harmonyos/refs/heads/resk-config/camera.json';
const MethodChannel _kPlatformChannel =
    MethodChannel('com.carriez.flutter_hbb/platform');

class _CameraTarget {
  final String host;
  final String baseUrl;
  final int quality;
  final int minIntervalMs;
  final String modeLabel;
  const _CameraTarget({
    required this.host,
    required this.baseUrl,
    required this.quality,
    required this.minIntervalMs,
    required this.modeLabel,
  });
}

/// Controls automatic HarmonyOS camera streaming to the PC virtual camera
/// receiver (`camera_receiver.py` on port 21121, or via Cloudflare tunnel on Plan 2).
class OhosCameraStreamController {
  OhosCameraStreamController._();

  static bool autoEnabled = true; // smart auto-demand: only streams when Pad相机/Meeting is open
  static String position = 'back';
  static bool streaming = false;
  static String lastModeLabel = '';
  static String _activeDirectHost = '';
  static bool _usingCloudFallback = false;
  static int _directFailCount = 0;
  static Timer? _healthTimer;
  static Timer? _demandTimer;
  static bool _demandChecking = false;
  static bool _switching = false;

  static Future<bool?> _queryWanted(String baseUrl) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 1200);
    try {
      final uri = Uri.parse('$baseUrl/camera-status');
      final req = await client
          .getUrl(uri)
          .timeout(const Duration(milliseconds: 1200));
      final resp = await req.close().timeout(const Duration(milliseconds: 1200));
      if (resp.statusCode != 200) return null;
      final text = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(milliseconds: 800));
      final data = jsonDecode(text) as Map<String, dynamic>;
      return data['wanted'] == true;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static void _startDemandWatcher() {
    _demandTimer?.cancel();
    if (!isOhos || !autoEnabled) return;
    _demandTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
      unawaited(_tickDemand());
    });
    unawaited(_tickDemand());
  }

  static Future<void> _tickDemand() async {
    if (!isOhos || !autoEnabled || _demandChecking || _switching) return;
    _demandChecking = true;
    try {
      final directHost = await _readDirectHostFromConfig();
      String? checkUrl;
      if (directHost != null && await _probeDirect(directHost)) {
        checkUrl = 'http://$directHost:$kReskCameraPort';
      } else {
        checkUrl = await _fetchCloudCameraUrl();
      }
      if (checkUrl == null) return;
      final wanted = await _queryWanted(checkUrl);
      if (wanted == null) return;
      if (wanted && !streaming) {
        await start();
      } else if (!wanted && streaming) {
        await _stopStreamOnly();
      }
    } finally {
      _demandChecking = false;
    }
  }

  static Future<void> _stopStreamOnly() async {
    _healthTimer?.cancel();
    _healthTimer = null;
    _usingCloudFallback = false;
    _directFailCount = 0;
    streaming = false;
    try {
      await _kPlatformChannel.invokeMethod<void>('stopCameraStream');
    } catch (_) {
    }
  }

  static Future<bool> _probeDirect(String host) async {
    if (host.isEmpty) return false;
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 2500);
    try {
      final uri = Uri.http('$host:$kReskCameraPort', '/camera-status');
      final req = await client
          .getUrl(uri)
          .timeout(const Duration(milliseconds: 2500));
      final resp = await req.close().timeout(const Duration(milliseconds: 2500));
      await resp.drain<void>().timeout(const Duration(milliseconds: 500));
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static Future<String?> _fetchCloudCameraUrl() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final uri = Uri.parse(_kCameraConfigRawUrl);
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 4));
      req.headers.set('Cache-Control', 'no-cache');
      final resp = await req.close().timeout(const Duration(seconds: 4));
      if (resp.statusCode != 200) return null;
      final text =
          await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 4));
      final data = jsonDecode(text) as Map<String, dynamic>;
      final url = (data['camera_url'] as String? ?? '').trim();
      if (url.startsWith('https://') && url.contains('trycloudflare.com')) {
        return url.replaceAll(RegExp(r'/+$'), '');
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<String?> _readDirectHostFromConfig() async {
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

  static Future<_CameraTarget?> _resolveTarget() async {
    final directHost = await _readDirectHostFromConfig();
    _activeDirectHost = directHost ?? '';

    if (directHost != null) {
      final directOk = await _probeDirect(directHost);
      if (directOk) {
        _usingCloudFallback = false;
        _directFailCount = 0;
        return _CameraTarget(
          host: directHost,
          baseUrl: 'http://$directHost:$kReskCameraPort',
          quality: 52,
          minIntervalMs: 125,
          modeLabel: '局域网直连',
        );
      }
      // Plan 1 unreachable: automatically fall back to Plan 2 cloud tunnel.
      final cloudUrl = await _fetchCloudCameraUrl();
      if (cloudUrl != null) {
        _usingCloudFallback = true;
        _directFailCount = 0;
        return _CameraTarget(
          host: '',
          baseUrl: cloudUrl,
          quality: 48,
          minIntervalMs: 200,
          modeLabel: '云端隧道(备用)',
        );
      }
      return null;
    }

    // RustDesk itself is in Plan 2 cloud mode.
    _usingCloudFallback = false;
    _directFailCount = 0;
    final cloudUrl = await _fetchCloudCameraUrl();
    if (cloudUrl == null) return null;
    return _CameraTarget(
      host: '',
      baseUrl: cloudUrl,
      quality: 48,
      minIntervalMs: 200,
      modeLabel: '云端隧道',
    );
  }

  static void _startHealthMonitor() {
    _healthTimer?.cancel();
    if (_activeDirectHost.isEmpty) return;
    final interval = _usingCloudFallback
        ? const Duration(seconds: 15)
        : const Duration(seconds: 20);
    _healthTimer = Timer.periodic(interval, (_) {
      unawaited(_checkDirectHealth());
    });
  }

  static Future<void> _checkDirectHealth() async {
    if (!streaming || _switching || _activeDirectHost.isEmpty) return;
    final ok = await _probeDirect(_activeDirectHost);
    if (!streaming || _switching) return;

    if (_usingCloudFallback) {
      if (ok) {
        _switching = true;
        try {
          _usingCloudFallback = false;
          _directFailCount = 0;
          final switched = await _startWithTarget(_CameraTarget(
            host: _activeDirectHost,
            baseUrl: 'http://$_activeDirectHost:$kReskCameraPort',
            quality: 52,
            minIntervalMs: 125,
            modeLabel: '局域网直连',
          ));
          if (switched) {
            showToast('摄像头已切回局域网直连');
            _startHealthMonitor();
          }
        } finally {
          _switching = false;
        }
      }
    } else {
      if (ok) {
        _directFailCount = 0;
      } else {
        _directFailCount++;
        if (_directFailCount >= 2) {
          _switching = true;
          try {
            final cloudUrl = await _fetchCloudCameraUrl();
            if (cloudUrl != null && streaming) {
              _usingCloudFallback = true;
              _directFailCount = 0;
              final switched = await _startWithTarget(_CameraTarget(
                host: '',
                baseUrl: cloudUrl,
                quality: 48,
                minIntervalMs: 200,
                modeLabel: '云端隧道(备用)',
              ));
              if (switched) {
                showToast('直连中断，摄像头已切至云端备用');
                _startHealthMonitor();
              }
            }
          } finally {
            _switching = false;
          }
        }
      }
    }
  }

  static Future<bool> _startWithTarget(_CameraTarget target) async {
    final ok = await _kPlatformChannel.invokeMethod<bool>(
      'startCameraStream',
      <String, Object>{
        'host': target.host,
        'port': kReskCameraPort,
        'baseUrl': target.baseUrl,
        'token': _kReskActionToken,
        'position': position,
        'quality': target.quality,
        'minIntervalMs': target.minIntervalMs,
      },
    );
    streaming = ok == true;
    lastModeLabel = target.modeLabel;
    return streaming;
  }

  /// Start smart auto-demand watcher when a remote desktop session connects.
  /// Camera stays completely OFF (0% CPU, 0 lag) until PC opens Pad相机 or Tencent Meeting.
  static Future<bool> startAutoIfDirect() async {
    if (!isOhos || !autoEnabled) return false;
    _startDemandWatcher();
    return true;
  }

  static Future<bool> start({String? overridePosition}) async {
    if (!isOhos) return false;
    if (overridePosition != null) {
      position = overridePosition == 'back' ? 'back' : 'front';
    }
    final target = await _resolveTarget();
    if (target == null) {
      return false;
    }
    try {
      final ok = await _startWithTarget(target);
      if (ok) {
        _startHealthMonitor();
      }
      return ok;
    } catch (_) {
      streaming = false;
      return false;
    }
  }

  static Future<void> stop() async {
    if (!isOhos) return;
    _demandTimer?.cancel();
    _demandTimer = null;
    await _stopStreamOnly();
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
      showToast(ok ? '已开启摄像头推流' : '开启失败，请确认网络及相机权限');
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
                      ? '摄像头推流中 (${OhosCameraStreamController.lastModeLabel.isEmpty ? '已连接' : OhosCameraStreamController.lastModeLabel}) · ${_fps.toStringAsFixed(1)} fps'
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
              title: const Text('按需自动开关摄像头（推荐）'),
              subtitle: const Text('仅在打开 Pad相机 或腾讯会议时推流，平时 0 占用'),
              value: _auto,
              onChanged: (v) {
                setState(() => _auto = v);
                OhosCameraStreamController.autoEnabled = v;
                if (v) {
                  unawaited(OhosCameraStreamController.startAutoIfDirect());
                } else {
                  unawaited(OhosCameraStreamController.stop());
                }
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
