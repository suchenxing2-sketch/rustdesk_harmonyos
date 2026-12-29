// Offline tests for flutter/lib/utils/resk_config_core.dart and
// flutter/lib/utils/resk_config_sync.dart (round 2).
//
// STATUS: NOT EXECUTED on the machine that produced this round (no Dart /
// Flutter SDK installed there). All payloads are fake, using the reserved
// `.example.test` names; nothing here touches the network, the filesystem or
// the Rust FFI.
//
// How to run (after applying patches/change.patch to rustdesk_harmonyos):
//   1. copy this file to   rustdesk_harmonyos/flutter/test/resk_config_sync_test.dart
//   2. cd rustdesk_harmonyos/flutter
//   3. flutter test test/resk_config_sync_test.dart
//
// The tests drive the real ReskConfigSync through createForTest(...) with a
// FakePlatform (in-memory options map + write log), fake text fetchers and a
// fake active-session probe.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_hbb/utils/resk_config_core.dart';
import 'package:flutter_hbb/utils/resk_config_sync.dart';

const String fakeOldId = 'old-id.example.test';
const String fakeOldRelay = 'old-relay.example.test';
const String fakeOldKey = 'OLD_FAKE_PUBLIC_KEY';
const String fakeNewId = 'new-id.example.test';
const String fakeNewRelay = 'new-relay.example.test';
const String fakeNewApi = 'https://new-api.example.test';
const String fakeNewKey = 'NEW_FAKE_PUBLIC_KEY';
const String fakeTs = '2026-01-02T10:00:00';

Map<String, String> oldLocalOptions() => <String, String>{
      'custom-rendezvous-server': fakeOldId,
      'relay-server': fakeOldRelay,
      'api-server': '',
      'key': fakeOldKey,
      'allow-websocket': '',
    };

Map<String, String> newCloudOptions() => <String, String>{
      'custom-rendezvous-server': fakeNewId,
      'relay-server': fakeNewRelay,
      'api-server': fakeNewApi,
      'key': fakeNewKey,
      'allow-websocket': 'Y',
    };

/// Mirrors publish_config.build_payload() with fake values only.
String payload({
  Object? revision = 5,
  String mode = 'cloud',
  String idServer = fakeNewId,
  String relayServer = fakeNewRelay,
  String apiServer = fakeNewApi,
  String key = fakeNewKey,
  Object? websocket = true,
  String updatedAt = fakeTs,
  Object? schema = 1,
}) =>
    jsonEncode(<String, Object?>{
      'schema': schema,
      'revision': revision,
      'updated_at': updatedAt,
      'mode': mode,
      'id_server': idServer,
      'relay_server': relayServer,
      'api_server': apiServer,
      'key': key,
      'websocket': websocket,
    });

ReskServerConfig cloudConfig() => ReskServerConfig.parse(payload());
String cloudFp() => reskConfigFingerprint(cloudConfig());

class FakePlatform implements ReskConfigPlatform {
  FakePlatform(
    Map<String, String> initial, {
    this.websocketOptionNo = '',
    Set<String>? failKeys,
  })  : options = Map<String, String>.of(initial),
        failKeys = failKeys ?? <String>{};

  final Map<String, String> options;
  final Map<String, String> localOptions = <String, String>{};
  final List<String> writes = <String>[];
  final List<String> localWrites = <String>[];
  final Set<String> failKeys;

  @override
  final String websocketOptionNo;

  @override
  String getOption(String key) => options[key] ?? '';

  @override
  Future<void> setOption(String key, String value) async {
    writes.add('$key=$value');
    if (failKeys.contains(key)) {
      throw StateError('fake write failure for $key');
    }
    options[key] = value;
  }

  /// Same shape as the Rust get_api_server(): explicit api-server wins,
  /// otherwise it is derived from the rendezvous server.
  @override
  Future<String> getApiServer() async {
    final api = options['api-server'] ?? '';
    if (api.isNotEmpty) {
      return api.endsWith('/') ? api.substring(0, api.length - 1) : api;
    }
    final id = options['custom-rendezvous-server'] ?? '';
    if (id.isNotEmpty) return 'http://$id:21114';
    return 'https://admin.rustdesk.com';
  }

  @override
  String getLocalOption(String key) => localOptions[key] ?? '';

  @override
  Future<void> setLocalOption(String key, String value) async {
    localWrites.add('$key=$value');
    localOptions[key] = value;
  }
}

/// Immediate fake source; a null body simulates an unreachable source.
class FakeFeed {
  String? apiBody;
  String? rawBody;
  int apiCalls = 0;
  int rawCalls = 0;

  Future<String> call(String url) async {
    if (url == ReskConfigSync.kApiUrl) {
      apiCalls++;
      final body = apiBody;
      if (body == null) throw StateError('fake api unavailable');
      return body;
    }
    if (url == ReskConfigSync.kRawUrl) {
      rawCalls++;
      final body = rawBody;
      if (body == null) throw StateError('fake raw unavailable');
      return body;
    }
    throw StateError('unexpected url');
  }
}

/// Source whose answers are completed by the test.
class ManualFeed {
  final List<Completer<String>> pending = <Completer<String>>[];

  Future<String> call(String url) {
    final c = Completer<String>();
    pending.add(c);
    return c.future;
  }
}

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump();
  }
}

class FaultyMarkPlatform extends FakePlatform {
  FaultyMarkPlatform(super.initial, this.fault);
  String fault;

  @override
  Future<void> setLocalOption(String key, String value) async {
    if (fault == 'throw') throw StateError('mark write failed');
    if (fault == 'drop') return;
    await super.setLocalOption(key, value);
    if (fault == 'lost-reply') throw StateError('reply lost');
  }
}

void main() {
  group('Deferred publication ordering', () {
    for (final revision in [4, 5, 6]) {
      testWidgets('a stale or conflicting fallback r$revision cannot replace '
          'deferred r6', (tester) async {
        final platform = FakePlatform(oldLocalOptions());
        final localBody = payload(
          revision: 4,
          mode: 'local',
          idServer: fakeOldId,
          relayServer: fakeOldRelay,
          apiServer: '',
          key: fakeOldKey,
          websocket: false,
        );
        final localFp = reskConfigFingerprint(ReskServerConfig.parse(localBody));
        final previous = '4|$localFp|$fakeTs';
        platform.localOptions[kReskSyncAppliedOption] = previous;
        final feed = FakeFeed()..apiBody = payload(revision: 6);
        var active = true;
        final sync = ReskConfigSync.createForTest(
          platform: platform,
          fetchText: feed.call,
          hasActiveSessionProvider: () => active,
        );
        sync.start();
        await settle(tester);
        expect(platform.writes, isEmpty);
        expect(platform.localWrites, isEmpty);
        active = false;
        feed.apiBody = null;
        feed.rawBody = revision == 4
            ? localBody
            : payload(revision: revision, idServer: 'stale.example.test');
        await tester.pump(const Duration(seconds: 30));
        await settle(tester);
        expect(feed.rawCalls, 1);
        expect(platform.options, oldLocalOptions());
        expect(platform.writes, isEmpty);
        expect(platform.localOptions[kReskSyncAppliedOption], previous);

        feed.apiBody = payload(revision: 6);
        await tester.pump(const Duration(seconds: 30));
        await settle(tester);
        expect(feed.apiCalls, 3);
        expect(platform.options, newCloudOptions());
        expect(platform.localOptions[kReskSyncAppliedOption],
            '6|${cloudFp()}|$fakeTs');
        sync.stop();
      });
    }

    testWidgets('a newer publication supersedes a failed write immediately',
        (tester) async {
      final platform =
          FakePlatform(oldLocalOptions(), failKeys: {'allow-websocket'});
      final feed = FakeFeed()..apiBody = payload(revision: 6);
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await settle(tester);
      expect(platform.options, oldLocalOptions());
      platform.failKeys.clear();
      feed.apiBody = payload(revision: 5);
      feed.rawBody = payload(revision: 7);
      await tester.pump(const Duration(seconds: 30));
      await settle(tester);
      expect(feed.rawCalls, 1);
      expect(platform.options, newCloudOptions());
      expect(platform.localOptions[kReskSyncAppliedOption],
          '7|${cloudFp()}|$fakeTs');
      sync.stop();
    });
  });

  group('Native relay applied mark', () {
    for (final fault in ['throw', 'drop']) {
      testWidgets('mark $fault rolls back cloud writes and retries in 30s',
          (tester) async {
        final platform = FaultyMarkPlatform(oldLocalOptions(), fault);
        const previous = '4|$fakeTs';
        platform.localOptions[kReskSyncAppliedOption] = previous;
        final feed = FakeFeed()..apiBody = payload();
        final loggedOut = <String>[];
        final sync = ReskConfigSync.createForTest(
          platform: platform,
          fetchText: feed.call,
          onApiServerChanged: (old) async => loggedOut.add(old),
        );
        sync.start();
        await settle(tester);
        expect(platform.options, oldLocalOptions());
        expect(platform.localOptions[kReskSyncAppliedOption], previous);
        expect(loggedOut, isEmpty);

        platform.fault = '';
        await tester.pump(const Duration(seconds: 29));
        await settle(tester);
        expect(feed.apiCalls, 1);
        await tester.pump(const Duration(seconds: 1));
        await settle(tester);
        expect(feed.apiCalls, 2);
        expect(platform.options, newCloudOptions());
        expect(platform.localOptions[kReskSyncAppliedOption],
            '5|${cloudFp()}|$fakeTs');
        expect(loggedOut, hasLength(1));
        sync.stop();
      });
    }

    testWidgets('unchanged options retry a missing mark without any restart',
        (tester) async {
      final platform = FaultyMarkPlatform(newCloudOptions(), 'drop');
      final feed = FakeFeed()..apiBody = payload();
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await settle(tester);
      expect(platform.writes, isEmpty);
      expect(platform.localOptions, isEmpty);
      platform.fault = '';
      await tester.pump(const Duration(seconds: 30));
      await settle(tester);
      expect(feed.apiCalls, 2);
      expect(platform.writes, isEmpty);
      expect(platform.localOptions[kReskSyncAppliedOption],
          '5|${cloudFp()}|$fakeTs');
      sync.stop();
    });

    testWidgets('a lost reply after native commit preserves the new profile',
        (tester) async {
      final platform = FaultyMarkPlatform(oldLocalOptions(), 'lost-reply');
      final feed = FakeFeed()..apiBody = payload();
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await settle(tester);
      expect(platform.options, newCloudOptions());
      expect(platform.localOptions[kReskSyncAppliedOption],
          '5|${cloudFp()}|$fakeTs');
      await tester.pump(const Duration(seconds: 30));
      await settle(tester);
      expect(feed.apiCalls, 1);
      sync.stop();
    });
  });


  group('ReskServerConfig.parse', () {
    test('accepts a build_payload shaped document', () {
      final c = ReskServerConfig.parse(payload());
      expect(c.revision, 5);
      expect(c.mode, 'cloud');
      expect(c.idServer, fakeNewId);
      expect(c.relayServer, fakeNewRelay);
      expect(c.apiServer, fakeNewApi);
      expect(c.key, fakeNewKey);
      expect(c.websocket, isTrue);
      expect(c.updatedAt, fakeTs);
    });

    test('accepts local mode, revision 0 and keeps a doc with odd updated_at',
        () {
      final local = ReskServerConfig.parse(payload(
          revision: 0,
          mode: 'local',
          idServer: 'id.example.test',
          relayServer: 'relay.example.test',
          apiServer: '',
          websocket: false,
          updatedAt: '2026-01-02T10:00:00|extra'));
      expect(local.revision, 0);
      expect(local.mode, 'local');
      expect(local.apiServer, '');
      expect(local.websocket, isFalse);
      // updated_at is metadata only: a malformed value is ignored, not fatal.
      expect(local.updatedAt, '');
    });

    test('rejects documents the client must not apply', () {
      final bad = <String>[
        'not json',
        '[]',
        payload(schema: 2),
        payload(schema: '1'),
        payload(schema: 1.0),
        payload(schema: true),
        payload().replaceFirst('"revision":5,', ''),
        payload(revision: -1),
        payload(revision: 5.5),
        payload(revision: '5'),
        payload(revision: '07'),
        payload(revision: true),
        payload(revision: null),
        payload(mode: 'lan'),
        payload(mode: ''),
        payload(idServer: 'new id.example.test'),
        payload(relayServer: 'new-relay.example.test\n'),
        payload(idServer: ''),
        payload(relayServer: ''),
        payload(key: ''),
        payload(key: 'k' * 256),
        payload(idServer: 'i' * 256),
        payload(relayServer: 'r' * 256),
        payload(apiServer: 'ftp://new-api.example.test'),
        payload(apiServer: 'https://new api.example.test'),
        payload(websocket: 'true'),
        payload(websocket: 'false'),
        payload(websocket: 1),
        payload(websocket: 0),
        payload(websocket: null),
      ];
      for (final body in bad) {
        expect(() => ReskServerConfig.parse(body), throwsFormatException,
            reason: 'should reject: $body');
      }
    });

    test('api_server length limit is 300 characters', () {
      final ok = ReskServerConfig.parse(
          payload(apiServer: 'https://' + 'a' * 292));
      expect(ok.apiServer.length, 300);
      expect(
          () => ReskServerConfig.parse(
              payload(apiServer: 'https://' + 'a' * 293)),
          throwsFormatException);
    });
  });

  group('fingerprint / mark / version rules', () {
    test('pure Dart SHA-256 matches standard vectors', () {
      expect(reskSha256Hex(''),
          'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
      expect(reskSha256Hex('abc'),
          'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
      expect(
          reskSha256Hex(
              'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'),
          '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1');
      expect(
          reskSha256Hex('a' * 64),
          'ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb');
    });

    test('content fingerprint is stable and covers every applied field', () {
      final base = cloudConfig();
      final fp = reskConfigFingerprint(base);
      expect(fp, hasLength(64));
      expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(fp), isTrue);

      // revision and updated_at are not content.
      expect(reskConfigFingerprint(ReskServerConfig.parse(payload(revision: 9))),
          fp);
      expect(
          reskConfigFingerprint(
              ReskServerConfig.parse(payload(updatedAt: '2030-12-31T23:59:59'))),
          fp);

      // every applied field changes the fingerprint
      final variants = <ReskServerConfig>[
        ReskServerConfig.parse(payload(mode: 'local')),
        ReskServerConfig.parse(payload(idServer: 'other-id.example.test')),
        ReskServerConfig.parse(payload(relayServer: 'other-relay.example.test')),
        ReskServerConfig.parse(payload(apiServer: 'https://other-api.example.test')),
        ReskServerConfig.parse(payload(key: 'OTHER_FAKE_KEY')),
        ReskServerConfig.parse(payload(websocket: false)),
      ];
      for (final v in variants) {
        expect(reskConfigFingerprint(v), isNot(fp), reason: v.toString());
      }
    });

    test('applied mark encode/decode and legacy two-part mark', () {
      final fp = cloudFp();
      final mark = ReskAppliedMark(5, fp, updatedAt: fakeTs);
      expect(mark.encode(), '5|$fp|$fakeTs');
      final decoded = ReskAppliedMark.decode(mark.encode());
      expect(decoded, isNotNull);
      expect(decoded!.revision, 5);
      expect(decoded.fingerprint, fp);
      expect(decoded.updatedAt, fakeTs);

      final noTs = ReskAppliedMark.decode('5|$fp|');
      expect(noTs!.updatedAt, '');
      expect(noTs.fingerprint, fp);

      // legacy round-1 value: revision known, content unknown
      final legacy = ReskAppliedMark.decode('5|$fakeTs');
      expect(legacy!.revision, 5);
      expect(legacy.fingerprint, '');
      expect(legacy.updatedAt, fakeTs);

      for (final raw in <String>[
        '',
        'garbage',
        '-1|$fp|$fakeTs',
        'x|$fp|$fakeTs',
        '5|not-a-fingerprint|$fakeTs',
        '5|${fp}0|$fakeTs',
        'a|b|c|d',
      ]) {
        expect(ReskAppliedMark.decode(raw), isNull, reason: raw);
      }
    });

    test('version status: revision only, timestamp never orders versions', () {
      final fp = cloudFp();
      final applied = ReskAppliedMark(5, fp, updatedAt: fakeTs);

      expect(reskVersionStatus(cloudConfig(), null), ReskVersionStatus.newer);
      // higher revision wins even with an older timestamp
      expect(
          reskVersionStatus(
              ReskServerConfig.parse(payload(
                  revision: 6, updatedAt: '2000-01-01T00:00:00')),
              applied),
          ReskVersionStatus.newer);
      // lower revision is stale even with a newer timestamp
      expect(
          reskVersionStatus(
              ReskServerConfig.parse(payload(
                  revision: 4, updatedAt: '2099-12-31T23:59:59')),
              applied),
          ReskVersionStatus.stale);
      // same revision + same content, different timestamp -> idempotent
      expect(
          reskVersionStatus(
              ReskServerConfig.parse(
                  payload(updatedAt: '2026-02-02T00:00:00')),
              applied),
          ReskVersionStatus.alreadyApplied);
      // same revision + different content -> conflict
      expect(
          reskVersionStatus(
              ReskServerConfig.parse(payload(idServer: 'other-id.example.test')),
              applied),
          ReskVersionStatus.conflict);
      expect(
          reskVersionStatus(
              ReskServerConfig.parse(payload(websocket: false)), applied),
          ReskVersionStatus.conflict);
      // legacy mark without fingerprint
      const legacy = ReskAppliedMark(5, '', updatedAt: fakeTs);
      expect(reskVersionStatus(cloudConfig(), legacy),
          ReskVersionStatus.sameRevisionUnknownContent);
      expect(
          reskVersionStatus(ReskServerConfig.parse(payload(revision: 4)), legacy),
          ReskVersionStatus.stale);
      expect(
          reskVersionStatus(ReskServerConfig.parse(payload(revision: 6)), legacy),
          ReskVersionStatus.newer);
    });
  });

  group('planReskWrites / rollback / restart keys', () {
    const cur = ReskCurrentOptions(
        idServer: fakeOldId,
        relayServer: fakeOldRelay,
        apiServer: '',
        key: fakeOldKey,
        websocket: false);

    test('writes only the fields that differ; relay only needs no restart', () {
      final relayOnly = ReskServerConfig.parse(payload(
          mode: 'local',
          idServer: fakeOldId,
          relayServer: fakeNewRelay,
          apiServer: '',
          key: fakeOldKey,
          websocket: false));
      final writes = planReskWrites(cur, relayOnly);
      expect(writes.map((w) => w.toString()).toList(),
          ['relay-server=$fakeNewRelay']);
      expect(reskRestartKeys(writes), isEmpty);
    });

    test('orders writes, keeps unchanged restart keys untouched, counts restarts',
        () {
      final cloud = cloudConfig();
      final writes = planReskWrites(cur, cloud, websocketOptionNo: 'N');
      expect(writes.map((w) => w.toString()).toList(), [
        'key=$fakeNewKey',
        'relay-server=$fakeNewRelay',
        'api-server=$fakeNewApi',
        'allow-websocket=Y',
        'custom-rendezvous-server=$fakeNewId',
      ]);
      expect(reskRestartKeys(writes),
          ['api-server', 'allow-websocket', 'custom-rendezvous-server']);

      // api-server unchanged: no api-server write, hence one restart less.
      final idOnly = ReskServerConfig.parse(payload(
          apiServer: '', key: fakeOldKey, websocket: false));
      final idWrites = planReskWrites(cur, idOnly);
      expect(idWrites.map((w) => w.toString()).toList(),
          ['relay-server=$fakeNewRelay', 'custom-rendezvous-server=$fakeNewId']);
      expect(reskRestartKeys(idWrites), ['custom-rendezvous-server']);

      // key only: nothing that restarts the mediator
      final keyOnly = ReskServerConfig.parse(payload(
          mode: 'local',
          idServer: fakeOldId,
          relayServer: fakeOldRelay,
          apiServer: '',
          key: 'ROTATED_FAKE_KEY',
          websocket: false));
      final keyWrites = planReskWrites(cur, keyOnly);
      expect(keyWrites.map((w) => w.toString()).toList(),
          ['key=ROTATED_FAKE_KEY']);
      expect(reskRestartKeys(keyWrites), isEmpty);
    });

    test('restart key classification matches src/flutter_ffi.rs', () {
      expect(reskOptionWriteRestartsMediator('custom-rendezvous-server'), isTrue);
      expect(reskOptionWriteRestartsMediator('api-server'), isTrue);
      expect(reskOptionWriteRestartsMediator('allow-websocket'), isTrue);
      expect(reskOptionWriteRestartsMediator('relay-server'), isFalse);
      expect(reskOptionWriteRestartsMediator('key'), isFalse);
      expect(kReskRestartOptionKeys, hasLength(3));
    });

    test('encodes allow-websocket like mainSetBoolOption', () {
      expect(reskWebsocketOption(true, ''), 'Y');
      expect(reskWebsocketOption(true, 'N'), 'Y');
      expect(reskWebsocketOption(false, ''), '');
      expect(reskWebsocketOption(false, 'N'), 'N');
      const wsOn = ReskCurrentOptions(
          idServer: fakeOldId,
          relayServer: fakeOldRelay,
          apiServer: '',
          key: fakeOldKey,
          websocket: true);
      final wsOff = ReskServerConfig.parse(payload(
          mode: 'local',
          idServer: fakeOldId,
          relayServer: fakeOldRelay,
          apiServer: '',
          key: fakeOldKey,
          websocket: false));
      final writes = planReskWrites(wsOn, wsOff, websocketOptionNo: 'N');
      expect(writes.map((w) => w.toString()).toList(), ['allow-websocket=N']);
      expect(reskRestartKeys(writes), ['allow-websocket']);
    });

    test('rollback restores the previous values in order', () {
      const partial = ReskCurrentOptions(
          idServer: fakeOldId,
          relayServer: fakeNewRelay,
          apiServer: fakeNewApi,
          key: fakeNewKey,
          websocket: false);
      expect(
          planReskRollback(partial, cur, websocketOptionNo: '')
              .map((w) => w.toString())
              .toList(),
          ['key=$fakeOldKey', 'relay-server=$fakeOldRelay', 'api-server=']);
    });
  });

  group('ReskConfigSync', () {
    testWidgets('start applies the cloud config once, marks it and logs out old api',
        (tester) async {
      final platform = FakePlatform(oldLocalOptions());
      final feed = FakeFeed()..apiBody = payload();
      final loggedOut = <String>[];
      final sync = ReskConfigSync.createForTest(
        platform: platform,
        fetchText: feed.call,
        onApiServerChanged: (old) async => loggedOut.add(old),
      );
      sync.start();
      await settle(tester);

      expect(feed.apiCalls, 1);
      expect(feed.rawCalls, 0);
      expect(platform.writes, [
        'key=$fakeNewKey',
        'relay-server=$fakeNewRelay',
        'api-server=$fakeNewApi',
        'allow-websocket=Y',
        'custom-rendezvous-server=$fakeNewId',
      ]);
      expect(platform.options, newCloudOptions());
      expect(platform.localOptions[kReskSyncAppliedOption],
          '5|${cloudFp()}|$fakeTs');
      expect(loggedOut, ['http://$fakeOldId:21114']);
      sync.stop();
    });

    testWidgets('same revision and same content is idempotent (no write, no restart)',
        (tester) async {
      final platform = FakePlatform(newCloudOptions());
      platform.localOptions[kReskSyncAppliedOption] = '5|${cloudFp()}|$fakeTs';
      final feed = FakeFeed()..apiBody = payload();
      final loggedOut = <String>[];
      final sync = ReskConfigSync.createForTest(
        platform: platform,
        fetchText: feed.call,
        onApiServerChanged: (old) async => loggedOut.add(old),
      );
      sync.start();
      await settle(tester);

      expect(feed.apiCalls, 1);
      expect(platform.writes, isEmpty);
      expect(platform.localWrites, isEmpty,
          reason: 'mark already stored with the same value');
      expect(loggedOut, isEmpty);

      // next poll five minutes later: still idempotent
      await tester.pump(const Duration(minutes: 5));
      await settle(tester);
      expect(feed.apiCalls, 2);
      expect(platform.writes, isEmpty);
      expect(platform.localWrites, isEmpty);
      sync.stop();
    });

    testWidgets('same revision with different content is rejected, then a new revision applies',
        (tester) async {
      final platform = FakePlatform(newCloudOptions());
      platform.localOptions[kReskSyncAppliedOption] = '5|${cloudFp()}|$fakeTs';
      final conflict = payload(
          revision: 5,
          idServer: 'conflict-id.example.test',
          relayServer: 'conflict-relay.example.test',
          key: 'CONFLICT_FAKE_KEY');
      final feed = FakeFeed()
        ..apiBody = conflict
        ..rawBody = conflict;
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await settle(tester);

      expect(feed.apiCalls, 1);
      expect(feed.rawCalls, 1);
      expect(platform.writes, isEmpty);
      expect(platform.options, newCloudOptions());
      expect(platform.localOptions[kReskSyncAppliedOption],
          '5|${cloudFp()}|$fakeTs');

      // failed check retries after 30 s, not 5 min
      await tester.pump(const Duration(seconds: 29));
      await settle(tester);
      expect(feed.apiCalls, 1);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(feed.apiCalls, 2);
      expect(feed.rawCalls, 2);
      expect(platform.writes, isEmpty);

      // a proper new revision is accepted
      final next = payload(
          revision: 6,
          updatedAt: '2026-01-02T11:00:00',
          idServer: 'next-id.example.test',
          relayServer: 'next-relay.example.test',
          apiServer: '',
          key: 'NEXT_FAKE_KEY',
          websocket: false,
          mode: 'local');
      feed.apiBody = next;
      await tester.pump(const Duration(seconds: 30));
      await settle(tester);
      expect(feed.apiCalls, 3);
      expect(platform.options['custom-rendezvous-server'],
          'next-id.example.test');
      final expectedFp =
          reskConfigFingerprint(ReskServerConfig.parse(next));
      expect(platform.localOptions[kReskSyncAppliedOption],
          '6|$expectedFp|2026-01-02T11:00:00');
      sync.stop();
    });

    testWidgets('lower revision is rejected even with a newer timestamp',
        (tester) async {
      final platform = FakePlatform(newCloudOptions());
      platform.localOptions[kReskSyncAppliedOption] = '5|${cloudFp()}|$fakeTs';
      final older = payload(
          revision: 4,
          updatedAt: '2099-12-31T23:59:59',
          mode: 'local',
          idServer: 'stale-id.example.test',
          relayServer: 'stale-relay.example.test',
          apiServer: '',
          key: 'STALE_FAKE_KEY',
          websocket: false);
      final feed = FakeFeed()
        ..apiBody = older
        ..rawBody = older;
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await settle(tester);

      expect(feed.apiCalls, 1);
      expect(feed.rawCalls, 1);
      expect(platform.writes, isEmpty);
      expect(platform.options, newCloudOptions());
      expect(platform.localOptions[kReskSyncAppliedOption],
          '5|${cloudFp()}|$fakeTs');

      await tester.pump(const Duration(seconds: 30));
      await settle(tester);
      expect(feed.apiCalls, 2);
      expect(platform.writes, isEmpty);
      sync.stop();
    });

    testWidgets('higher revision is applied even with an older timestamp',
        (tester) async {
      final platform = FakePlatform(newCloudOptions());
      platform.localOptions[kReskSyncAppliedOption] = '5|${cloudFp()}|$fakeTs';
      final next = payload(
          revision: 6,
          updatedAt: '2000-01-01T00:00:00',
          mode: 'local',
          idServer: 'next-id.example.test',
          relayServer: 'next-relay.example.test',
          apiServer: '',
          key: 'NEXT_FAKE_KEY',
          websocket: false);
      final feed = FakeFeed()..apiBody = next;
      final loggedOut = <String>[];
      final sync = ReskConfigSync.createForTest(
        platform: platform,
        fetchText: feed.call,
        onApiServerChanged: (old) async => loggedOut.add(old),
      );
      sync.start();
      await settle(tester);

      expect(platform.options['custom-rendezvous-server'],
          'next-id.example.test');
      expect(platform.options['api-server'], '');
      expect(platform.options['allow-websocket'], '');
      expect(loggedOut, [fakeNewApi]);
      final expectedFp =
          reskConfigFingerprint(ReskServerConfig.parse(next));
      expect(platform.localOptions[kReskSyncAppliedOption],
          '6|$expectedFp|2000-01-01T00:00:00');
      sync.stop();
    });

    testWidgets('higher revision with identical content only advances the mark',
        (tester) async {
      final platform = FakePlatform(newCloudOptions());
      platform.localOptions[kReskSyncAppliedOption] = '5|${cloudFp()}|$fakeTs';
      final feed = FakeFeed()
        ..apiBody = payload(revision: 6, updatedAt: '2026-01-02T11:00:00');
      final loggedOut = <String>[];
      final sync = ReskConfigSync.createForTest(
        platform: platform,
        fetchText: feed.call,
        onApiServerChanged: (old) async => loggedOut.add(old),
      );
      sync.start();
      await settle(tester);

      expect(platform.writes, isEmpty);
      expect(loggedOut, isEmpty);
      expect(platform.localOptions[kReskSyncAppliedOption],
          '6|${cloudFp()}|2026-01-02T11:00:00');
      await tester.pump(const Duration(minutes: 4, seconds: 59));
      await settle(tester);
      expect(feed.apiCalls, 1);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(feed.apiCalls, 2);
      expect(platform.writes, isEmpty);
      sync.stop();
    });

    testWidgets('legacy mark: accepted only when stored options match, then upgraded',
        (tester) async {
      // (a) options already equal the incoming content: idempotent, upgraded mark
      final matching = FakePlatform(newCloudOptions());
      matching.localOptions[kReskSyncAppliedOption] = '5|$fakeTs';
      final feedA = FakeFeed()..apiBody = payload();
      final syncA = ReskConfigSync.createForTest(
          platform: matching, fetchText: feedA.call);
      syncA.start();
      await settle(tester);
      expect(matching.writes, isEmpty);
      expect(matching.localOptions[kReskSyncAppliedOption],
          '5|${cloudFp()}|$fakeTs');
      syncA.stop();

      // (b) options differ: same revision with unknown content is rejected
      final differing = FakePlatform(oldLocalOptions());
      differing.localOptions[kReskSyncAppliedOption] = '5|$fakeTs';
      final feedB = FakeFeed()
        ..apiBody = payload()
        ..rawBody = payload();
      final syncB = ReskConfigSync.createForTest(
          platform: differing, fetchText: feedB.call);
      syncB.start();
      await settle(tester);
      expect(feedB.apiCalls, 1);
      expect(feedB.rawCalls, 1);
      expect(differing.writes, isEmpty);
      expect(differing.options, oldLocalOptions());
      expect(differing.localOptions[kReskSyncAppliedOption], '5|$fakeTs');
      syncB.stop();
    });

    testWidgets('falls back to the raw source when the api source fails',
        (tester) async {
      final platform = FakePlatform(oldLocalOptions());
      final feed = FakeFeed()..rawBody = payload();
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await settle(tester);

      expect(feed.apiCalls, 1);
      expect(feed.rawCalls, 1);
      expect(platform.writes.length, 5);
      expect(platform.options, newCloudOptions());
      expect(platform.localOptions[kReskSyncAppliedOption],
          '5|${cloudFp()}|$fakeTs');
      sync.stop();
    });

    testWidgets(
        'rejected api copy falls back to raw copy with the applied content',
        (tester) async {
      final platform = FakePlatform(newCloudOptions());
      platform.localOptions[kReskSyncAppliedOption] = '5|${cloudFp()}|$fakeTs';
      final feed = FakeFeed()
        ..apiBody = payload(revision: 5, key: 'TAMPERED_FAKE_KEY')
        ..rawBody = payload();
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await settle(tester);

      expect(feed.apiCalls, 1);
      expect(feed.rawCalls, 1);
      expect(platform.writes, isEmpty);
      expect(platform.options, newCloudOptions());
      // raw was accepted as the current revision: next poll is 5 minutes away
      await tester.pump(const Duration(minutes: 4, seconds: 59));
      await settle(tester);
      expect(feed.apiCalls, 1);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(feed.apiCalls, 2);
      sync.stop();
    });

    testWidgets('keeps config and retries after 30s when both sources fail',
        (tester) async {
      final platform = FakePlatform(oldLocalOptions());
      final feed = FakeFeed();
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await settle(tester);

      expect(platform.writes, isEmpty);
      expect(platform.options, oldLocalOptions());
      expect(feed.apiCalls, 1);
      expect(feed.rawCalls, 1);

      await tester.pump(const Duration(seconds: 29));
      await settle(tester);
      expect(feed.apiCalls, 1);

      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(feed.apiCalls, 2);
      expect(feed.rawCalls, 2);
      expect(platform.writes, isEmpty);
      sync.stop();
    });

    testWidgets('rejects an invalid payload and keeps config (30s retry)',
        (tester) async {
      final platform = FakePlatform(oldLocalOptions());
      final feed = FakeFeed()
        ..apiBody = payload(mode: 'lan')
        ..rawBody = payload(mode: 'lan');
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await settle(tester);

      expect(platform.writes, isEmpty);
      expect(platform.options, oldLocalOptions());
      expect(platform.localOptions[kReskSyncAppliedOption], isNull);

      await tester.pump(const Duration(seconds: 30));
      await settle(tester);
      expect(feed.apiCalls, 2);
      sync.stop();
    });

    testWidgets('polls again after 5 minutes when the check succeeded',
        (tester) async {
      final platform = FakePlatform(oldLocalOptions());
      final feed = FakeFeed()..apiBody = payload();
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await settle(tester);
      expect(feed.apiCalls, 1);
      expect(platform.writes.length, 5);
      expect(platform.localWrites.length, 1);

      await tester.pump(const Duration(minutes: 4, seconds: 59));
      await settle(tester);
      expect(feed.apiCalls, 1);

      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(feed.apiCalls, 2);
      expect(platform.writes.length, 5, reason: 'unchanged config: no rewrites');
      expect(platform.localWrites.length, 1,
          reason: 'unchanged mark: no local option rewrite');
      sync.stop();
    });

    testWidgets('rolls back a half-applied config when a write fails',
        (tester) async {
      final platform =
          FakePlatform(oldLocalOptions(), failKeys: {'allow-websocket'});
      final feed = FakeFeed()..apiBody = payload();
      final loggedOut = <String>[];
      final sync = ReskConfigSync.createForTest(
        platform: platform,
        fetchText: feed.call,
        onApiServerChanged: (old) async => loggedOut.add(old),
      );
      sync.start();
      await settle(tester);

      expect(platform.writes, [
        'key=$fakeNewKey',
        'relay-server=$fakeNewRelay',
        'api-server=$fakeNewApi',
        'allow-websocket=Y',
        // Restore key and relay before the API write restarts registration.
        'key=$fakeOldKey',
        'relay-server=$fakeOldRelay',
        'api-server=',
      ]);
      expect(platform.options, oldLocalOptions());
      expect(platform.localOptions[kReskSyncAppliedOption], isNull);
      expect(loggedOut, isEmpty);

      await tester.pump(const Duration(seconds: 30));
      await settle(tester);
      expect(feed.apiCalls, 2);
      sync.stop();
    });

    testWidgets(
        'active session defers a restarting update; applies after the session ends',
        (tester) async {
      final platform = FakePlatform(oldLocalOptions());
      final feed = FakeFeed()..apiBody = payload();
      var active = true;
      final sync = ReskConfigSync.createForTest(
        platform: platform,
        fetchText: feed.call,
        hasActiveSessionProvider: () => active,
      );
      sync.start();
      await settle(tester);

      expect(feed.apiCalls, 1);
      expect(platform.writes, isEmpty,
          reason: 'nothing may be written while a session is running');
      expect(platform.options, oldLocalOptions());
      expect(platform.localOptions[kReskSyncAppliedOption], isNull);

      // deferred update retries on the 30 s failure timer, still deferred
      await tester.pump(const Duration(seconds: 30));
      await settle(tester);
      expect(feed.apiCalls, 2);
      expect(platform.writes, isEmpty);

      // session ended: next retry applies the whole batch at once
      active = false;
      await tester.pump(const Duration(seconds: 30));
      await settle(tester);
      expect(feed.apiCalls, 3);
      expect(platform.writes, [
        'key=$fakeNewKey',
        'relay-server=$fakeNewRelay',
        'api-server=$fakeNewApi',
        'allow-websocket=Y',
        'custom-rendezvous-server=$fakeNewId',
      ]);
      expect(platform.options, newCloudOptions());
      expect(platform.localOptions[kReskSyncAppliedOption],
          '5|${cloudFp()}|$fakeTs');
      sync.stop();
    });

    testWidgets('active session does not block non-restarting writes',
        (tester) async {
      final platform = FakePlatform(oldLocalOptions());
      final localOnly = payload(
          mode: 'local',
          idServer: fakeOldId,
          relayServer: fakeNewRelay,
          apiServer: '',
          key: fakeOldKey,
          websocket: false);
      final feed = FakeFeed()..apiBody = localOnly;
      final sync = ReskConfigSync.createForTest(
        platform: platform,
        fetchText: feed.call,
        hasActiveSessionProvider: () => true,
      );
      sync.start();
      await settle(tester);

      expect(platform.writes, ['relay-server=$fakeNewRelay']);
      expect(platform.options['relay-server'], fakeNewRelay);
      final expectedFp =
          reskConfigFingerprint(ReskServerConfig.parse(localOnly));
      expect(platform.localOptions[kReskSyncAppliedOption],
          '5|$expectedFp|$fakeTs');
      sync.stop();
    });

    testWidgets('active session does not block an idempotent same-content check',
        (tester) async {
      final platform = FakePlatform(newCloudOptions());
      final feed = FakeFeed()..apiBody = payload();
      final sync = ReskConfigSync.createForTest(
        platform: platform,
        fetchText: feed.call,
        hasActiveSessionProvider: () => true,
      );
      sync.start();
      await settle(tester);

      expect(platform.writes, isEmpty);
      expect(platform.localOptions[kReskSyncAppliedOption],
          '5|${cloudFp()}|$fakeTs');
      await tester.pump(const Duration(minutes: 4, seconds: 59));
      await settle(tester);
      expect(feed.apiCalls, 1);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(feed.apiCalls, 2);
      expect(platform.writes, isEmpty);
      sync.stop();
    });

    testWidgets('a resume while a check is in flight runs one more check',
        (tester) async {
      final platform = FakePlatform(oldLocalOptions());
      final feed = ManualFeed();
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await tester.pump();
      expect(feed.pending.length, 1);

      sync.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(feed.pending.length, 1, reason: 'still in flight: queued');

      feed.pending[0].complete(payload());
      await settle(tester);
      expect(platform.writes.length, 5);
      expect(feed.pending.length, 2, reason: 'queued refresh ran after finish');

      feed.pending[1].complete(payload());
      await settle(tester);
      expect(feed.pending.length, 2);
      expect(platform.writes.length, 5, reason: 'second check is a no-op');
      expect(platform.localWrites.length, 1);
      sync.stop();
    });

    testWidgets('a check finishing while paused does not arm a background timer',
        (tester) async {
      final platform = FakePlatform(oldLocalOptions());
      final feed = ManualFeed();
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      await tester.pump();
      expect(feed.pending.length, 1);

      sync.didChangeAppLifecycleState(AppLifecycleState.paused);
      feed.pending[0].complete(payload());
      await settle(tester);
      expect(platform.writes.length, 5);

      await tester.pump(const Duration(minutes: 6));
      await settle(tester);
      expect(feed.pending.length, 1, reason: 'no polling while paused');

      sync.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(feed.pending.length, 2, reason: 'resume refreshes immediately');
      feed.pending[1].complete(payload());
      await settle(tester);
      expect(platform.writes.length, 5);
      sync.stop();
    });

    testWidgets('does nothing on non-OHOS platforms', (tester) async {
      final platform = FakePlatform(oldLocalOptions());
      final feed = FakeFeed()..apiBody = payload();
      final sync = ReskConfigSync.createForTest(
        platform: platform,
        fetchText: feed.call,
        isOhosProvider: () => false,
      );
      sync.start();
      await settle(tester);
      expect(feed.apiCalls, 0);
      expect(platform.writes, isEmpty);
      sync.stop();
    });

    testWidgets('start is idempotent', (tester) async {
      final platform = FakePlatform(oldLocalOptions());
      final feed = FakeFeed()..apiBody = payload();
      final sync = ReskConfigSync.createForTest(
          platform: platform, fetchText: feed.call);
      sync.start();
      sync.start();
      await settle(tester);
      expect(feed.apiCalls, 1);
      expect(platform.writes.length, 5);
      sync.stop();
    });
  });
}
