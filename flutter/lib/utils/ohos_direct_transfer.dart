import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../common.dart';
import '../models/platform_model.dart';

const int _kReskTransferPort = 21120;
const String _kReskTransferToken = 'reboot-2026';
const MethodChannel _kPlatformChannel =
    MethodChannel('com.carriez.flutter_hbb/platform');

enum ReskTransferDest { folder, desktop, custom }

class _PickedTransferItem {
  final String path;
  final String name;
  final int size;
  const _PickedTransferItem({
    required this.path,
    required this.name,
    required this.size,
  });
}

/// Manages bidirectional direct file/image transfer between HarmonyOS Pad/Phone
/// and the PC helper service (`audio_volume.py` / `direct_transfer.py` on :21120).
class OhosDirectTransfer {
  OhosDirectTransfer._();

  static Timer? _pollTimer;
  static bool _polling = false;
  static bool _busy = false;
  static String? _deviceType;
  static String? _deviceId;
  static String? _deviceName;
  static ReskTransferDest _lastDest = ReskTransferDest.folder;
  static String _lastCustomDir = '';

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

  static Future<void> _ensureDeviceIdentity() async {
    if (_deviceId != null) return;
    try {
      final dt =
          await _kPlatformChannel.invokeMethod<String>('getDeviceType') ?? '';
      _deviceType = dt.isEmpty ? 'device' : dt;
      if (dt == 'tablet') {
        _deviceId = 'ohos-pad';
        _deviceName = 'MatePad';
      } else if (dt == 'phone') {
        _deviceId = 'ohos-phone';
        _deviceName = '手机';
      } else {
        _deviceId = 'ohos-$dt';
        _deviceName = dt;
      }
    } catch (_) {
      _deviceType = 'device';
      _deviceId = 'ohos-device';
      _deviceName = 'HarmonyOS设备';
    }
  }

  static void startPolling() {
    if (!isOhos) return;
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      unawaited(_pollOnce());
    });
    unawaited(_pollOnce());
  }

  static Future<void> stopPolling() async {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  /// Save in-memory image bytes (e.g. annotated screenshot) to the HarmonyOS
  /// Gallery via the permissionless confirmation dialog, with Downloads fallback.
  static Future<void> saveBytesToGallery(
      Uint8List bytes, String filename) async {
    if (!isOhos) return;
    final filesDir =
        await _kPlatformChannel.invokeMethod<String>('getFilesDir') ?? '';
    if (filesDir.isEmpty) {
      showToast('无法获取应用存储目录');
      return;
    }
    final inboxDir = Directory('$filesDir/resk_inbox');
    if (!await inboxDir.exists()) {
      await inboxDir.create(recursive: true);
    }
    final tempPath = '${inboxDir.path}/$filename';
    await File(tempPath).writeAsBytes(bytes, flush: true);
    try {
      final res = await _kPlatformChannel
          .invokeMapMethod<String, dynamic>(
            'saveImageToGallery',
            {'tempPath': tempPath, 'filename': filename},
          )
          .timeout(const Duration(seconds: 30));
      if (res != null && res['ok'] == true) {
        showToast('批注截图已存入图库：${res['name'] ?? filename}');
        return;
      }
      if (res != null && res['cancelled'] == true) {
        showToast('已取消保存到图库');
        return;
      }
    } catch (_) {
      // Fallback to Download/Resk直传 below
    }
    try {
      final res = await _kPlatformChannel
          .invokeMapMethod<String, dynamic>(
            'saveToDownloadDir',
            {'tempPath': tempPath, 'filename': filename},
          )
          .timeout(const Duration(seconds: 20));
      showToast('批注截图已存到 下载/Resk直传：${res?['name'] ?? filename}');
    } catch (e) {
      showToast('保存批注截图失败: $e');
    }
  }

  /// Upload in-memory image bytes directly to PC (`D:\桌面\Resk直传`).
  static Future<void> uploadBytesToPc(Uint8List bytes, String filename) async {
    if (!isOhos) return;
    final host = await _resolveDirectPcHost();
    if (host == null) {
      showToast('当前为云端隧道模式，请先切回局域网直连');
      return;
    }
    final filesDir =
        await _kPlatformChannel.invokeMethod<String>('getFilesDir') ?? '';
    if (filesDir.isEmpty) {
      showToast('无法获取应用存储目录');
      return;
    }
    final inboxDir = Directory('$filesDir/resk_inbox');
    if (!await inboxDir.exists()) {
      await inboxDir.create(recursive: true);
    }
    final tempPath = '${inboxDir.path}/$filename';
    await File(tempPath).writeAsBytes(bytes, flush: true);
    try {
      final saved = await _uploadOne(
        host: host,
        item: _PickedTransferItem(
          path: tempPath,
          name: filename,
          size: bytes.length,
        ),
        dest: ReskTransferDest.folder,
        customDir: '',
      );
      showToast('批注截图已直传到电脑：桌面/Resk直传/${saved ?? filename}');
    } catch (e) {
      showToast('直传批注截图失败: $e');
    }
  }

  static Future<void> _pollOnce() async {
    if (!isOhos || _polling || _busy) return;
    _polling = true;
    try {
      final host = await _resolveDirectPcHost();
      if (host == null) return;
      await _ensureDeviceIdentity();

      final client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 1500);
      List<Map<String, dynamic>> items = [];
      try {
        final uri = Uri.http('$host:$_kReskTransferPort', '/transfer/pending', {
          'device': _deviceId ?? 'ohos-device',
          'name': _deviceName ?? 'HarmonyOS设备',
          'type': _deviceType ?? 'device',
        });
        final req = await client
            .getUrl(uri)
            .timeout(const Duration(milliseconds: 1800));
        req.headers.set('X-Resk-Action', _kReskTransferToken);
        final resp =
            await req.close().timeout(const Duration(milliseconds: 1800));
        if (resp.statusCode != 200) return;
        final text = await resp
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(milliseconds: 1500));
        final data = jsonDecode(text) as Map<String, dynamic>;
        final rawItems = data['items'];
        if (rawItems is List) {
          items = rawItems
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
        }
      } catch (_) {
        return;
      } finally {
        client.close(force: true);
      }

      if (items.isEmpty) return;
      _busy = true;
      try {
        for (final item in items) {
          await _receiveOne(host, item);
        }
      } finally {
        _busy = false;
      }
    } finally {
      _polling = false;
    }
  }

  static Future<void> _receiveOne(
      String host, Map<String, dynamic> item) async {
    final id = (item['id'] as String? ?? '').trim();
    final name = (item['name'] as String? ?? 'file').trim();
    final isImage = item['is_image'] == true;
    if (id.isEmpty) return;

    String? tempPath;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      final filesDir =
          await _kPlatformChannel.invokeMethod<String>('getFilesDir') ?? '';
      if (filesDir.isEmpty) return;
      final inboxDir = Directory('$filesDir/resk_inbox');
      if (!await inboxDir.exists()) {
        await inboxDir.create(recursive: true);
      }
      final safeName = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      tempPath = '${inboxDir.path}/${id}_$safeName';

      final uri =
          Uri.http('$host:$_kReskTransferPort', '/transfer/file/$id');
      final req =
          await client.getUrl(uri).timeout(const Duration(seconds: 5));
      req.headers.set('X-Resk-Action', _kReskTransferToken);
      final resp = await req.close().timeout(const Duration(seconds: 60));
      if (resp.statusCode != 200) return;

      final outFile = File(tempPath);
      final sink = outFile.openWrite();
      await resp.pipe(sink);
    } catch (e) {
      showToast('接收 $name 失败: $e');
      return;
    } finally {
      client.close(force: true);
    }

    try {
      if (isImage) {
        showToast('收到图片：$name，正在保存到图库…');
        bool savedToGallery = false;
        bool userCancelled = false;
        try {
          final res = await _kPlatformChannel
              .invokeMapMethod<String, dynamic>(
                'saveImageToGallery',
                {'tempPath': tempPath, 'filename': name},
              )
              .timeout(const Duration(seconds: 30));
          if (res != null && res['ok'] == true) {
            savedToGallery = true;
            showToast('已存入图库：${res['name'] ?? name}');
          } else if (res != null && res['cancelled'] == true) {
            userCancelled = true;
            showToast('已取消存入图库，图片未保存');
          }
        } catch (e) {
          showToast('图库弹窗失败($e)，自动改存 下载/Resk直传');
        }
        if (!savedToGallery && !userCancelled) {
          final res = await _kPlatformChannel
              .invokeMapMethod<String, dynamic>(
                'saveToDownloadDir',
                {'tempPath': tempPath, 'filename': name},
              )
              .timeout(const Duration(seconds: 20));
          final finalName = res?['name'] as String? ?? name;
          showToast('已改存：$finalName（下载/Resk直传）');
        }
      } else {
        final res = await _kPlatformChannel
            .invokeMapMethod<String, dynamic>(
              'saveToDownloadDir',
              {'tempPath': tempPath, 'filename': name},
            )
            .timeout(const Duration(seconds: 20));
        final finalName = res?['name'] as String? ?? name;
        showToast('已收到文件：$finalName（下载/Resk直传）');
      }
      await _ackItem(host, id);
    } catch (e) {
      showToast('保存 $name 失败: $e');
      try {
        await File(tempPath).delete();
      } catch (_) {}
      await _ackItem(host, id);
    }
  }

  static Future<void> _ackItem(String host, String id) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3);
    try {
      final uri = Uri.http('$host:$_kReskTransferPort', '/transfer/ack');
      final req =
          await client.postUrl(uri).timeout(const Duration(seconds: 3));
      req.headers.set('X-Resk-Action', _kReskTransferToken);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({'id': id}));
      final resp = await req.close().timeout(const Duration(seconds: 3));
      await resp.drain<void>();
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }

  static Future<Map<String, dynamic>?> _fetchConfig(String host) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3);
    try {
      final uri = Uri.http('$host:$_kReskTransferPort', '/transfer/config');
      final req =
          await client.getUrl(uri).timeout(const Duration(seconds: 3));
      req.headers.set('X-Resk-Action', _kReskTransferToken);
      final resp = await req.close().timeout(const Duration(seconds: 3));
      if (resp.statusCode != 200) return null;
      final text = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 2));
      return jsonDecode(text) as Map<String, dynamic>;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<String?> _pickPcCustomFolder(String host) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4);
    try {
      final uri =
          Uri.http('$host:$_kReskTransferPort', '/transfer/pick-folder');
      final req =
          await client.postUrl(uri).timeout(const Duration(seconds: 4));
      req.headers.set('X-Resk-Action', _kReskTransferToken);
      req.headers.contentType = ContentType.json;
      req.write('{}');
      // Wait up to 2 minutes for user to pick a folder on the PC screen
      final resp = await req.close().timeout(const Duration(minutes: 2));
      final text = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 4));
      final data = jsonDecode(text) as Map<String, dynamic>;
      if (data['ok'] == true) {
        final chosen = (data['path'] as String? ?? '').trim();
        return chosen.isEmpty ? null : chosen;
      }
      return null;
    } catch (e) {
      showToast('打开电脑文件夹选择框失败: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<List<_PickedTransferItem>> _pickItems(
      {required bool gallery}) async {
    final method = gallery ? 'pickGalleryMedia' : 'pickDocuments';
    final raw = await _kPlatformChannel.invokeListMethod<dynamic>(method);
    if (raw == null || raw.isEmpty) return [];
    final out = <_PickedTransferItem>[];
    for (final entry in raw) {
      if (entry is Map) {
        final path = (entry['path'] as String? ?? '').trim();
        final name = (entry['name'] as String? ?? 'file').trim();
        final size = (entry['size'] as num? ?? 0).toInt();
        if (path.isNotEmpty) {
          out.add(_PickedTransferItem(path: path, name: name, size: size));
        }
      }
    }
    return out;
  }

  static Future<String?> _uploadOne({
    required String host,
    required _PickedTransferItem item,
    required ReskTransferDest dest,
    required String customDir,
  }) async {
    final file = File(item.path);
    if (!await file.exists()) {
      throw Exception('本地文件不存在');
    }
    final destStr = dest == ReskTransferDest.desktop
        ? 'desktop'
        : (dest == ReskTransferDest.custom ? 'custom' : 'folder');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      final length = await file.length();
      final uri = Uri.http('$host:$_kReskTransferPort', '/transfer/upload');
      final req =
          await client.postUrl(uri).timeout(const Duration(seconds: 5));
      req.headers.set('X-Resk-Action', _kReskTransferToken);
      req.headers.set('X-Resk-Filename', Uri.encodeComponent(item.name));
      req.headers.set('X-Resk-Dest', destStr);
      if (dest == ReskTransferDest.custom && customDir.isNotEmpty) {
        req.headers.set('X-Resk-Custom-Dir', Uri.encodeComponent(customDir));
      }
      req.contentLength = length;
      req.headers.contentType = ContentType.binary;
      await req.addStream(file.openRead());
      final resp = await req.close().timeout(const Duration(minutes: 5));
      final text = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) {
        throw Exception('HTTP ${resp.statusCode}: $text');
      }
      final data = jsonDecode(text) as Map<String, dynamic>;
      return data['filename'] as String? ?? item.name;
    } finally {
      client.close(force: true);
      try {
        await file.delete();
      } catch (_) {}
    }
  }
}

/// Shows the interactive Pad/Phone -> PC direct transfer dialog.
Future<void> showOhosDirectTransferDialog(BuildContext context) async {
  if (!isOhos) return;
  final host = await OhosDirectTransfer._resolveDirectPcHost();
  if (host == null) {
    showToast('当前为云端隧道模式，直传请先切回局域网直连');
    return;
  }

  final cfg = await OhosDirectTransfer._fetchConfig(host);
  if (cfg != null) {
    final savedCustom = (cfg['custom_dir'] as String? ?? '').trim();
    if (savedCustom.isNotEmpty) {
      OhosDirectTransfer._lastCustomDir = savedCustom;
    }
  }

  if (!context.mounted) return;
  String? initialStatus;
  while (context.mounted) {
    final action = await showDialog<String>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => _DirectTransferDialog(
        host: host,
        initialStatus: initialStatus,
      ),
    );
    if (action != 'pick_custom' || !context.mounted) {
      break;
    }
    showToast('请在电脑弹窗中选择文件夹…');
    final chosen = await OhosDirectTransfer._pickPcCustomFolder(host);
    if (chosen != null && chosen.isNotEmpty) {
      OhosDirectTransfer._lastDest = ReskTransferDest.custom;
      OhosDirectTransfer._lastCustomDir = chosen;
      initialStatus = '已选择：$chosen';
    } else {
      initialStatus = OhosDirectTransfer._lastCustomDir.isNotEmpty
          ? '已保留上次目录：${OhosDirectTransfer._lastCustomDir}'
          : '已取消选择文件夹';
    }
  }
}

class _DirectTransferDialog extends StatefulWidget {
  final String host;
  final String? initialStatus;
  const _DirectTransferDialog({required this.host, this.initialStatus});

  @override
  State<_DirectTransferDialog> createState() => _DirectTransferDialogState();
}

class _DirectTransferDialogState extends State<_DirectTransferDialog> {
  ReskTransferDest _dest = OhosDirectTransfer._lastDest;
  String _customDir = OhosDirectTransfer._lastCustomDir;
  bool _uploading = false;
  late String _statusText = widget.initialStatus ?? '';

  void _selectCustomFolder() {
    if (_uploading) return;
    // Close this modal immediately so it doesn't cover the PC's native folder
    // picker dialog on the remote screen; showOhosDirectTransferDialog will
    // automatically re-open this dialog once the user finishes picking.
    Navigator.of(context).pop('pick_custom');
  }

  Future<void> _pickAndSend({required bool gallery}) async {
    if (_uploading) return;
    if (_dest == ReskTransferDest.custom && _customDir.isEmpty) {
      _selectCustomFolder();
      return;
    }

    List<_PickedTransferItem> items;
    try {
      items = await OhosDirectTransfer._pickItems(gallery: gallery);
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusText = '打开选择器失败：$e');
      return;
    }
    if (items.isEmpty || !mounted) return;

    setState(() {
      _uploading = true;
      _statusText = '准备发送 ${items.length} 个文件…';
    });

    int okCount = 0;
    String? lastSaved;
    String? lastError;
    for (int i = 0; i < items.length; i++) {
      final item = items[i];
      if (mounted) {
        setState(() {
          _statusText = '正在发送 (${i + 1}/${items.length})：${item.name}';
        });
      }
      try {
        lastSaved = await OhosDirectTransfer._uploadOne(
          host: widget.host,
          item: item,
          dest: _dest,
          customDir: _customDir,
        );
        okCount++;
      } catch (e) {
        lastError = '$e';
      }
    }

    if (!mounted) return;
    final destLabel = _dest == ReskTransferDest.desktop
        ? '桌面'
        : (_dest == ReskTransferDest.custom ? _customDir : '桌面/Resk直传');
    if (okCount == items.length) {
      showToast('已发送 $okCount 个文件到 $destLabel');
      setState(() {
        _uploading = false;
        _statusText = lastSaved != null
            ? '完成：$okCount 个文件 → $destLabel（最后：$lastSaved）'
            : '完成：$okCount 个文件 → $destLabel';
      });
    } else {
      setState(() {
        _uploading = false;
        _statusText = '成功 $okCount/${items.length}，失败原因：${lastError ?? "未知"}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _uploading;
    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.swap_horiz, size: 22),
          SizedBox(width: 8),
          Text('文件 / 图片直传到电脑'),
        ],
      ),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('保存到电脑位置：',
                style: TextStyle(fontSize: 13, color: Colors.black54)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('文件夹'),
                  selected: _dest == ReskTransferDest.folder,
                  onSelected: busy
                      ? null
                      : (_) {
                          setState(() => _dest = ReskTransferDest.folder);
                          OhosDirectTransfer._lastDest =
                              ReskTransferDest.folder;
                        },
                ),
                ChoiceChip(
                  label: const Text('桌面'),
                  selected: _dest == ReskTransferDest.desktop,
                  onSelected: busy
                      ? null
                      : (_) {
                          setState(() => _dest = ReskTransferDest.desktop);
                          OhosDirectTransfer._lastDest =
                              ReskTransferDest.desktop;
                        },
                ),
                ChoiceChip(
                  label: const Text('自定义'),
                  selected: _dest == ReskTransferDest.custom,
                  onSelected: busy ? null : (_) => _selectCustomFolder(),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              _dest == ReskTransferDest.desktop
                  ? '目标：D:\\桌面'
                  : (_dest == ReskTransferDest.custom
                      ? (_customDir.isEmpty
                          ? '目标：点击「自定义」在电脑弹窗选择'
                          : '目标：$_customDir')
                      : '目标：D:\\桌面\\Resk直传'),
              style: const TextStyle(fontSize: 12, color: Colors.black87),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              icon: const Icon(Icons.photo_library_outlined),
              label: const Text('从图库直选图片'),
              onPressed: busy ? null : () => unawaited(_pickAndSend(gallery: true)),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              icon: const Icon(Icons.insert_drive_file_outlined),
              label: const Text('选择文件传输'),
              onPressed:
                  busy ? null : () => unawaited(_pickAndSend(gallery: false)),
            ),
            if (_statusText.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                _statusText,
                style: TextStyle(
                  fontSize: 12,
                  color: _statusText.contains('失败')
                      ? Colors.redAccent
                      : Colors.blueGrey,
                ),
              ),
            ],
            if (_uploading) ...[
              const SizedBox(height: 8),
              const LinearProgressIndicator(),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _uploading ? null : () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
