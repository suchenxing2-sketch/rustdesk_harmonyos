import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

/// Fetches the active Resk server config published by the PC controller.
///
/// Only public server addresses / the public server key are downloaded.
/// On any failure the current local config is kept unchanged.
class ReskConfigSync with WidgetsBindingObserver {
  ReskConfigSync._();

  static final ReskConfigSync instance = ReskConfigSync._();

  // Fresh API view first; the raw CDN copy is a fallback (it may be up to
  // five minutes stale). Both are fixed, public, unauthenticated URLs.
  static const String kApiUrl =
      'https://api.github.com/repos/suchenxing2-sketch/rustdesk_harmonyos/contents/active.json?ref=resk-config';
  static const String kRawUrl =
      'https://raw.githubusercontent.com/suchenxing2-sketch/rustdesk_harmonyos/refs/heads/resk-config/active.json';
  static const Duration _okInterval = Duration(minutes: 5);
  static const Duration _retryInterval = Duration(seconds: 30);

  bool _started = false;
  bool _checking = false;
  Timer? _timer;
  int? _lastAppliedRevision;

  void start() {
    if (!isOhos || _started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    debugPrint('[resk-sync] started');
    unawaited(_checkNow());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_started) return;
    if (state == AppLifecycleState.resumed) {
      _timer?.cancel();
      unawaited(_checkNow());
    } else if (state == AppLifecycleState.paused) {
      _timer?.cancel();
    }
  }

  Future<void> _checkNow() async {
    if (!_started || _checking) return;
    _checking = true;
    var ok = false;
    try {
      final cfg = await _fetchConfig();
      await _applyConfig(cfg);
      ok = true;
    } catch (e) {
      debugPrint('[resk-sync] update skipped, keeping current config: $e');
    } finally {
      _checking = false;
      if (_started) {
        _timer?.cancel();
        _timer = Timer(ok ? _okInterval : _retryInterval, () {
          unawaited(_checkNow());
        });
      }
    }
  }

  Future<Map<String, dynamic>> _fetchConfig() async {
    Object? lastError;
    for (final url in [kApiUrl, kRawUrl]) {
      try {
        final body = await _getText(url);
        return _parseConfig(body);
      } catch (e) {
        lastError = e;
        debugPrint('[resk-sync] source failed (${url.contains('api.github') ? 'api' : 'raw'}): $e');
      }
    }
    throw StateError('all config sources failed: $lastError');
  }

  Future<String> _getText(String url) async {
    final u = Uri.parse(url);
    final uri = u.replace(queryParameters: {
      ...u.queryParameters,
      '_': DateTime.now().millisecondsSinceEpoch.toString(),
    });
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 10));
      req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github.raw+json');
      final resp = await req.close().timeout(const Duration(seconds: 12));
      final body = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 12));
      if (resp.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      if (body.length > 16384) {
        throw const FormatException('config too large');
      }
      return body;
    } finally {
      client.close(force: true);
    }
  }

  Map<String, dynamic> _parseConfig(String body) {
    final decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('config is not an object');
    }
    if (decoded['schema'] != 1) {
      throw const FormatException('unsupported schema');
    }
    final revValue = decoded['revision'];
    final revision = revValue is int ? revValue : int.tryParse('$revValue');
    if (revision == null || revision < 0) {
      throw const FormatException('bad revision');
    }
    final mode = decoded['mode'];
    if (mode != 'local' && mode != 'cloud') {
      throw const FormatException('bad mode');
    }
    String text(String key, {int maxLen = 255}) {
      final v = decoded[key];
      if (v is! String || v.length > maxLen || v.contains(RegExp(r'\s'))) {
        throw FormatException('bad field $key');
      }
      return v;
    }

    final idServer = text('id_server');
    final relayServer = text('relay_server');
    final apiServer = text('api_server', maxLen: 300);
    final key = text('key');
    final websocket = decoded['websocket'];
    if (idServer.isEmpty || relayServer.isEmpty || key.isEmpty) {
      throw const FormatException('empty required field');
    }
    if (apiServer.isNotEmpty &&
        !apiServer.startsWith('https://') &&
        !apiServer.startsWith('http://')) {
      throw const FormatException('bad api_server');
    }
    if (websocket is! bool) {
      throw const FormatException('bad websocket flag');
    }
    return {
      'revision': revision,
      'mode': mode,
      'id_server': idServer,
      'relay_server': relayServer,
      'api_server': apiServer,
      'key': key,
      'websocket': websocket,
    };
  }

  Future<void> _applyConfig(Map<String, dynamic> cfg) async {
    final revision = cfg['revision'] as int;
    final mode = cfg['mode'] as String;
    final idServer = cfg['id_server'] as String;
    final relayServer = cfg['relay_server'] as String;
    final apiServer = cfg['api_server'] as String;
    final key = cfg['key'] as String;
    final websocket = cfg['websocket'] as bool;

    final curId = bind.mainGetOptionSync(key: 'custom-rendezvous-server');
    final curRelay = bind.mainGetOptionSync(key: 'relay-server');
    final curApi = bind.mainGetOptionSync(key: 'api-server');
    final curKey = bind.mainGetOptionSync(key: 'key');
    final curWs = option2bool(
        kOptionAllowWebSocket,
        bind.mainGetOptionSync(key: kOptionAllowWebSocket));
    if (curId == idServer &&
        curRelay == relayServer &&
        curApi == apiServer &&
        curKey == key &&
        curWs == websocket) {
      if (_lastAppliedRevision != revision) {
        debugPrint('[resk-sync] revision $revision already active ($mode)');
        _lastAppliedRevision = revision;
      }
      return;
    }

    // Write everything else first and the rendezvous server last so the final
    // mediator restart (OHOS) uses the complete new configuration.
    await bind.mainSetOption(key: 'key', value: key);
    await bind.mainSetOption(key: 'relay-server', value: relayServer);
    await bind.mainSetOption(key: 'api-server', value: apiServer);
    await mainSetBoolOption(kOptionAllowWebSocket, websocket);
    await bind.mainSetOption(
        key: 'custom-rendezvous-server', value: idServer);

    final newId = bind.mainGetOptionSync(key: 'custom-rendezvous-server');
    final newRelay = bind.mainGetOptionSync(key: 'relay-server');
    final newApi = bind.mainGetOptionSync(key: 'api-server');
    final newKey = bind.mainGetOptionSync(key: 'key');
    final newWs = option2bool(
        kOptionAllowWebSocket,
        bind.mainGetOptionSync(key: kOptionAllowWebSocket));
    if (newId != idServer ||
        newRelay != relayServer ||
        newApi != apiServer ||
        newKey != key ||
        newWs != websocket) {
      throw StateError('verification failed after applying revision $revision');
    }
    _lastAppliedRevision = revision;
    debugPrint('[resk-sync] applied revision $revision mode=$mode');
  }
}
