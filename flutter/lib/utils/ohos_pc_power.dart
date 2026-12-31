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

Future<Map<String, dynamic>> _fetchLegionPowerMode(String host) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    final uri = Uri.http('$host:$_kReskControlPort', '/power/mode');
    final req = await client.getUrl(uri).timeout(const Duration(seconds: 3));
    req.headers.set('X-Resk-Action', _kReskRebootAction);
    final resp = await req.close().timeout(const Duration(seconds: 3));
    final text = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 2));
    return (jsonDecode(text) as Map<String, dynamic>?) ?? {'ok': false, 'error': '空响应'};
  } catch (e) {
    return {'ok': false, 'error': '$e'};
  } finally {
    client.close(force: true);
  }
}

Future<Map<String, dynamic>> _setLegionPowerMode(String host, dynamic mode) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
  try {
    final uri = Uri.http('$host:$_kReskControlPort', '/power/mode');
    final req = await client.postUrl(uri).timeout(const Duration(seconds: 4));
    req.headers.set('X-Resk-Action', _kReskRebootAction);
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode({'mode': mode}));
    final resp = await req.close().timeout(const Duration(seconds: 4));
    final text = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 3));
    return (jsonDecode(text) as Map<String, dynamic>?) ?? {'ok': false, 'error': '空响应'};
  } catch (e) {
    return {'ok': false, 'error': '$e'};
  } finally {
    client.close(force: true);
  }
}

/// Show Lenovo Legion Fn+Q thermal mode switcher (安静 / 均衡 / 野兽).
Future<void> showOhosLegionPowerModeSheet(BuildContext context) async {
  if (!isOhos) return;
  final host = await _resolveDirectPcHost();
  if (host == null) {
    showToast('当前为云端隧道模式，暂不支持切换性能模式');
    return;
  }
  if (!context.mounted) return;

  final initial = await _fetchLegionPowerMode(host);
  if (!context.mounted) return;

  await showDialog<void>(
    context: context,
    builder: (ctx) {
      int currentMode = (initial['mode'] as num?)?.toInt() ?? 0;
      bool needsAdmin = initial['needsAdmin'] == true;
      String? msg = initial['msg'] as String?;
      String? error = initial['error'] as String?;
      bool busy = false;

      return StatefulBuilder(
        builder: (ctx, setState) {
          Future<void> apply(dynamic mode) async {
            if (busy) return;
            setState(() {
              busy = true;
              error = null;
            });
            final res = await _setLegionPowerMode(host, mode);
            if (!ctx.mounted) return;
            setState(() {
              busy = false;
              needsAdmin = res['needsAdmin'] == true;
              msg = res['msg'] as String?;
              if (res['ok'] == true) {
                currentMode = (res['mode'] as num?)?.toInt() ?? currentMode;
                final label = res['name'] as String? ?? '模式 $currentMode';
                showToast('已切换为：$label');
              } else {
                error = (res['msg'] ?? res['error'] ?? '切换失败').toString();
              }
            });
          }

          Widget modeTile(int id, String title, String sub, Color color, IconData icon) {
            final selected = currentMode == id;
            return InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: (busy || needsAdmin) ? null : () => apply(id),
              child: Container(
                margin: const EdgeInsets.symmetric(vertical: 4),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: selected ? color.withOpacity(0.18) : Colors.black12,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: selected ? color : Colors.grey.withOpacity(0.35),
                    width: selected ? 1.8 : 1.0,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(icon, color: color, size: 22),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(title, style: TextStyle(fontWeight: FontWeight.w600, color: selected ? color : null)),
                          Text(sub, style: const TextStyle(fontSize: 12, color: Colors.grey)),
                        ],
                      ),
                    ),
                    if (selected) Icon(Icons.check_circle, color: color, size: 20),
                  ],
                ),
              ),
            );
          }

          return AlertDialog(
            title: Row(
              children: [
                const Icon(Icons.speed, size: 22),
                const SizedBox(width: 8),
                const Expanded(child: Text('性能模式 (Fn+Q)')),
                if (busy) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ),
            content: SizedBox(
              width: 300,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (needsAdmin) ...[
                    Container(
                      padding: const EdgeInsets.all(10),
                      margin: const EdgeInsets.only(bottom: 8),
                      decoration: BoxDecoration(
                        color: Colors.orange.withOpacity(0.15),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.orange.withOpacity(0.5)),
                      ),
                      child: Text(
                        msg ?? '请先在电脑双击运行 D:\\resk\\resk-control\\安装拯救者性能模式服务.bat 完成一次授权',
                        style: const TextStyle(fontSize: 12, color: Colors.orange),
                      ),
                    ),
                  ],
                  modeTile(1, '安静模式', '蓝灯 · 低噪音省电', Colors.lightBlueAccent, Icons.eco),
                  modeTile(2, '均衡模式', '白灯 · 日常平衡', Colors.tealAccent, Icons.balance),
                  modeTile(3, '野兽模式', '红灯 · 性能满血', Colors.redAccent, Icons.local_fire_department),
                  if (error != null && !needsAdmin) ...[
                    const SizedBox(height: 8),
                    Text(error!, style: const TextStyle(fontSize: 12, color: Colors.redAccent)),
                  ],
                ],
              ),
            ),
            actions: [
              if (!needsAdmin)
                TextButton.icon(
                  onPressed: busy ? null : () => apply('next'),
                  icon: const Icon(Icons.autorenew, size: 18),
                  label: const Text('循环切换'),
                ),
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('关闭'),
              ),
            ],
          );
        },
      );
    },
  );
}
