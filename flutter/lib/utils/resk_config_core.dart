import 'dart:convert';

/// Pure logic for the Resk server-config sync (round 2).
///
/// This file deliberately has no Flutter, FFI or network imports so that
/// validation, write planning, revision rules and the content fingerprint can
/// be unit-tested offline with fake payloads (see
/// test/resk_config_sync_test.dart).
///
/// Publication contract (resk-control/publish_config.py `build_payload`):
///   schema (int 1), revision (non-negative int), updated_at (string, never
///   used for ordering), mode ('local' | 'cloud'), id_server, relay_server,
///   api_server, key (strings), websocket (strict bool).
/// Field names are kept exactly as published on the wire.

/// Option keys touched by the sync. `mainSetOption` restarts the rendezvous
/// mediator on OHOS for [kReskKeyIdServer], [kReskKeyApiServer] and
/// [kReskKeyAllowWebSocket] (src/flutter_ffi.rs `main_set_option`).
const String kReskKeyIdServer = 'custom-rendezvous-server';
const String kReskKeyRelayServer = 'relay-server';
const String kReskKeyApiServer = 'api-server';
const String kReskKeyKey = 'key';
const String kReskKeyAllowWebSocket = 'allow-websocket';

/// Keys whose `mainSetOption` write restarts the OHOS rendezvous mediator.
const List<String> kReskRestartOptionKeys = <String>[
  kReskKeyApiServer,
  kReskKeyAllowWebSocket,
  kReskKeyIdServer,
];

/// Whether writing [key] restarts the rendezvous mediator on OHOS.
bool reskOptionWriteRestartsMediator(String key) =>
    kReskRestartOptionKeys.contains(key);

final RegExp _whitespace = RegExp(r'\s');
final RegExp _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

/// A validated payload produced by `resk-control/publish_config.py`
/// (`build_payload`).
class ReskServerConfig {
  final int revision;
  final String updatedAt;
  final String mode;
  final String idServer;
  final String relayServer;
  final String apiServer;
  final String key;
  final bool websocket;

  const ReskServerConfig({
    required this.revision,
    required this.updatedAt,
    required this.mode,
    required this.idServer,
    required this.relayServer,
    required this.apiServer,
    required this.key,
    required this.websocket,
  });

  /// Parses and validates [body]. Throws [FormatException] for anything the
  /// client must not apply.
  ///
  /// Round-2 rules:
  ///  * [revision] must be a JSON integer >= 0. Booleans, strings (even
  ///    numeric ones), doubles and null are rejected.
  ///  * `websocket` must be a JSON boolean, nothing else.
  ///  * `updated_at` is parsed for diagnostics / display only. It is never
  ///    used to order versions.
  static ReskServerConfig parse(String body) {
    final Object? decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('config is not an object');
    }
    final Object? schema = decoded['schema'];
    if (schema is! int || schema != 1) {
      throw const FormatException('unsupported schema');
    }
    final Object? revValue = decoded['revision'];
    if (revValue is! int || revValue < 0) {
      throw const FormatException('bad revision');
    }
    final Object? modeRaw = decoded['mode'];
    if (modeRaw is! String || (modeRaw != 'local' && modeRaw != 'cloud')) {
      throw const FormatException('bad mode');
    }
    String text(String field, {int maxLen = 255}) {
      final Object? v = decoded[field];
      if (v is! String || v.length > maxLen || v.contains(_whitespace)) {
        throw FormatException('bad field $field');
      }
      return v;
    }

    final String idServer = text('id_server');
    final String relayServer = text('relay_server');
    final String apiServer = text('api_server', maxLen: 300);
    final String key = text('key');
    final Object? websocketRaw = decoded['websocket'];
    if (websocketRaw is! bool) {
      throw const FormatException('bad websocket flag');
    }
    final bool websocket = websocketRaw;
    final Object? updatedRaw = decoded['updated_at'];
    final String updatedAt = (updatedRaw is String &&
            updatedRaw.length <= 40 &&
            !updatedRaw.contains('|'))
        ? updatedRaw
        : '';
    if (idServer.isEmpty || relayServer.isEmpty || key.isEmpty) {
      throw const FormatException('empty required field');
    }
    if (apiServer.isNotEmpty &&
        !apiServer.startsWith('https://') &&
        !apiServer.startsWith('http://')) {
      throw const FormatException('bad api_server');
    }
    return ReskServerConfig(
      revision: revValue,
      updatedAt: updatedAt,
      mode: modeRaw,
      idServer: idServer,
      relayServer: relayServer,
      apiServer: apiServer,
      key: key,
      websocket: websocket,
    );
  }
}

/// Option values currently stored on the device (`mainGetOptionSync`).
class ReskCurrentOptions {
  final String idServer;
  final String relayServer;
  final String apiServer;
  final String key;
  final bool websocket;

  const ReskCurrentOptions({
    required this.idServer,
    required this.relayServer,
    required this.apiServer,
    required this.key,
    required this.websocket,
  });

  /// Whether the stored values are exactly the ones [cfg] asks for.
  bool matches(ReskServerConfig cfg) =>
      idServer == cfg.idServer &&
      relayServer == cfg.relayServer &&
      apiServer == cfg.apiServer &&
      key == cfg.key &&
      websocket == cfg.websocket;

  bool sameAs(ReskCurrentOptions other) =>
      idServer == other.idServer &&
      relayServer == other.relayServer &&
      apiServer == other.apiServer &&
      key == other.key &&
      websocket == other.websocket;
}

/// One `mainSetOption(key, value)` call.
class ReskOptionWrite {
  final String key;
  final String value;

  const ReskOptionWrite(this.key, this.value);

  @override
  String toString() => '$key=$value';
}

/// Raw option value for `allow-websocket`, same encoding as `mainSetBoolOption`
/// (`common.dart` `bool2option`: `'Y'` or `defaultOptionNo`).
String reskWebsocketOption(bool enabled, String optionNo) =>
    enabled ? 'Y' : optionNo;

List<ReskOptionWrite> _planWrites({
  required ReskCurrentOptions from,
  required ReskCurrentOptions to,
  required String websocketOptionNo,
}) {
  final writes = <ReskOptionWrite>[];
  if (from.key != to.key) {
    writes.add(ReskOptionWrite(kReskKeyKey, to.key));
  }
  if (from.relayServer != to.relayServer) {
    writes.add(ReskOptionWrite(kReskKeyRelayServer, to.relayServer));
  }
  if (from.apiServer != to.apiServer) {
    writes.add(ReskOptionWrite(kReskKeyApiServer, to.apiServer));
  }
  if (from.websocket != to.websocket) {
    writes.add(ReskOptionWrite(
        kReskKeyAllowWebSocket, reskWebsocketOption(to.websocket, websocketOptionNo)));
  }
  if (from.idServer != to.idServer) {
    writes.add(ReskOptionWrite(kReskKeyIdServer, to.idServer));
  }
  return writes;
}

/// Writes needed to move [cur] to [next]. Only fields that differ are written,
/// so unchanged restart-triggering keys (`api-server`, `allow-websocket`,
/// `custom-rendezvous-server`) do not restart the mediator again.
/// Non-restarting keys go first (`key`, `relay-server`) and
/// `custom-rendezvous-server` goes last, so the final restart uses the
/// complete new configuration.
List<ReskOptionWrite> planReskWrites(
  ReskCurrentOptions cur,
  ReskServerConfig next, {
  String websocketOptionNo = '',
}) {
  final target = ReskCurrentOptions(
    idServer: next.idServer,
    relayServer: next.relayServer,
    apiServer: next.apiServer,
    key: next.key,
    websocket: next.websocket,
  );
  return _planWrites(
    from: cur,
    to: target,
    websocketOptionNo: websocketOptionNo,
  );
}

/// Writes that put [previous] back after a partially applied change left the
/// device in [applied]. Same key order as [planReskWrites].
List<ReskOptionWrite> planReskRollback(
  ReskCurrentOptions applied,
  ReskCurrentOptions previous, {
  String websocketOptionNo = '',
}) {
  return _planWrites(
    from: applied,
    to: previous,
    websocketOptionNo: websocketOptionNo,
  );
}

/// Keys among [writes] that will each restart the rendezvous mediator.
List<String> reskRestartKeys(List<ReskOptionWrite> writes) => writes
    .where((ReskOptionWrite w) => reskOptionWriteRestartsMediator(w.key))
    .map((ReskOptionWrite w) => w.key)
    .toList();

// ---------------------------------------------------------------------------
// Content fingerprint (pure Dart SHA-256, no package:crypto dependency)
// ---------------------------------------------------------------------------

const List<int> _kSha256 = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

int _rotr32(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xffffffff;

/// Lower-case hex SHA-256 of the UTF-8 bytes of [input].
String reskSha256Hex(String input) {
  final List<int> bytes = utf8.encode(input);
  final int bitLength = bytes.length * 8;
  final int paddedLength = ((bytes.length + 9 + 63) ~/ 64) * 64;
  final List<int> data = List<int>.filled(paddedLength, 0);
  data.setRange(0, bytes.length, bytes);
  data[bytes.length] = 0x80;
  // 64-bit big-endian message length in bits (inputs here are tiny).
  final int hi = (bitLength ~/ 0x100000000) & 0xffffffff;
  final int lo = bitLength & 0xffffffff;
  data[paddedLength - 8] = (hi >> 24) & 0xff;
  data[paddedLength - 7] = (hi >> 16) & 0xff;
  data[paddedLength - 6] = (hi >> 8) & 0xff;
  data[paddedLength - 5] = hi & 0xff;
  data[paddedLength - 4] = (lo >> 24) & 0xff;
  data[paddedLength - 3] = (lo >> 16) & 0xff;
  data[paddedLength - 2] = (lo >> 8) & 0xff;
  data[paddedLength - 1] = lo & 0xff;

  int h0 = 0x6a09e667;
  int h1 = 0xbb67ae85;
  int h2 = 0x3c6ef372;
  int h3 = 0xa54ff53a;
  int h4 = 0x510e527f;
  int h5 = 0x9b05688c;
  int h6 = 0x1f83d9ab;
  int h7 = 0x5be0cd19;

  final List<int> w = List<int>.filled(64, 0);
  for (int offset = 0; offset < paddedLength; offset += 64) {
    for (int i = 0; i < 16; i++) {
      final int j = offset + i * 4;
      w[i] = (data[j] << 24) |
          (data[j + 1] << 16) |
          (data[j + 2] << 8) |
          data[j + 3];
    }
    for (int i = 16; i < 64; i++) {
      final int s0 =
          _rotr32(w[i - 15], 7) ^ _rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
      final int s1 =
          _rotr32(w[i - 2], 17) ^ _rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    int a = h0;
    int b = h1;
    int c = h2;
    int d = h3;
    int e = h4;
    int f = h5;
    int g = h6;
    int h = h7;
    for (int i = 0; i < 64; i++) {
      final int s1 = _rotr32(e, 6) ^ _rotr32(e, 11) ^ _rotr32(e, 25);
      final int ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final int t1 = (h + s1 + ch + _kSha256[i] + w[i]) & 0xffffffff;
      final int s0 = _rotr32(a, 2) ^ _rotr32(a, 13) ^ _rotr32(a, 22);
      final int maj = (a & b) ^ (a & c) ^ (b & c);
      final int t2 = (s0 + maj) & 0xffffffff;
      h = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }
    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }
  final StringBuffer out = StringBuffer();
  for (final int part in <int>[h0, h1, h2, h3, h4, h5, h6, h7]) {
    out.write(part.toRadixString(16).padLeft(8, '0'));
  }
  return out.toString();
}

/// SHA-256 fingerprint identifying what a publication asks the device to run.
///
/// Covers mode and the five applied option values. It deliberately ignores
/// `revision` (the identity is compared within one revision) and `updated_at`
/// (a timestamp is metadata, not content).
String reskConfigFingerprint(ReskServerConfig cfg) => reskSha256Hex(jsonEncode(
      <Object?>[
        'resk-config/1',
        cfg.mode,
        cfg.idServer,
        cfg.relayServer,
        cfg.apiServer,
        cfg.key,
        cfg.websocket,
      ],
    ));

/// Local-option value remembered across restarts:
/// `<revision>|<fingerprint>|<updated_at>`.
///
/// `updatedAt` is kept for diagnostics only and never takes part in version
/// decisions. A legacy two-part value `<revision>|<updated_at>` (round 1) is
/// still decoded; it carries no fingerprint ([fingerprint] is empty).
class ReskAppliedMark {
  final int revision;
  final String fingerprint;
  final String updatedAt;

  const ReskAppliedMark(this.revision, this.fingerprint, {this.updatedAt = ''});

  String encode() => '$revision|$fingerprint|$updatedAt';

  static ReskAppliedMark? decode(String raw) {
    if (raw.isEmpty) return null;
    final List<String> parts = raw.split('|');
    if (parts.length == 3) {
      final int? rev = int.tryParse(parts[0]);
      final String fp = parts[1];
      if (rev == null || rev < 0) return null;
      if (fp.isNotEmpty && !_sha256Hex.hasMatch(fp)) return null;
      return ReskAppliedMark(rev, fp, updatedAt: parts[2]);
    }
    if (parts.length == 2) {
      final int? rev = int.tryParse(parts[0]);
      if (rev == null || rev < 0) return null;
      return ReskAppliedMark(rev, '', updatedAt: parts[1]);
    }
    return null;
  }
}

/// How [incoming] relates to the mark of what the device already applied.
enum ReskVersionStatus {
  /// No mark yet, or a strictly higher revision. Always acceptable.
  newer,

  /// Same revision, same content fingerprint: applying is a no-op.
  alreadyApplied,

  /// Same revision on a legacy mark that has no fingerprint. Acceptable only
  /// when the stored options already equal the incoming content.
  sameRevisionUnknownContent,

  /// Lower revision than what is already applied: rejected.
  stale,

  /// Same revision but different content: rejected (a revision must never
  /// identify two different configurations).
  conflict,
}

/// Decides whether [incoming] may be applied, using [applied] (the persisted
/// mark merged with the in-memory one).
///
/// Only [revision] orders versions; `updated_at` is intentionally not read.
ReskVersionStatus reskVersionStatus(
    ReskServerConfig incoming, ReskAppliedMark? applied) {
  if (applied == null) return ReskVersionStatus.newer;
  if (incoming.revision < applied.revision) return ReskVersionStatus.stale;
  if (incoming.revision > applied.revision) return ReskVersionStatus.newer;
  if (applied.fingerprint.isEmpty) {
    return ReskVersionStatus.sameRevisionUnknownContent;
  }
  if (reskConfigFingerprint(incoming) == applied.fingerprint) {
    return ReskVersionStatus.alreadyApplied;
  }
  return ReskVersionStatus.conflict;
}
