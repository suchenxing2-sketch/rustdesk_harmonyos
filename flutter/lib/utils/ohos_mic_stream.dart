import 'package:flutter/services.dart';

import '../common.dart';
import '../models/platform_model.dart';

const int kReskMicPort = 21123;
const String _kReskMicToken = 'reboot-2026';
const MethodChannel _kPlatformChannel =
    MethodChannel('com.carriez.flutter_hbb/platform');

/// Streams HarmonyOS microphone PCM directly to PC `mic_receiver.py` (:21123),
/// which feeds Windows "CABLE Input (VB-Audio Virtual Cable)" so apps like
/// Tencent Meeting / Voice Typing can use "CABLE Output" as their mic.
class OhosMicStreamController {
  OhosMicStreamController._();

  static bool streaming = false;

  static Future<String?> _resolveDirectPcHost() async {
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

  static Future<bool> toggle() async {
    if (!isOhos) return false;
    if (streaming) {
      await stop();
      return false;
    }
    return await start();
  }

  static Future<bool> start() async {
    if (!isOhos) return false;
    final host = await _resolveDirectPcHost();
    if (host == null) {
      showToast('当前为公网隧道模式，暂不支持直连麦克风');
      return false;
    }
    try {
      final ok = await _kPlatformChannel.invokeMethod<bool>('startMicStream', {
        'host': host,
        'port': kReskMicPort,
        'token': _kReskMicToken,
      });
      streaming = ok == true;
      if (streaming) {
        showToast('麦克风已接入电脑 (CABLE Output)');
      } else {
        showToast('麦克风开启失败，请确认权限和电脑接收端');
      }
      return streaming;
    } catch (e) {
      streaming = false;
      showToast('麦克风异常: $e');
      return false;
    }
  }

  static Future<void> stop() async {
    if (!isOhos) return;
    streaming = false;
    try {
      await _kPlatformChannel.invokeMethod<void>('stopMicStream');
    } catch (_) {}
  }
}
