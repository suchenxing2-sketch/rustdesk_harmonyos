import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../common.dart';
import '../models/platform_model.dart';

const int _kReskControlPort = 21120;
const String _kReskRebootAction = 'reboot-2026';

Future<String?> _resolveDirectPcHost() async {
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

/// Show a password-free confirmation dialog and send a direct reboot request
/// to the PC helper (`audio_volume.py --serve` on port 21120).
Future<void> confirmAndRebootOhosPc(BuildContext context) async {
  if (!isOhos) return;
  final host = await _resolveDirectPcHost();
  if (host == null) {
    showToast('当前为云端隧道模式，暂不支持一键重启');
    return;
  }
  if (!context.mounted) return;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('重启电脑'),
      content: const Text('确定立即重启电脑？\n约 30–60 秒后会自动重新上线。'),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          style: TextButton.styleFrom(foregroundColor: Colors.orange),
          child: const Text('重启'),
        ),
      ],
    ),
  );
  if (confirmed != true) return;

  final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
  try {
    final uri = Uri.http('$host:$_kReskControlPort', '/reboot');
    final req = await client.postUrl(uri).timeout(const Duration(seconds: 4));
    req.headers.set('X-Resk-Action', _kReskRebootAction);
    req.headers.contentType = ContentType.json;
    req.write('{}');
    final resp = await req.close().timeout(const Duration(seconds: 4));
    await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 2));
    if (resp.statusCode == 200) {
      showToast('已发送重启指令，电脑将在 3 秒后重启');
    } else {
      showToast('重启请求被拒绝 (HTTP ${resp.statusCode})');
    }
  } on TimeoutException {
    showToast('连接电脑超时，请确认直连网络正常');
  } catch (e) {
    showToast('发送重启指令失败: $e');
  } finally {
    client.close(force: true);
  }
}

/// Switch Windows virtual desktop directly via the PC helper (`POST /switch-desktop`
/// on port 21120). Returns true when handled by the PC helper.
Future<bool> switchOhosPcDesktop({required bool toRight}) async {
  if (!isOhos) return false;
  final host = await _resolveDirectPcHost();
  if (host == null) return false;
  final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1200);
  try {
    final uri = Uri.http('$host:$_kReskControlPort', '/switch-desktop');
    final req = await client.postUrl(uri).timeout(const Duration(milliseconds: 1200));
    req.headers.set('X-Resk-Action', _kReskRebootAction);
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode({'dir': toRight ? 'right' : 'left'}));
    final resp = await req.close().timeout(const Duration(milliseconds: 1200));
    await resp.drain<void>().timeout(const Duration(milliseconds: 800));
    return resp.statusCode == 200;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}
