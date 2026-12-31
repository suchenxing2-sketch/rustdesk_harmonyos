import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../common.dart';
import '../models/platform_model.dart';

const int kReskMicPort = 21123;
const int _kReskControlPort = 21120;
const String _kReskMicToken = 'reboot-2026';
const MethodChannel _kPlatformChannel =
    MethodChannel('com.carriez.flutter_hbb/platform');

/// Streams HarmonyOS microphone PCM directly to PC `mic_receiver.py` (:21123),
/// which feeds Windows "CABLE Input (VB-Audio Virtual Cable)" so apps like
/// Tencent Meeting / Voice Typing can use "CABLE Output" as their mic.
///
/// Supports both:
/// - Manual toggle from the remote bottom bar button
/// - Automatic on-demand connect/disconnect by polling PC `/mic/status` (:21120)
///
/// [streamingNotifier] reflects the live connection state for BOTH manual and
/// automatic sessions so the bottom bar icon highlights whenever connected.
class OhosMicStreamController {
  OhosMicStreamController._();

  static final ValueNotifier<bool> streamingNotifier =
      ValueNotifier<bool>(false);
  static bool get streaming => streamingNotifier.value;

  static bool manualOn = false;
  static bool autoActive = false;
  static bool _autoSuppressed = false;

  static HttpClient? _httpClient;
  static Timer? _pollTimer;
  static bool _pollInFlight = false;
  static bool _opInFlight = false;
  static String? _cachedHost;
  static DateTime? _hostCheckedAt;
  static DateTime? _backoffUntil;

  static void _setStreaming(bool val) {
    if (streamingNotifier.value != val) {
      streamingNotifier.value = val;
    }
  }

  static Future<String?> _resolveDirectPcHost() async {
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

  static void startAutoPolling() {
    if (!isOhos) return;
    _pollTimer?.cancel();
    _httpClient ??= HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 1200);
    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 800),
      (_) => unawaited(_pollMicDemand()),
    );
  }

  static void stopAutoPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _autoSuppressed = false;
    _httpClient?.close(force: true);
    _httpClient = null;
  }

  static Future<void> _pollMicDemand() async {
    if (!isOhos || _pollInFlight || _opInFlight) return;
    final now = DateTime.now();
    if (_backoffUntil != null && now.isBefore(_backoffUntil!)) return;

    final host = await _resolveDirectPcHost();
    if (host == null) {
      _backoffUntil = DateTime.now().add(const Duration(seconds: 4));
      return;
    }

    _pollInFlight = true;
    try {
      final client = _httpClient;
      if (client == null) return;
      final uri = Uri.http('$host:$_kReskControlPort', '/mic/status');
      final req = await client.getUrl(uri).timeout(
            const Duration(milliseconds: 1200),
          );
      req.headers.set('X-Resk-Action', _kReskMicToken);
      final resp = await req.close().timeout(
            const Duration(milliseconds: 1200),
          );
      final body = await utf8.decoder.bind(resp).join();
      if (resp.statusCode != 200) {
        _backoffUntil = DateTime.now().add(const Duration(seconds: 3));
        return;
      }
      _backoffUntil = null;
      final data = jsonDecode(body);
      if (data is! Map<String, dynamic>) return;
      final needed = data['micNeeded'] == true;
      if (needed) {
        if (!streaming && !manualOn && !_autoSuppressed) {
          final ok = await start(isAuto: true);
          if (!ok) {
            _backoffUntil = DateTime.now().add(const Duration(seconds: 5));
          }
        }
      } else {
        _autoSuppressed = false;
        if (autoActive && !manualOn && streaming) {
          await stop(silent: false, autoDisconnect: true);
        }
      }
    } catch (_) {
      _backoffUntil = DateTime.now().add(const Duration(seconds: 3));
    } finally {
      _pollInFlight = false;
    }
  }

  static Future<bool> toggle() async {
    if (!isOhos) return false;
    if (streaming) {
      final wasAuto = autoActive && !manualOn;
      manualOn = false;
      autoActive = false;
      if (wasAuto) {
        _autoSuppressed = true;
      }
      await stop();
      return false;
    }
    _autoSuppressed = false;
    manualOn = true;
    autoActive = false;
    final ok = await start(isAuto: false);
    if (!ok) {
      manualOn = false;
    }
    return ok;
  }

  static Future<bool> start({bool isAuto = false}) async {
    if (!isOhos || _opInFlight) return streaming;
    _opInFlight = true;
    try {
      final host = await _resolveDirectPcHost();
      if (host == null) {
        if (!isAuto) {
          showToast('当前为公网隧道模式，暂不支持直连麦克风');
        }
        return false;
      }
      final ok = await _kPlatformChannel.invokeMethod<bool>('startMicStream', {
        'host': host,
        'port': kReskMicPort,
        'token': _kReskMicToken,
      });
      final started = ok == true;
      _setStreaming(started);
      autoActive = started && isAuto;
      if (started) {
        showToast(
          isAuto ? '检测到电脑需要麦克风，已自动接入' : '麦克风已接入电脑 (CABLE Output)',
        );
      } else if (!isAuto) {
        showToast('麦克风开启失败，请确认权限和电脑接收端');
      }
      return started;
    } catch (e) {
      _setStreaming(false);
      autoActive = false;
      if (!isAuto) {
        showToast('麦克风异常: $e');
      }
      return false;
    } finally {
      _opInFlight = false;
    }
  }

  static Future<void> stop({
    bool silent = false,
    bool autoDisconnect = false,
  }) async {
    if (!isOhos) return;
    _opInFlight = true;
    try {
      _setStreaming(false);
      autoActive = false;
      if (!autoDisconnect) {
        manualOn = false;
      }
      try {
        await _kPlatformChannel.invokeMethod<void>('stopMicStream');
      } catch (_) {}
      if (!silent && autoDisconnect) {
        showToast('电脑已释放麦克风，已自动断开');
      }
    } finally {
      _opInFlight = false;
    }
  }
}
