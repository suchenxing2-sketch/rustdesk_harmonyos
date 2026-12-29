import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/widgets.dart';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/resk_config_core.dart';

/// Local option remembering what was last applied:
/// `<revision>|<content fingerprint>|<updated_at>` (see [ReskAppliedMark]).
/// It is a local option, never an option that is published to the controller.
const String kReskSyncAppliedOption = 'resk-sync-applied';

/// Thin seam over the Rust FFI used by [ReskConfigSync], so the sync logic can
/// be driven with fakes in offline tests.
abstract class ReskConfigPlatform {
  String getOption(String key);
  Future<void> setOption(String key, String value);
  Future<String> getApiServer();
  String getLocalOption(String key);
  Future<void> setLocalOption(String key, String value);

  /// Raw value written for `allow-websocket = false` (`common.dart`
  /// `defaultOptionNo`: '' or 'N' for custom clients).
  String get websocketOptionNo;
}

class _BindReskConfigPlatform implements ReskConfigPlatform {
  @override
  String getOption(String key) => bind.mainGetOptionSync(key: key);

  @override
  Future<void> setOption(String key, String value) =>
      bind.mainSetOption(key: key, value: value);

  @override
  Future<String> getApiServer() => bind.mainGetApiServer();

  @override
  String getLocalOption(String key) => bind.mainGetLocalOption(key: key);

  @override
  Future<void> setLocalOption(String key, String value) =>
      bind.mainSetLocalOption(key: key, value: value);

  @override
  String get websocketOptionNo => defaultOptionNo;
}

typedef ReskTextFetcher = Future<String> Function(String url);

/// Returns true while this device takes part in a session that a mediator
/// restart could disturb.
typedef ReskActiveSessionCheck = bool Function();

Future<void> _logOutFromOldApiServer(String oldApiServer) async {
  if (gFFI.userModel.isLogin) {
    await gFFI.userModel.logOut(apiServer: oldApiServer);
  }
}

/// Best-effort, read-only session probe for the main isolate.
///
/// * Incoming connections (this device controlled by a peer):
///   `gFFI.serverModel.clients` with `disconnected == false`.
/// * Outgoing connection hosted in this isolate (the OHOS phone/tablet layout
///   reuses the global `gFFI`): `gFFI.id` is non-empty and not closed.
///
/// Sessions living in a separate OHOS session window have their own isolate
/// and are not visible here; see report boundary note R2 (needs a Rust query,
/// not added in this round).
bool _defaultHasActiveSession() {
  try {
    for (final client in gFFI.serverModel.clients) {
      if (!client.disconnected) return true;
    }
  } catch (e) {
    debugPrint('[resk-sync] incoming session probe unavailable: $e');
  }
  try {
    if (!gFFI.closed && gFFI.id.isNotEmpty) return true;
  } catch (e) {
    debugPrint('[resk-sync] outgoing session probe unavailable: $e');
  }
  return false;
}

/// Raised when an update that would restart the rendezvous mediator is held
/// back because a session is in progress. Nothing was written; the regular
/// retry timer will try again.
class _ReskDeferredUpdate implements Exception {
  final int revision;
  final List<String> restartKeys;

  const _ReskDeferredUpdate(this.revision, this.restartKeys);

  @override
  String toString() =>
      'deferred during active session: revision $revision needs restart of '
      '${restartKeys.join(',')}';
}

/// Fetches the active Resk server config published by the PC controller.
///
/// Only public server addresses / the public server key are downloaded.
/// On network or parse failure the current local config is kept unchanged.
/// A lower revision, or the same revision with different content, is rejected.
/// When a write fails half way through applying, the previous option values
/// are restored instead of leaving a mixed configuration behind. Updates that
/// would restart the rendezvous mediator are postponed while a session is in
/// progress.
class ReskConfigSync with WidgetsBindingObserver {
  ReskConfigSync._({
    ReskConfigPlatform? platform,
    ReskTextFetcher? fetchText,
    bool Function()? isOhosProvider,
    Future<void> Function(String oldApiServer)? onApiServerChanged,
    ReskActiveSessionCheck? hasActiveSessionProvider,
  })  : _platform = platform ?? _BindReskConfigPlatform(),
        _fetchText = fetchText ?? _httpGetText,
        _isOhos = isOhosProvider ?? (() => isOhos),
        _onApiServerChanged = onApiServerChanged ?? _logOutFromOldApiServer,
        _hasActiveSession = hasActiveSessionProvider ?? _defaultHasActiveSession;

  static final ReskConfigSync instance = ReskConfigSync._();

  /// Builds an isolated instance with fake dependencies for offline tests.
  @visibleForTesting
  static ReskConfigSync createForTest({
    required ReskConfigPlatform platform,
    required ReskTextFetcher fetchText,
    bool Function()? isOhosProvider,
    Future<void> Function(String oldApiServer)? onApiServerChanged,
    ReskActiveSessionCheck? hasActiveSessionProvider,
  }) =>
      ReskConfigSync._(
        platform: platform,
        fetchText: fetchText,
        isOhosProvider: isOhosProvider ?? () => true,
        onApiServerChanged: onApiServerChanged ?? (_) async {},
        hasActiveSessionProvider: hasActiveSessionProvider ?? () => false,
      );

  // Fresh API view first; the raw CDN copy is a fallback (it may be up to
  // five minutes stale). Both are fixed, public, unauthenticated URLs.
  // Address policy is unchanged from round 1 (no new backend/URL added).
  static const String kApiUrl =
      'https://api.github.com/repos/suchenxing2-sketch/rustdesk_harmonyos/contents/active.json?ref=resk-config';
  static const String kRawUrl =
      'https://raw.githubusercontent.com/suchenxing2-sketch/rustdesk_harmonyos/refs/heads/resk-config/active.json';
  static const Duration _okInterval = Duration(minutes: 5);
  static const Duration _retryInterval = Duration(seconds: 30);

  final ReskConfigPlatform _platform;
  final ReskTextFetcher _fetchText;
  final bool Function() _isOhos;
  final Future<void> Function(String oldApiServer) _onApiServerChanged;
  final ReskActiveSessionCheck _hasActiveSession;

  bool _started = false;
  bool _checking = false;
  bool _paused = false;
  bool _checkAgain = false;
  Timer? _timer;
  ReskAppliedMark? _lastAppliedMark;

  // Keep a pending version separate from the committed native relay mark.
  // A stale CDN copy must not replace a newer publication after a session
  // deferral or a failed write, nor turn a retry into a 5-minute wait.
  ReskAppliedMark? _pendingMark;

  void start() {
    if (!_isOhos() || _started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    debugPrint('[resk-sync] started');
    unawaited(_checkNow());
  }

  /// Stops polling and detaches from the lifecycle observer.
  void stop() {
    if (!_started) return;
    _started = false;
    _timer?.cancel();
    _timer = null;
    WidgetsBinding.instance.removeObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_started) return;
    if (state == AppLifecycleState.resumed) {
      _paused = false;
      _timer?.cancel();
      _timer = null;
      unawaited(_checkNow());
    } else if (state == AppLifecycleState.paused) {
      _paused = true;
      _timer?.cancel();
      _timer = null;
    }
  }

  Future<void> _checkNow() async {
    if (!_started) return;
    if (_checking) {
      // A check is already in flight (for example it started just before the
      // app was resumed): run once more when it finishes instead of silently
      // dropping this refresh request.
      _checkAgain = true;
      return;
    }
    _checking = true;
    var ok = false;
    try {
      final cfg = await _fetchConfig();
      _pendingMark = ReskAppliedMark(cfg.revision, reskConfigFingerprint(cfg));
      await _applyConfig(cfg);
      _pendingMark = null;
      ok = true;
    } on _ReskDeferredUpdate catch (e) {
      debugPrint('[resk-sync] update $e');
    } catch (e) {
      debugPrint('[resk-sync] update failed: $e');
    } finally {
      _checking = false;
      if (_started && !_paused) {
        _timer?.cancel();
        _timer = Timer(ok ? _okInterval : _retryInterval, () {
          _timer = null;
          unawaited(_checkNow());
        });
      }
      if (_checkAgain) {
        _checkAgain = false;
        if (_started && !_paused) {
          unawaited(_checkNow());
        }
      }
    }
  }

  Future<ReskServerConfig> _fetchConfig() async {
    Object? lastError;
    for (final url in [kApiUrl, kRawUrl]) {
      try {
        final body = await _fetchText(url);
        final cfg = ReskServerConfig.parse(body);
        final applied = _appliedMark();
        final status = reskVersionStatus(cfg, applied);
        if (status == ReskVersionStatus.stale) {
          throw StateError(
              'stale revision ${cfg.revision} < applied ${applied?.revision}');
        }
        if (status == ReskVersionStatus.conflict) {
          throw StateError(
              'revision ${cfg.revision} was already applied with different content');
        }
        if (status == ReskVersionStatus.sameRevisionUnknownContent &&
            !_readOptions().matches(cfg)) {
          throw StateError(
              'revision ${cfg.revision} was already applied with unknown content');
        }
        final pendingStatus = reskVersionStatus(cfg, _pendingMark);
        if (pendingStatus == ReskVersionStatus.stale ||
            pendingStatus == ReskVersionStatus.conflict) {
          throw StateError(
              'revision ${cfg.revision} rejected against pending revision '
              '${_pendingMark?.revision}');
        }
        return cfg;
      } catch (e) {
        lastError = e;
        debugPrint(
            '[resk-sync] source rejected (${url.contains('api.github') ? 'api' : 'raw'}): $e');
      }
    }
    throw StateError('all config sources failed: $lastError');
  }

  ReskAppliedMark? _appliedMark() {
    final persisted = ReskAppliedMark.decode(
        _platform.getLocalOption(kReskSyncAppliedOption));
    final memory = _lastAppliedMark;
    if (persisted == null) return memory;
    if (memory == null) return persisted;
    if (memory.revision > persisted.revision) return memory;
    if (memory.revision < persisted.revision) return persisted;
    // Same revision: prefer the mark that carries a content fingerprint;
    // in-memory state wins a tie because it reflects the latest in-run apply.
    if (memory.fingerprint.isNotEmpty) return memory;
    return persisted;
  }

  Future<void> _persistMark(ReskServerConfig cfg) async {
    final mark = ReskAppliedMark(cfg.revision, reskConfigFingerprint(cfg),
        updatedAt: cfg.updatedAt);
    // The OHOS native relay path reads this option directly. A successful
    // setOption batch alone cannot make a cloud profile usable.
    final encoded = mark.encode();
    if (_platform.getLocalOption(kReskSyncAppliedOption) != encoded) {
      try {
        await _platform.setLocalOption(kReskSyncAppliedOption, encoded);
      } catch (_) {
        // A failed reply can arrive after the native write has committed.
        if (_platform.getLocalOption(kReskSyncAppliedOption) != encoded) {
          rethrow;
        }
      }
      if (_platform.getLocalOption(kReskSyncAppliedOption) != encoded) {
        throw StateError('applied revision read-back mismatch');
      }
    }
    _lastAppliedMark = mark;
  }

  ReskCurrentOptions _readOptions() => ReskCurrentOptions(
        idServer: _platform.getOption(kReskKeyIdServer),
        relayServer: _platform.getOption(kReskKeyRelayServer),
        apiServer: _platform.getOption(kReskKeyApiServer),
        key: _platform.getOption(kReskKeyKey),
        websocket: option2bool(kReskKeyAllowWebSocket,
            _platform.getOption(kReskKeyAllowWebSocket)),
      );

  Future<void> _applyConfig(ReskServerConfig cfg) async {
    final cur = _readOptions();
    if (cur.matches(cfg)) {
      final mark = _appliedMark();
      if (mark == null ||
          mark.revision != cfg.revision ||
          mark.fingerprint != reskConfigFingerprint(cfg)) {
        debugPrint(
            '[resk-sync] revision ${cfg.revision} already active (${cfg.mode})');
      }
      await _persistMark(cfg);
      return;
    }

    // Only fields that differ are written. Unchanged `api-server` and
    // `allow-websocket` values are not rewritten, because each mainSetOption
    // call for them restarts the OHOS rendezvous mediator (src/flutter_ffi.rs).
    // Non-restarting keys go first and `custom-rendezvous-server` goes last,
    // so the final mediator restart uses the complete new configuration.
    final writes = planReskWrites(cur, cfg,
        websocketOptionNo: _platform.websocketOptionNo);
    final restartKeys = reskRestartKeys(writes);
    final oldApiServer = await _platform.getApiServer();
    if (restartKeys.isNotEmpty && _hasActiveSession()) {
      // Applying now would restart the mediator while a session is running.
      // Postpone the whole batch (no partial write) and let the 30 s retry
      // timer check again; a later resume also triggers a check. This check
      // is the last step before the first write (no await in between).
      throw _ReskDeferredUpdate(cfg.revision, restartKeys);
    }

    var issued = 0;
    try {
      for (final w in writes) {
        issued++;
        await _platform.setOption(w.key, w.value);
      }
      if (!_readOptions().matches(cfg)) {
        throw StateError(
            'verification failed after applying revision ${cfg.revision}');
      }
      await _persistMark(cfg);
    } catch (e) {
      final partial = _readOptions();
      if (issued > 0 || !partial.sameAs(cur)) {
        await _rollback(cur, partial);
      }
      rethrow;
    }

    debugPrint('[resk-sync] applied revision ${cfg.revision} '
        'mode=${cfg.mode} writes=${writes.length} restarts=${restartKeys.length}');

    // Same cleanup as the manual settings path (common.dart setServerConfig):
    // after the API server changed, a login that belongs to the old API server
    // is dropped instead of being reused against the new server.
    final newApiServer = await _platform.getApiServer();
    if (oldApiServer.isNotEmpty && oldApiServer != newApiServer) {
      try {
        await _onApiServerChanged(oldApiServer);
      } catch (e) {
        debugPrint('[resk-sync] logout from previous api server failed: $e');
      }
    }
  }

  Future<void> _rollback(
      ReskCurrentOptions previous, ReskCurrentOptions partial) async {
    final restore = planReskRollback(partial, previous,
        websocketOptionNo: _platform.websocketOptionNo);
    for (final w in restore) {
      try {
        await _platform.setOption(w.key, w.value);
      } catch (e) {
        debugPrint('[resk-sync] rollback write ${w.key} failed: $e');
      }
    }
    if (_readOptions().sameAs(previous)) {
      debugPrint('[resk-sync] rolled back to previous config');
    } else {
      debugPrint('[resk-sync] rollback incomplete, config may be mixed');
    }
  }
}

Future<String> _httpGetText(String url) async {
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
    final body = await resp
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 12));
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
