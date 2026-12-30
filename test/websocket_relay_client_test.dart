import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cubechat/core/transport/frame.dart';
import 'package:cubechat/core/crypto/secp256k1.dart';
import 'package:cubechat/core/transport/nostr/link_quality.dart';
import 'package:cubechat/core/transport/nostr/nostr_event.dart';
import 'package:cubechat/core/transport/nostr/nostr_relay_protocol.dart';
import 'package:cubechat/core/transport/nostr/nostr_frame_codec.dart';
import 'package:cubechat/core/transport/nostr/nostr_signer.dart';
import 'package:cubechat/core/transport/nostr/nostr_transport.dart';
import 'package:cubechat/core/transport/nostr/websocket_relay_client.dart';
import 'package:cubechat/core/util/debug_log.dart';
import 'package:flutter_test/flutter_test.dart';

/// A throwaway in-process relay speaking just enough NIP-01: ack every EVENT
/// with OK, replay stored events to any REQ, then EOSE. Lets the real
/// [WebSocketNostrRelayClient] run over a real socket without a network relay.
class _FakeRelayServer {
  _FakeRelayServer._(this._server);

  final HttpServer _server;
  final List<Map<String, dynamic>> received = [];
  final List<Map<String, dynamic>> _toReplay = [];
  final List<String> reqs = [];
  bool requireAuth = false;
  bool rejectAuth = false;
  final List<NostrEvent> authentications = [];

  /// How this relay answers an EVENT: true for `OK true`, false for a refusal,
  /// null to say nothing at all — the relay that has gone quiet, which is the
  /// case a publish must not hang on.
  bool? okAnswer = true;

  /// What a refusal says. The default is verbatim what damus sends when it is
  /// rate-limiting, which is the refusal that was silently counted as delivery.
  String refusalMessage = 'rate-limited: you are noting too much';

  /// How long every answer (`OK`, `EVENT`, `EOSE`, …) is held before it goes
  /// out — an EDGE link, where the relay is alive and simply far away. Zero
  /// answers at once, exactly as before this existed.
  Duration answerDelay = Duration.zero;

  /// Sockets accepted so far.
  int connections = 0;
  int activeConnections = 0;

  /// Sockets numbered below this take every write and answer nothing — the
  /// socket that died without closing, which is what a suspended iPhone leaves
  /// behind. New sockets are answered as usual.
  int _deafBelow = 0;

  void silenceOpenSockets() => _deafBelow = connections;

  final List<WebSocket> _sockets = [];

  /// Close every socket from the relay's side — a relay that dropped us, so
  /// the client is left waiting on its reconnect timer. The relay itself stays
  /// up and accepts the next connection.
  Future<void> dropSockets() async {
    for (final ws in List.of(_sockets)) {
      await ws.close();
    }
  }

  Completer<void>? _upgradeHold;

  /// Leave every new socket mid-handshake until [releaseUpgrades]: the relay
  /// that is still connecting, as on a cold start over EDGE.
  void holdUpgrades() => _upgradeHold = Completer<void>();

  void releaseUpgrades() {
    _upgradeHold?.complete();
    _upgradeHold = null;
  }

  String get url => 'ws://localhost:${_server.port}';

  static Future<_FakeRelayServer> start() async {
    final server = await HttpServer.bind('localhost', 0);
    final relay = _FakeRelayServer._(server);
    server.listen((req) async {
      if (!WebSocketTransformer.isUpgradeRequest(req)) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }
      await relay._upgradeHold?.future;
      final ws = await WebSocketTransformer.upgrade(req);
      relay._sockets.add(ws);
      final socketNo = relay.connections++;
      relay.activeConnections++;
      final challenge = 'socket-${DateTime.now().microsecondsSinceEpoch}';
      String? authenticatedKey;
      if (relay.requireAuth) ws.add(jsonEncode(['AUTH', challenge]));
      void answer(String text) {
        final delay = relay.answerDelay;
        if (delay == Duration.zero) {
          ws.add(text);
          return;
        }
        unawaited(
          Future<void>.delayed(delay, () {
            // The socket may have closed while the answer was on its way.
            try {
              ws.add(text);
            } catch (_) {}
          }),
        );
      }

      ws.listen(
        (data) async {
          if (socketNo < relay._deafBelow) return;
          final msg = jsonDecode(data as String) as List<dynamic>;
          switch (msg[0]) {
            case 'AUTH':
              final event =
                  NostrEvent.fromJson((msg[1] as Map).cast<String, dynamic>());
              relay.authentications.add(event);
              Uint8List unhex(String value) => Uint8List.fromList([
                    for (var i = 0; i < value.length; i += 2)
                      int.parse(value.substring(i, i + 2), radix: 16),
                  ]);
              final valid = !relay.rejectAuth &&
                  event.kind == 22242 &&
                  event.content.isEmpty &&
                  event.tags.any(
                    (t) =>
                        t.length == 2 &&
                        t[0] == 'challenge' &&
                        t[1] == challenge,
                  ) &&
                  event.tags.any(
                    (t) =>
                        t.length == 2 && t[0] == 'relay' && t[1] == relay.url,
                  ) &&
                  await event.hasValidId() &&
                  await Secp256k1.verify(
                    publicKey: unhex(event.pubkey),
                    message: unhex(event.id!),
                    signature: unhex(event.sig!),
                  );
              if (valid) authenticatedKey = event.pubkey;
              answer(
                jsonEncode([
                  'OK',
                  event.id,
                  valid,
                  valid ? '' : 'restricted: invalid authentication',
                ]),
              );
            case 'EVENT':
              final ev = (msg[1] as Map).cast<String, dynamic>();
              relay.received.add(ev);
              final ok = relay.okAnswer;
              if (ok != null) {
                answer(
                  jsonEncode([
                    'OK',
                    ev['id'],
                    ok,
                    ok ? '' : relay.refusalMessage,
                  ]),
                );
              }
            case 'REQ':
              final subId = msg[1] as String;
              relay.reqs.add(data);
              final filter = (msg[2] as Map).cast<String, dynamic>();
              if (relay.requireAuth &&
                  (filter['#p'] as List?)?.contains(authenticatedKey) != true) {
                answer(
                  jsonEncode([
                    'CLOSED',
                    subId,
                    'auth-required: requested filter requires authentication',
                  ]),
                );
                break;
              }
              for (final ev in relay._toReplay) {
                answer(jsonEncode(['EVENT', subId, ev]));
              }
              answer(jsonEncode(['EOSE', subId]));
          }
        },
        onDone: () {
          relay.activeConnections--;
          relay._sockets.remove(ws);
        },
      );
    });
    return relay;
  }

  /// Queue an event the relay hands to the next subscriber.
  void willDeliver(NostrEvent event) => _toReplay.add(event.toJson());

  Future<void> stop() => _server.close(force: true);
}

/// The real meter, with every timing the pool hands it written down — so a
/// test can check *what* was measured, not only what the meter concluded.
class _RecordingMeter extends LinkQualityMeter {
  _RecordingMeter({super.clock});

  final List<(String url, Duration elapsed)> acks = [];
  final List<String> silences = [];

  /// The `bulk` flag of every ack wait the pool asked for, in order.
  final List<bool> ackWaits = [];

  @override
  Duration ackTimeout({required Duration floor, bool bulk = false}) {
    ackWaits.add(bulk);
    return super.ackTimeout(floor: floor, bulk: bulk);
  }

  @override
  void recordAck(String url, Duration elapsed) {
    acks.add((url, elapsed));
    super.recordAck(url, elapsed);
  }

  @override
  void recordSilence(String url) {
    silences.add(url);
    super.recordSilence(url);
  }
}

/// Wait for [check] to hold, polling the event loop — the client connects,
/// subscribes and receives asynchronously across a real socket.
Future<void> _until(bool Function() check, {String? reason}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!check()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  test('wake during connection keeps one socket', () async {
    final relay = await _FakeRelayServer.start();
    addTearDown(relay.stop);
    final client = WebSocketNostrRelayClient(relayUrls: [relay.url]);
    addTearDown(client.dispose);
    client.start();
    client.wake();
    client.wake();
    await _until(() => client.isConnected);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(relay.connections, 1);
    await client.dispose();
    await _until(() => relay.activeConnections == 0,
        reason: 'all sockets closed');
  });

  // A deterministic identity seed → a real, verifiable BIP-340 signer, so
  // inbound events pass the client's signature gate the same way they will in
  // production.
  final seed = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
  late Secp256k1NostrSigner signer;

  setUpAll(() async {
    signer = await Secp256k1NostrSigner.deriveFromSeed(seed);
  });

  Future<NostrEvent> signedFrameEvent(
    Uint8List frameBytes, {
    required String recipientNpubHex,
    int? createdAt,
  }) {
    return signer.sign(
      NostrEvent(
        pubkey: signer.npubHex,
        createdAt: createdAt ?? DateTime.now().millisecondsSinceEpoch ~/ 1000,
        kind: kCubechatFrameKind,
        tags: [
          [kRecipientTag, recipientNpubHex],
        ],
        content: NostrFrameCodec.encodeContent(frameBytes),
      ),
    );
  }

  final frame = Frame(
    type: FrameType.transport,
    payload: Uint8List.fromList(List<int>.generate(40, (i) => i)),
  ).encode();

  group('authenticated inbox', () {
    test('kind 1059 backlog arrives after AUTH and a renewed REQ', () async {
      final relay = await _FakeRelayServer.start();
      relay.requireAuth = true;
      addTearDown(relay.stop);
      final event =
          await signedFrameEvent(frame, recipientNpubHex: signer.npubHex);
      relay.willDeliver(event);
      final client =
          WebSocketNostrRelayClient(relayUrls: [relay.url], authSigner: signer);
      addTearDown(client.dispose);
      final received = <NostrEvent>[];
      final sub = client
          .subscribe(recipientPubkeyHex: signer.npubHex)
          .listen(received.add);
      addTearDown(sub.cancel);
      client.start();
      await _until(() => received.length == 1, reason: 'authenticated inbox');
      expect(relay.authentications, hasLength(1));
      expect(relay.reqs.length, greaterThanOrEqualTo(2));
      expect(
        relay.received,
        isEmpty,
        reason: 'AUTH is not a published message',
      );
      expect(received.single.id, event.id);
    });

    test('refused authentication cannot deliver or repeatedly sign', () async {
      final relay = await _FakeRelayServer.start();
      relay.requireAuth = true;
      relay.rejectAuth = true;
      addTearDown(relay.stop);
      relay.willDeliver(
        await signedFrameEvent(frame, recipientNpubHex: signer.npubHex),
      );
      final client =
          WebSocketNostrRelayClient(relayUrls: [relay.url], authSigner: signer);
      addTearDown(client.dispose);
      final received = <NostrEvent>[];
      final sub = client
          .subscribe(recipientPubkeyHex: signer.npubHex)
          .listen(received.add);
      addTearDown(sub.cancel);
      client.start();
      await _until(() => relay.authentications.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(received, isEmpty);
      expect(relay.authentications, hasLength(1));
      expect(client.states[relay.url], RelayState.failed);
    });
  });

  group('publish acceptance', () {
    // Short deadline so the silent-relay case doesn't sit out a real timeout.
    const ackTimeout = Duration(milliseconds: 300);

    test('an accepted event reports acceptance', () async {
      final relay = await _FakeRelayServer.start();
      addTearDown(relay.stop);
      final client = WebSocketNostrRelayClient(
        relayUrls: [relay.url],
        publishAckTimeout: ackTimeout,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(() => client.isConnected, reason: 'connect');

      final receipt = await NostrTransport(signer: signer, relay: client)
          .sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame);

      expect(receipt.isAccepted, isTrue);
      expect(receipt.accepted, 1);
      expect(receipt.rejected, 0);
      expect(receipt.silent, 0);
    });

    test('a refusal is reported as refused, not as delivery', () async {
      // This is the bug the receipt exists for: damus answers a burst with
      // "rate-limited: you are noting too much" and drops the event, and the
      // old publish() returned as though it had been sent.
      final relay = await _FakeRelayServer.start();
      addTearDown(relay.stop);
      relay.okAnswer = false;

      final client = WebSocketNostrRelayClient(
        relayUrls: [relay.url],
        publishAckTimeout: ackTimeout,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(() => client.isConnected, reason: 'connect');

      final receipt = await NostrTransport(signer: signer, relay: client)
          .sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame);

      expect(receipt.isAccepted, isFalse);
      expect(receipt.isRefused, isTrue);
      expect(receipt.rejected, 1);
      expect(receipt.rejections.single, contains('rate-limited'));
    });

    test('a relay that never answers resolves as silent, not as a hang',
        () async {
      final relay = await _FakeRelayServer.start();
      addTearDown(relay.stop);
      relay.okAnswer = null; // accepts the write, says nothing

      final client = WebSocketNostrRelayClient(
        relayUrls: [relay.url],
        publishAckTimeout: ackTimeout,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(() => client.isConnected, reason: 'connect');

      final receipt = await NostrTransport(signer: signer, relay: client)
          .sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame)
          .timeout(const Duration(seconds: 3));

      expect(receipt.silent, 1);
      expect(
        receipt.isRefused,
        isFalse,
        reason: 'silence is not a refusal — the event was probably stored',
      );
      expect(receipt.isAccepted, isFalse);
      expect(
        relay.connections,
        1,
        reason: 'it answered the probe, so the socket was left alone',
      );
    });

    test('a socket that died without closing is found out and sent over again',
        () async {
      // An iPhone back from sleep: eight sockets still "connected", every write
      // taken, nothing answered, for three and a half minutes. Two calls rang
      // nowhere and two texts stayed queued.
      final relay = await _FakeRelayServer.start();
      addTearDown(relay.stop);
      final client = WebSocketNostrRelayClient(
        relayUrls: [relay.url],
        publishAckTimeout: ackTimeout,
        probeTimeout: ackTimeout,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(() => client.isConnected, reason: 'connect');

      relay.silenceOpenSockets();
      final receipt = await NostrTransport(signer: signer, relay: client)
          .sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame)
          .timeout(const Duration(seconds: 6));

      expect(
        receipt.isAccepted,
        isTrue,
        reason: 'sent again over the reopened socket, and answered',
      );
      expect(relay.connections, 2);
      expect(
        relay.received,
        hasLength(1),
        reason: 'the dead socket swallowed the first copy',
      );
    });

    test('coming back to the app checks a socket that still looks open',
        () async {
      final relay = await _FakeRelayServer.start();
      addTearDown(relay.stop);
      final client = WebSocketNostrRelayClient(
        relayUrls: [relay.url],
        probeTimeout: ackTimeout,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(() => client.isConnected, reason: 'connect');

      client.wake();
      await Future<void>.delayed(ackTimeout * 2);
      expect(relay.connections, 1, reason: 'a live socket answers and stays');

      relay.silenceOpenSockets();
      client.wake();
      await _until(
        () => relay.connections == 2 && client.isConnected,
        reason: 'the quiet socket reopened',
      );
    });

    test('one relay accepting is enough, even when another refuses', () async {
      final good = await _FakeRelayServer.start();
      final bad = await _FakeRelayServer.start();
      addTearDown(good.stop);
      addTearDown(bad.stop);
      bad.okAnswer = false;

      final client = WebSocketNostrRelayClient(
        relayUrls: [good.url, bad.url],
        publishAckTimeout: ackTimeout,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(() => client.isConnected, reason: 'connect');
      // Both sockets have to be up, or this measures a one-relay pool.
      await _until(
        () =>
            client.states.values
                .where((s) => s == RelayState.connected)
                .length ==
            2,
        reason: 'both relays connected',
      );

      final receipt = await NostrTransport(signer: signer, relay: client)
          .sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame);

      expect(receipt.accepted, 1);
      expect(
        receipt.isAccepted,
        isTrue,
        reason: 'the recipient reads every relay in their own list',
      );
      expect(receipt.isRefused, isFalse);
      // Deliberately not asserting `rejected`: a publish settles the moment one
      // relay accepts, so whether the refusal arrived before that is a race.
      // Waiting for it is what made a file pay the slowest relay's round trip
      // on every one of its chunks.
    });

    Future<void> allUp(WebSocketNostrRelayClient client, int n) => _until(
          () =>
              client.states.values
                  .where((s) => s == RelayState.connected)
                  .length ==
              n,
          reason: '$n relays connected',
        );

    test('media inbox can pause without closing its upload socket', () async {
      final talk = await _FakeRelayServer.start();
      final media = await _FakeRelayServer.start();
      addTearDown(talk.stop);
      addTearDown(media.stop);

      final client = WebSocketNostrRelayClient(
        relayUrls: [talk.url],
        conversationRelayUrls: [talk.url],
        mediaRelayUrls: [media.url],
        subscribeToMedia: false,
        sinceSeconds: 50000,
        mediaSinceSeconds: 12345,
        publishAckTimeout: ackTimeout,
      );
      addTearDown(client.dispose);
      final inbound =
          client.subscribe(recipientPubkeyHex: signer.npubHex).listen((_) {});
      addTearDown(inbound.cancel);
      client.start();
      await allUp(client, 2);
      await _until(() => talk.reqs.isNotEmpty, reason: 'text inbox REQ');
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(media.reqs, isEmpty);
      expect(media.connections, 1, reason: 'upload socket stays connected');

      client.setMediaSubscriptions(true);
      await _until(() => media.reqs.isNotEmpty, reason: 'media inbox REQ');
      final request = jsonDecode(media.reqs.single) as List<dynamic>;
      final filter = (request[2] as Map).cast<String, dynamic>();
      expect(filter['since'], 11745);
      expect(client.mediaSubscriptionsEnabled, isTrue);
    });

    test('a conversation event goes to the conversation lane, not everywhere',
        () async {
      // A field log from 2026-09-16: 192 presence beacons in 19 minutes, each
      // written to all eight relays — media and map included — because
      // conversation had no lane and no lane means every open socket.
      final talk = await _FakeRelayServer.start();
      final meet = await _FakeRelayServer.start();
      final media = await _FakeRelayServer.start();
      final map = await _FakeRelayServer.start();
      for (final r in [talk, meet, media, map]) {
        addTearDown(r.stop);
      }

      final client = WebSocketNostrRelayClient(
        relayUrls: [talk.url],
        conversationRelayUrls: [talk.url, meet.url],
        mediaRelayUrls: [meet.url, media.url],
        locationRelayUrls: [map.url],
        publishAckTimeout: ackTimeout,
      );
      addTearDown(client.dispose);
      client.start();
      await allUp(client, 4);

      final receipt = await NostrTransport(signer: signer, relay: client)
          .sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame);

      expect(receipt.sentTo, 2);
      expect(talk.received, hasLength(1));
      expect(meet.received, hasLength(1));
      expect(media.received, isEmpty, reason: 'a text is not a media chunk');
      expect(map.received, isEmpty, reason: 'nor a map beacon');
    });

    test('with no conversation lane it still reaches every relay', () async {
      // The old shape, kept for anything that builds a pool without lanes.
      final a = await _FakeRelayServer.start();
      final b = await _FakeRelayServer.start();
      addTearDown(a.stop);
      addTearDown(b.stop);

      final client = WebSocketNostrRelayClient(
        relayUrls: [a.url],
        mediaRelayUrls: [b.url],
        publishAckTimeout: ackTimeout,
      );
      addTearDown(client.dispose);
      client.start();
      await allUp(client, 2);

      final receipt = await NostrTransport(signer: signer, relay: client)
          .sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame);
      expect(receipt.sentTo, 2);
    });

    test('a relay that says "too often" is left out while others carry it',
        () async {
      final busy = await _FakeRelayServer.start();
      final calm = await _FakeRelayServer.start();
      addTearDown(busy.stop);
      addTearDown(calm.stop);
      busy.okAnswer = false; // 'rate-limited: you are noting too much'

      final client = WebSocketNostrRelayClient(
        relayUrls: [busy.url, calm.url],
        conversationRelayUrls: [busy.url, calm.url],
        publishAckTimeout: ackTimeout,
      );
      addTearDown(client.dispose);
      client.start();
      await allUp(client, 2);
      final transport = NostrTransport(signer: signer, relay: client);

      await transport.sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame);
      // The refusal can land after the first acceptance settled the publish.
      await _until(() => busy.received.isNotEmpty, reason: 'first write');
      await Future<void>.delayed(const Duration(milliseconds: 100));

      await transport.sendFrame(recipientNpubHex: 'cd' * 32, frameBytes: frame);
      await transport.sendFrame(recipientNpubHex: 'ef' * 32, frameBytes: frame);

      expect(busy.received, hasLength(1),
          reason: 'it asked us to slow down; the next writes are its to skip');
      expect(calm.received, hasLength(3));
    });

    test('a pause never costs the event: alone, the busy relay still gets it',
        () async {
      final busy = await _FakeRelayServer.start();
      addTearDown(busy.stop);
      busy.okAnswer = false;

      final client = WebSocketNostrRelayClient(
        relayUrls: [busy.url],
        conversationRelayUrls: [busy.url],
        publishAckTimeout: ackTimeout,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(() => client.isConnected, reason: 'connect');
      final transport = NostrTransport(signer: signer, relay: client);

      await transport.sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await transport.sendFrame(recipientNpubHex: 'cd' * 32, frameBytes: frame);

      expect(busy.received, hasLength(2));
    });

    group('the media lane writes to its own relay alone', () {
      // A circle is ~80 chunks of ~87 KB. Written to all three media relays,
      // the two extra copies sat in their sockets and went out anyway, so on a
      // phone uplink every circle was uploaded three times.
      Future<
          ({
            _FakeRelayServer own,
            _FakeRelayServer other,
            NostrTransport transport,
          })> pool() async {
        final own = await _FakeRelayServer.start();
        final other = await _FakeRelayServer.start();
        addTearDown(own.stop);
        addTearDown(other.stop);
        final client = WebSocketNostrRelayClient(
          relayUrls: const [],
          mediaRelayUrls: [own.url, other.url],
          mediaPrimaryUrl: own.url,
          publishAckTimeout: ackTimeout,
        );
        addTearDown(client.dispose);
        client.start();
        await allUp(client, 2);
        return (
          own: own,
          other: other,
          transport: NostrTransport(signer: signer, relay: client),
        );
      }

      Future<PublishReceipt> chunk(NostrTransport t, String to) => t.sendFrame(
            recipientNpubHex: to * 32,
            frameBytes: frame,
            lane: RelayLane.media,
          );

      test('while it takes events, nothing else is uploaded', () async {
        final p = await pool();
        for (final to in ['ab', 'cd', 'ef']) {
          expect((await chunk(p.transport, to)).accepted, 1);
        }
        expect(p.own.received, hasLength(3));
        expect(p.other.received, isEmpty);
      });

      test('a refusal sends the chunk on at once and skips ours for a while',
          () async {
        final p = await pool();
        p.own.okAnswer = false;
        expect((await chunk(p.transport, 'ab')).accepted, 1);
        expect(p.other.received, hasLength(1), reason: 'the same chunk');
        await chunk(p.transport, 'cd');
        expect(p.own.received, hasLength(1),
            reason: 'one refusal, then left out — not one per chunk');
        expect(p.other.received, hasLength(2));
      });

      test('silence costs one ack deadline, not one per chunk', () async {
        final p = await pool();
        p.own.okAnswer = null;
        expect((await chunk(p.transport, 'ab')).accepted, 1);
        final watch = Stopwatch()..start();
        expect((await chunk(p.transport, 'cd')).accepted, 1);
        expect(watch.elapsed, lessThan(ackTimeout));
        expect(p.own.received, hasLength(1));
      });

      test('a conversation event is not affected', () async {
        final own = await _FakeRelayServer.start();
        final talk = await _FakeRelayServer.start();
        addTearDown(own.stop);
        addTearDown(talk.stop);
        final client = WebSocketNostrRelayClient(
          relayUrls: [talk.url],
          conversationRelayUrls: [talk.url],
          mediaRelayUrls: [own.url],
          mediaPrimaryUrl: own.url,
          publishAckTimeout: ackTimeout,
        );
        addTearDown(client.dispose);
        client.start();
        await allUp(client, 2);
        await NostrTransport(signer: signer, relay: client)
            .sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame);
        expect(talk.received, hasLength(1));
        expect(own.received, isEmpty);
      });
    });

    test('both ways relays word it count as a rate limit', () {
      expect(
        WebSocketNostrRelayClient.isRateLimit(
          'rate-limited: you are noting too much',
        ),
        isTrue,
      );
      expect(WebSocketNostrRelayClient.isRateLimit('rate limited'), isTrue);
      expect(
        WebSocketNostrRelayClient.isRateLimit('blocked: not on the whitelist'),
        isFalse,
      );
    });
  });

  group('slow link', () {
    // EDGE: the relay is alive, a round trip is long. The pool used to give an
    // `OK` 2 s and a probe 2 s, so a socket answering at 2.4 s was taken for
    // dead and reopened — a fresh TLS handshake over the same crawling link.
    // Here 300 ms plays the 2 s floor and 1200 ms plays the 2.4 s answer.
    const floor = Duration(milliseconds: 300);
    const lateAnswer = Duration(milliseconds: 1200);

    Future<({_FakeRelayServer relay, WebSocketNostrRelayClient client})>
        slowPool() async {
      final relay = await _FakeRelayServer.start();
      addTearDown(relay.stop);
      // probeTimeout is left at the 2 s default: the probe's answer lands at
      // 1200 ms, so a silent publish finds the socket alive.
      final client = WebSocketNostrRelayClient(
        relayUrls: [relay.url],
        publishAckTimeout: floor,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(() => client.isConnected, reason: 'connect');
      relay.answerDelay = lateAnswer;
      return (relay: relay, client: client);
    }

    Future<PublishReceipt> send(WebSocketNostrRelayClient client, String to) =>
        NostrTransport(signer: signer, relay: client)
            .sendFrame(recipientNpubHex: to * 32, frameBytes: frame);

    test(
        'a relay that answers late is measured, and the next publish waits '
        'for it', () async {
      final p = await slowPool();
      final first = await send(p.client, 'ab');
      expect(first.silent, 1, reason: 'nothing came back inside 300 ms');
      // Its OK arrived at 1200 ms — after the deadline, while the probe was
      // still waiting — and that late answer is the sample: the next publish
      // waits about four times it instead of giving up at the floor again.
      final watch = Stopwatch()..start();
      final second = await send(p.client, 'cd');
      expect(second.isAccepted, isTrue);
      expect(watch.elapsed, greaterThanOrEqualTo(lateAnswer));
      expect(p.relay.connections, 1);
    });

    // Two publishes out before either late answer is back: a text and its
    // receipt, say. Both run out of time, and two silences in a row is the
    // link, not one relay — slow. The late OKs then become the samples.
    Future<List<PublishReceipt>> twoSilencesThenOne(
      WebSocketNostrRelayClient client,
    ) async {
      final quiet = await Future.wait([send(client, 'ab'), send(client, 'cd')]);
      expect(quiet.map((r) => r.silent), [1, 1]);
      expect(client.isSlow, isTrue);
      return [...quiet, await send(client, 'ef')];
    }

    test('two silent publishes make the link slow, and the next still lands',
        () async {
      final p = await slowPool();
      final watch = Stopwatch()..start();
      final receipts = await twoSilencesThenOne(p.client);
      expect(receipts.last.isAccepted, isTrue);
      expect(watch.elapsed, greaterThanOrEqualTo(lateAnswer * 2));
    });

    test('a slow relay is not torn down and reopened', () async {
      final p = await slowPool();
      await twoSilencesThenOne(p.client);
      expect(p.relay.connections, 1);
    });

    test('on a fast link the floor still holds', () async {
      final relay = await _FakeRelayServer.start();
      addTearDown(relay.stop);
      final meter = _RecordingMeter();
      addTearDown(meter.dispose);
      const twoSeconds = Duration(seconds: 2);
      final client = WebSocketNostrRelayClient(
        relayUrls: [relay.url],
        publishAckTimeout: twoSeconds,
        linkQuality: meter,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(() => client.isConnected, reason: 'connect');
      final receipt = await send(client, 'ab');
      expect(receipt.isAccepted, isTrue);
      expect(client.isSlow, isFalse);
      expect(relay.connections, 1);
      // The fast OK was measured, and still nothing waits less than before.
      expect(meter.acks, hasLength(1));
      expect(meter.ackTimeout(floor: twoSeconds), twoSeconds);
      expect(meter.probeTimeout(floor: twoSeconds), twoSeconds);
    });

    test('one publish nobody answered is one silence, however many relays',
        () async {
      // Three quiet conversation relays used to be three silences, and the
      // meter calls two in a row slow — so one unanswered text did it alone.
      final a = await _FakeRelayServer.start();
      final b = await _FakeRelayServer.start();
      addTearDown(a.stop);
      addTearDown(b.stop);
      a.okAnswer = null;
      b.okAnswer = null;
      final client = WebSocketNostrRelayClient(
        relayUrls: [a.url, b.url],
        publishAckTimeout: floor,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(
        () =>
            client.states.values
                .where((s) => s == RelayState.connected)
                .length ==
            2,
        reason: 'both relays connected',
      );

      expect((await send(client, 'ab')).silent, 2);
      expect(client.isSlow, isFalse, reason: 'one publish, one silence');
      expect((await send(client, 'cd')).silent, 2);
      expect(client.isSlow, isTrue, reason: 'two publishes in a row');
      expect(a.connections + b.connections, 2, reason: 'both answered probes');
    });

    test('a media chunk waits as bulk, a text does not', () async {
      final conv = await _FakeRelayServer.start();
      final media = await _FakeRelayServer.start();
      addTearDown(conv.stop);
      addTearDown(media.stop);
      final meter = _RecordingMeter();
      addTearDown(meter.dispose);
      final client = WebSocketNostrRelayClient(
        relayUrls: const [],
        conversationRelayUrls: [conv.url],
        mediaRelayUrls: [media.url],
        linkQuality: meter,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(
        () =>
            client.states.values
                .where((s) => s == RelayState.connected)
                .length ==
            2,
        reason: 'both relays connected',
      );
      final transport = NostrTransport(signer: signer, relay: client);
      await transport.sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame);
      await transport.sendFrame(
        recipientNpubHex: 'cd' * 32,
        frameBytes: frame,
        lane: RelayLane.media,
      );
      expect(meter.ackWaits, [false, true]);
    });

    test('an accepted media chunk writes no line of its own; a text still does',
        () async {
      // A 1 MB file at 16 KiB is ~64 chunks; a line each evicted the one
      // `[NET]` transition line from the 200-line buffer.
      DebugLog.install();
      final conv = await _FakeRelayServer.start();
      final media = await _FakeRelayServer.start();
      addTearDown(conv.stop);
      addTearDown(media.stop);
      final client = WebSocketNostrRelayClient(
        relayUrls: const [],
        conversationRelayUrls: [conv.url],
        mediaRelayUrls: [media.url],
      );
      addTearDown(client.dispose);
      client.start();
      await _until(
        () =>
            client.states.values
                .where((s) => s == RelayState.connected)
                .length ==
            2,
        reason: 'both relays connected',
      );
      final transport = NostrTransport(signer: signer, relay: client);
      List<String> published() => [
            for (final e in DebugLog.instance.entries)
              if (e.line.contains('published ')) e.line,
          ];
      DebugLog.instance.clear();
      final chunk = await transport.sendFrame(
        recipientNpubHex: 'cd' * 32,
        frameBytes: frame,
        lane: RelayLane.media,
      );
      expect(chunk.isAccepted, isTrue);
      expect(published(), isEmpty);
      await transport.sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame);
      expect(published(), hasLength(1));
      // Not taken is still said, chunk or not.
      media.okAnswer = false;
      media.refusalMessage = 'blocked: too large';
      await transport.sendFrame(
        recipientNpubHex: 'cd' * 32,
        frameBytes: frame,
        lane: RelayLane.media,
      );
      expect(published(), hasLength(2));
    });

    group('our media relay answering late', () {
      // Our relay is written to alone first; past the deadline the rest of the
      // lane gets the same id. Its late OK must be timed from *its* write.
      /// What the meter recorded for our relay's answer.
      Future<Duration> chunkWithLateOwnRelay({
        required Duration floor,
        required Duration own,
        required Duration rest,
      }) async {
        final ownRelay = await _FakeRelayServer.start();
        final other = await _FakeRelayServer.start();
        addTearDown(ownRelay.stop);
        addTearDown(other.stop);
        final meter = _RecordingMeter();
        addTearDown(meter.dispose);
        final client = WebSocketNostrRelayClient(
          relayUrls: const [],
          mediaRelayUrls: [ownRelay.url, other.url],
          mediaPrimaryUrl: ownRelay.url,
          publishAckTimeout: floor,
          linkQuality: meter,
        );
        addTearDown(client.dispose);
        client.start();
        await _until(
          () =>
              client.states.values
                  .where((s) => s == RelayState.connected)
                  .length ==
              2,
          reason: 'both relays connected',
        );
        ownRelay.answerDelay = own;
        other.answerDelay = rest;
        await NostrTransport(signer: signer, relay: client).sendFrame(
          recipientNpubHex: 'ab' * 32,
          frameBytes: frame,
          lane: RelayLane.media,
        );
        await _until(
          () => meter.acks.any((a) => a.$1 == ownRelay.url),
          reason: 'our relay measured',
        );
        return meter.acks.singleWhere((a) => a.$1 == ownRelay.url).$2;
      }

      test('while the rest of the lane is still waiting', () async {
        // Ours times out at 500 ms, the rest is written then and waits until
        // 1000 ms; ours answers at 800 ms, inside the rest's wait. Timed from
        // the rest's write it was recorded as 300 ms.
        const own = Duration(milliseconds: 800);
        final sample = await chunkWithLateOwnRelay(
          floor: const Duration(milliseconds: 500),
          own: own,
          rest: const Duration(milliseconds: 1500),
        );
        expect(sample, greaterThanOrEqualTo(own));
        expect(sample, lessThan(own * 1.5));
      });

      test('after the rest of the lane has run out too', () async {
        // Ours times out at 300 ms, the rest at 600 ms and re-registers the
        // id; ours answers at 900 ms. Overwritten, its entry was gone and the
        // answer was never measured at all.
        const own = Duration(milliseconds: 900);
        final sample = await chunkWithLateOwnRelay(
          floor: const Duration(milliseconds: 300),
          own: own,
          rest: const Duration(milliseconds: 1200),
        );
        expect(sample, greaterThanOrEqualTo(own));
        expect(sample, lessThan(own * 1.5));
      });
    });
  });

  group('slow mode keeps three sockets', () {
    // On EDGE every open socket shares one thin uplink: its REQ, its probes,
    // its share of every publish. The pool keeps ours, one public conversation
    // relay for peers on older builds, and our media relay; the rest wait.
    late _FakeRelayServer anchor;
    late _FakeRelayServer pubA;
    late _FakeRelayServer pubB;
    late _FakeRelayServer geo;
    late DateTime now;
    late _RecordingMeter meter;
    late WebSocketNostrRelayClient client;

    const fast = Duration(milliseconds: 100);

    Set<String> openUrls(WebSocketNostrRelayClient c) => {
          for (final e in c.states.entries)
            if (e.value == RelayState.connected) e.key,
        };

    setUp(() async {
      anchor = await _FakeRelayServer.start();
      pubA = await _FakeRelayServer.start();
      pubB = await _FakeRelayServer.start();
      geo = await _FakeRelayServer.start();
      addTearDown(anchor.stop);
      addTearDown(pubA.stop);
      addTearDown(pubB.stop);
      addTearDown(geo.stop);
      now = DateTime.utc(2026, 10, 20, 12);
      meter = _RecordingMeter(clock: () => now);
      addTearDown(meter.dispose);
    });

    /// [connected] is how many sockets to wait for: all of them by default.
    Future<void> startPool({
      int? sinceSeconds,
      List<String> media = const [],
      String? mediaPrimary,
      Duration? publishAckTimeout,
      int? connected,
    }) async {
      client = WebSocketNostrRelayClient(
        relayUrls: const [],
        conversationRelayUrls: [anchor.url, pubA.url, pubB.url],
        mediaRelayUrls: media,
        mediaPrimaryUrl: mediaPrimary,
        locationRelayUrls: [geo.url],
        anchorUrl: anchor.url,
        linkQuality: meter,
        sinceSeconds: sinceSeconds,
        publishAckTimeout: publishAckTimeout,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(
        () => openUrls(client).length == (connected ?? 4 + media.length),
        reason: 'relays connected',
      );
    }

    /// pubA has answered fastest; then two publishes nobody answered.
    void goSlow() {
      meter.recordAck(pubA.url, fast);
      meter.recordAck(pubB.url, const Duration(milliseconds: 900));
      meter.recordSilence(pubA.url);
      meter.recordSilence(pubB.url);
      expect(client.isSlow, isTrue);
    }

    /// Past the 30 s dwell, four fast answers in a row.
    void goFast() {
      now = now.add(const Duration(seconds: 31));
      for (var i = 0; i < 4; i++) {
        meter.recordAck(anchor.url, fast);
      }
      expect(client.isSlow, isFalse);
    }

    test('slow mode keeps one public conversation relay beside ours', () async {
      await startPool();
      goSlow();
      await _until(
        () => geo.activeConnections == 0 && pubB.activeConnections == 0,
        reason: 'the rest let go',
      );
      expect(openUrls(client), {anchor.url, pubA.url});
      // Let go on purpose: idle, not a failure.
      expect(client.states[geo.url], RelayState.idle);
      expect(client.states[pubB.url], RelayState.idle);
    });

    test(
        'the kept public relay is one the push service watches, even when '
        'another is faster', () async {
      // The doorbell only rings for events on the relays the push service
      // watches (nos.lol and relay.primal.net). Kept by speed alone, a slow
      // phone could hold nostr.mom and ours — and its texts and call invites
      // would stop waking a sleeping phone.
      final mom = await _FakeRelayServer.start();
      addTearDown(mom.stop);
      client = WebSocketNostrRelayClient(
        relayUrls: const [],
        conversationRelayUrls: [anchor.url, pubA.url, pubB.url, mom.url],
        locationRelayUrls: [geo.url],
        anchorUrl: anchor.url,
        pushWatchedUrls: [pubA.url, pubB.url],
        linkQuality: meter,
      );
      addTearDown(client.dispose);
      client.start();
      await _until(() => openUrls(client).length == 5, reason: 'all up');
      // nostr.mom answers fastest by far.
      meter.recordAck(mom.url, const Duration(milliseconds: 50));
      meter.recordAck(pubA.url, const Duration(milliseconds: 900));
      meter.recordAck(pubB.url, const Duration(milliseconds: 700));
      meter.recordSilence(pubA.url);
      meter.recordSilence(pubB.url);
      expect(client.isSlow, isTrue);
      await _until(
        () => geo.activeConnections == 0 && openUrls(client).length == 2,
        reason: 'the rest let go',
      );
      final kept = openUrls(client);
      expect(kept, contains(anchor.url));
      expect(kept.intersection({pubA.url, pubB.url}), hasLength(1));
      expect(kept, isNot(contains(mom.url)));
    });

    test('without our relay slow mode keeps the two fastest public ones',
        () async {
      await startPool();
      final anchorUrl = anchor.url; // unreadable once the server is stopped
      // Stopping the server leaves upgraded sockets alone; drop them too.
      await anchor.stop();
      await anchor.dropSockets();
      await _until(
        () => client.states[anchorUrl] == RelayState.failed,
        reason: 'our relay down',
      );
      goSlow();
      await _until(() => geo.activeConnections == 0, reason: 'geo let go');
      expect(openUrls(client), {pubA.url, pubB.url});
    });

    test('slow mode entered while our relay is still connecting keeps it',
        () async {
      // A cold start over EDGE: every socket handshakes at once, two of them
      // take past 5 s and make the link slow, and ours is still connecting. It is the relay every peer listens on, so it stays.
      anchor.holdUpgrades();
      await startPool(connected: 3);
      expect(client.states[anchor.url], RelayState.connecting);
      goSlow();
      await _until(
        () => geo.activeConnections == 0 && pubB.activeConnections == 0,
        reason: 'the rest let go',
      );
      expect(client.states[anchor.url], RelayState.connecting);
      anchor.releaseUpgrades();
      await _until(
        () => client.states[anchor.url] == RelayState.connected,
        reason: 'ours connected',
      );
      expect(openUrls(client), {anchor.url, pubA.url});
      expect(anchor.connections, 1);
    });

    test(
        'our relay failing while slow opens a second public one, and its '
        'return lets that one go again', () async {
      await startPool();
      goSlow();
      await _until(() => pubB.activeConnections == 0, reason: 'pubB let go');
      // Ours drops us; the server stays up, so it comes back on its backoff.
      await anchor.dropSockets();
      await _until(
        () => pubB.activeConnections == 1,
        reason: 'a second public relay while ours is down',
      );
      expect(client.states[anchor.url], isNot(RelayState.connected));
      await _until(
        () =>
            client.states[anchor.url] == RelayState.connected &&
            pubB.activeConnections == 0,
        reason: 'ours back, the extra one let go',
      );
      expect(openUrls(client), {anchor.url, pubA.url});
      expect(anchor.connections, 2, reason: 'reconnected on its own, once');
    });

    test('slow, fast and slow again keeps the same three sockets', () async {
      await startPool();
      goSlow();
      await _until(
        () => geo.activeConnections == 0 && pubB.activeConnections == 0,
        reason: 'the rest let go',
      );
      goFast();
      await _until(
        () => openUrls(client).length == 4,
        reason: 'every relay back',
      );
      goSlow();
      await _until(
        () => geo.activeConnections == 0 && pubB.activeConnections == 0,
        reason: 'the rest let go again',
      );
      expect(openUrls(client), {anchor.url, pubA.url});
      // The kept two were never reopened, and nothing was opened twice.
      expect(anchor.connections, 1);
      expect(pubA.connections, 1);
      expect(anchor.activeConnections, 1);
      expect(pubA.activeConnections, 1);
      expect(geo.connections, 2);
      expect(pubB.connections, 2);
    });

    test(
        'a publish left waiting on a socket we let go settles at once, '
        'and is no silence', () async {
      // A long deadline, so waiting it out cannot pass for settling.
      await startPool(publishAckTimeout: const Duration(seconds: 4));
      geo.okAnswer = null;
      final watch = Stopwatch()..start();
      final beacon = NostrTransport(signer: signer, relay: client).sendFrame(
        recipientNpubHex: 'ab' * 32,
        frameBytes: frame,
        lane: RelayLane.location,
      );
      await _until(() => geo.received.isNotEmpty, reason: 'beacon written');
      goSlow();
      final receipt = await beacon;
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(receipt.accepted, 0);
      // Only the two goSlow() fed in: closing geo ourselves is not the link.
      expect(meter.silences, hasLength(2));
    });

    test('a wake in slow mode does not reopen what was let go', () async {
      await startPool();
      // geo dropped us just before: its reconnect timer is already running.
      await geo.dropSockets();
      await _until(
        () => client.states[geo.url] == RelayState.failed,
        reason: 'geo down, retry scheduled',
      );
      goSlow();
      await _until(() => pubB.activeConnections == 0, reason: 'pubB let go');
      client.wake();
      client.start();
      // Past the first reconnect backoff (2 s), so the timer has had its turn.
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      expect(geo.activeConnections, 0);
      expect(geo.connections, 1);
      expect(pubB.connections, 1);
      expect(openUrls(client), {anchor.url, pubA.url});
    });

    test('leaving slow mode opens every relay again', () async {
      const stored = 1770000000;
      await startPool(sinceSeconds: stored);
      NostrTransport(signer: signer, relay: client)
          .inboundFrames()
          .listen((_) {});
      await _until(() => geo.reqs.length == 1, reason: 'geo subscribed');
      goSlow();
      await _until(() => geo.activeConnections == 0, reason: 'geo let go');
      goFast();
      await _until(
        () => geo.activeConnections == 1 && openUrls(client).length == 4,
        reason: 'every relay back',
      );
      // And it asks from where it left off, not for everything.
      await _until(() => geo.reqs.length == 2, reason: 'geo subscribed again');
      final req = jsonDecode(geo.reqs.last) as List<dynamic>;
      expect(
        (req[2] as Map).cast<String, dynamic>()['since'],
        stored - 600,
      );
    });

    test('slow mode keeps our media relay and lets the public media ones go',
        () async {
      final ourMedia = await _FakeRelayServer.start();
      final pubMedia = await _FakeRelayServer.start();
      addTearDown(ourMedia.stop);
      addTearDown(pubMedia.stop);
      await startPool(
        media: [ourMedia.url, pubMedia.url],
        mediaPrimary: ourMedia.url,
      );
      goSlow();
      await _until(
        () => pubMedia.activeConnections == 0 && geo.activeConnections == 0,
        reason: 'public media and geo let go',
      );
      expect(openUrls(client), {anchor.url, pubA.url, ourMedia.url});
    });
  });

  test('publishes a signed frame event the relay receives', () async {
    final relay = await _FakeRelayServer.start();
    addTearDown(relay.stop);

    final client = WebSocketNostrRelayClient(relayUrls: [relay.url]);
    addTearDown(client.dispose);
    client.start();
    await _until(() => client.isConnected, reason: 'connect');

    final transport = NostrTransport(signer: signer, relay: client);
    await transport.sendFrame(
      recipientNpubHex: 'ab' * 32,
      frameBytes: frame,
    );

    await _until(() => relay.received.isNotEmpty, reason: 'EVENT at relay');
    final ev = relay.received.single;
    expect(ev['kind'], kCubechatFrameKind);
    // Not the account's key: a relay is not told who is writing.
    expect(ev['pubkey'], isNot(signer.npubHex));
    expect((ev['tags'] as List).first, [kRecipientTag, 'ab' * 32]);
    // The relay only ever sees the opaque, already-encrypted cubechat frame.
    expect(
      NostrFrameCodec.decodeContent(ev['content'] as String),
      equals(frame),
    );
  });

  test('subscribes for our own mail and yields the frame bytes back', () async {
    final relay = await _FakeRelayServer.start();
    addTearDown(relay.stop);
    relay.willDeliver(
      await signedFrameEvent(frame, recipientNpubHex: signer.npubHex),
    );

    final client = WebSocketNostrRelayClient(relayUrls: [relay.url]);
    addTearDown(client.dispose);
    final transport = NostrTransport(signer: signer, relay: client);
    final frames = <Uint8List>[];
    transport.inboundFrames().listen(frames.add);
    client.start();

    await _until(() => frames.isNotEmpty, reason: 'inbound frame');
    expect(frames.single, equals(frame));

    // The REQ must filter on our kind + our pubkey, or a shared relay would
    // firehose unrelated traffic at us.
    final req = jsonDecode(relay.reqs.single) as List<dynamic>;
    final filter = (req[2] as Map).cast<String, dynamic>();
    expect(filter['kinds'], [kCubechatFrameKind]);
    expect(filter['#p'], [signer.npubHex]);
  });

  test('the same event from two relays surfaces once', () async {
    final a = await _FakeRelayServer.start();
    final b = await _FakeRelayServer.start();
    addTearDown(a.stop);
    addTearDown(b.stop);
    final event =
        await signedFrameEvent(frame, recipientNpubHex: signer.npubHex);
    a.willDeliver(event);
    b.willDeliver(event);

    final client = WebSocketNostrRelayClient(relayUrls: [a.url, b.url]);
    addTearDown(client.dispose);
    final transport = NostrTransport(signer: signer, relay: client);
    final frames = <Uint8List>[];
    transport.inboundFrames().listen(frames.add);
    client.start();

    await _until(() => frames.isNotEmpty, reason: 'inbound frame');
    // Give the second relay's copy time to arrive and be dropped.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(frames, hasLength(1));
  });

  test(
      'overlapping copies verify once and a forged first copy cannot hide mail',
      () async {
    final relay = await _FakeRelayServer.start();
    addTearDown(relay.stop);
    final event =
        await signedFrameEvent(frame, recipientNpubHex: signer.npubHex);
    relay.willDeliver(event.copyWith(sig: 'ff' * 64));
    relay.willDeliver(event);
    relay.willDeliver(event);
    var calls = 0;
    var active = 0;
    var peak = 0;
    final client = WebSocketNostrRelayClient(
      relayUrls: [relay.url],
      verifyInbound: (candidate) async {
        calls++;
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        final valid = await NostrRelayProtocol.verifyInboundEvent(candidate);
        active--;
        return valid;
      },
    );
    addTearDown(client.dispose);
    final received = <NostrEvent>[];
    final sub = client
        .subscribe(recipientPubkeyHex: signer.npubHex)
        .listen(received.add);
    addTearDown(sub.cancel);
    client.start();
    await _until(() => received.isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(received, hasLength(1));
    expect(received.single.sig, event.sig);
    expect(calls, 2, reason: 'one forged candidate and one valid candidate');
    expect(peak, 1, reason: 'a backlog must not spawn concurrent workers');
  });

  test('drops an event whose signature does not verify', () async {
    final relay = await _FakeRelayServer.start();
    addTearDown(relay.stop);
    final good =
        await signedFrameEvent(frame, recipientNpubHex: signer.npubHex);
    // A public relay is untrusted: it can hand back an event that claims our
    // peer's pubkey but was never signed by them.
    relay.willDeliver(good.copyWith(sig: 'ff' * 64));

    final client = WebSocketNostrRelayClient(relayUrls: [relay.url]);
    addTearDown(client.dispose);
    final transport = NostrTransport(signer: signer, relay: client);
    final frames = <Uint8List>[];
    transport.inboundFrames().listen(frames.add);
    client.start();

    await _until(() => relay.reqs.isNotEmpty, reason: 'REQ sent');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(frames, isEmpty);
  });

  // Without a persisted watermark, every launch asked each relay for its whole
  // stored backlog — which is how testers ended up with their entire
  // internet-delivered history re-delivered (and re-shown) on each restart.
  group('subscription watermark', () {
    /// The `since` on the single REQ [relay] has received, or null if absent.
    int? sinceOf(_FakeRelayServer relay) {
      final req = jsonDecode(relay.reqs.single) as List<dynamic>;
      return ((req[2] as Map).cast<String, dynamic>())['since'] as int?;
    }

    test('a seeded watermark resumes the REQ instead of re-asking for all',
        () async {
      final relay = await _FakeRelayServer.start();
      addTearDown(relay.stop);

      const stored = 1770000000; // whatever the last launch persisted
      final client = WebSocketNostrRelayClient(
        relayUrls: [relay.url],
        sinceSeconds: stored,
      );
      addTearDown(client.dispose);
      final transport = NostrTransport(signer: signer, relay: client);
      transport.inboundFrames().listen((_) {});
      client.start();

      await _until(() => relay.reqs.isNotEmpty, reason: 'REQ sent');
      // Slack below the watermark: relays index on the sender's clock, so a
      // sender running slightly behind us must not fall into the gap.
      expect(sinceOf(relay), stored - 600);
    });

    test('first run asks for everything the relay holds', () async {
      final relay = await _FakeRelayServer.start();
      addTearDown(relay.stop);

      final client = WebSocketNostrRelayClient(relayUrls: [relay.url]);
      addTearDown(client.dispose);
      final transport = NostrTransport(signer: signer, relay: client);
      transport.inboundFrames().listen((_) {});
      client.start();

      await _until(() => relay.reqs.isNotEmpty, reason: 'REQ sent');
      expect(sinceOf(relay), isNull);
    });

    test('an accepted event reports the new watermark for persisting',
        () async {
      final relay = await _FakeRelayServer.start();
      addTearDown(relay.stop);
      final createdAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      relay.willDeliver(
        await signedFrameEvent(
          frame,
          recipientNpubHex: signer.npubHex,
          createdAt: createdAt,
        ),
      );

      final marks = <int>[];
      final client = WebSocketNostrRelayClient(
        relayUrls: [relay.url],
        onWatermark: marks.add,
      );
      addTearDown(client.dispose);
      final transport = NostrTransport(signer: signer, relay: client);
      final frames = <Uint8List>[];
      transport.inboundFrames().listen(frames.add);
      client.start();

      await _until(() => frames.isNotEmpty, reason: 'inbound frame');
      expect(marks, [createdAt]);
    });

    test('a future-dated event cannot push the watermark past real mail',
        () async {
      final relay = await _FakeRelayServer.start();
      addTearDown(relay.stop);
      // Validly signed, but stamped a year out: a signature says who wrote an
      // event, not when. Honouring it as `since` would blind the subscription.
      relay.willDeliver(
        await signedFrameEvent(
          frame,
          recipientNpubHex: signer.npubHex,
          createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 31536000,
        ),
      );

      final marks = <int>[];
      final client = WebSocketNostrRelayClient(
        relayUrls: [relay.url],
        onWatermark: marks.add,
      );
      addTearDown(client.dispose);
      final transport = NostrTransport(signer: signer, relay: client);
      final frames = <Uint8List>[];
      transport.inboundFrames().listen(frames.add);
      client.start();

      // The frame is still delivered (the replay window upstream judges its
      // age) — only the watermark refuses to move.
      await _until(() => frames.isNotEmpty, reason: 'inbound frame');
      expect(marks, isEmpty);
    });
  });

  test('publish throws when no relay is connected', () async {
    final client = WebSocketNostrRelayClient(relayUrls: const []);
    addTearDown(client.dispose);
    client.start();

    final transport = NostrTransport(signer: signer, relay: client);
    // MessagingService relies on this throwing: it's what makes an undeliverable
    // message fall through to store-and-forward instead of being lost.
    await expectLater(
      transport.sendFrame(recipientNpubHex: 'ab' * 32, frameBytes: frame),
      throwsA(isA<StateError>()),
    );
  });

  group('a relay that never answers', () {
    // Nothing is listening here, so the connect fails the way a phone with no
    // network does: asynchronously, after WebSocketChannel.connect has already
    // handed back a channel.
    const deadUrl = 'ws://localhost:9';

    test('is never reported as connected', () async {
      final client = WebSocketNostrRelayClient(relayUrls: const [deadUrl]);
      addTearDown(client.dispose);
      client.start();

      await _until(
        () => client.states[deadUrl] == RelayState.failed,
        reason: 'the failure to surface',
      );
      expect(
        client.isConnected,
        isFalse,
        reason: 'claiming connected before the socket is up let publish pick a '
            'dead relay, and reset the backoff on every attempt',
      );
    });

    test('backs off instead of retrying forever at the same interval',
        () async {
      final client = WebSocketNostrRelayClient(relayUrls: const [deadUrl]);
      addTearDown(client.dispose);

      var attempts = 0;
      final sub = client.stateChanges.listen((states) {
        if (states[deadUrl] == RelayState.connecting) attempts++;
      });
      addTearDown(sub.cancel);

      client.start();
      // First retry is 2s, so within three seconds a working backoff allows the
      // initial attempt plus at most one retry. The bug reset the backoff on
      // every attempt, which pinned it at 2s forever — over a long run that is
      // a phone holding its radio awake for a network that is not there.
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(attempts, lessThanOrEqualTo(2));
    });
  });

  group('handshakes that never finish', () {
    // EDGE as a 1215 phone met it: TCP goes through, the upgrade never comes
    // back inside the connect timeout — nine sockets sharing a few KB/s. Only
    // finished handshakes used to be measured, so the pool never called the
    // link slow and a queued text was never offered again.
    Future<ServerSocket> silentServer() async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final held = <Socket>[];
      server.listen(held.add); // accepted, never answered
      addTearDown(() async {
        for (final s in held) {
          s.destroy();
        }
        await server.close();
      });
      return server;
    }

    test('two of them make the link slow', () async {
      final a = await silentServer();
      final b = await silentServer();
      final urls = ['ws://127.0.0.1:${a.port}', 'ws://127.0.0.1:${b.port}'];
      final client = WebSocketNostrRelayClient(
        relayUrls: const [],
        conversationRelayUrls: urls,
        connectTimeout: const Duration(milliseconds: 300),
      );
      addTearDown(client.dispose);
      client.start();
      await _until(() => client.isSlow, reason: 'slow mode');
      expect(client.isConnected, isFalse);
    });

    test('refused connects are no network, not a slow one', () async {
      final client = WebSocketNostrRelayClient(
        relayUrls: const [],
        conversationRelayUrls: const ['ws://localhost:9', 'ws://localhost:7'],
        connectTimeout: const Duration(milliseconds: 300),
      );
      addTearDown(client.dispose);
      client.start();
      await _until(
        () => client.states.values.every((s) => s == RelayState.failed),
        reason: 'both refused',
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(client.isSlow, isFalse);
    });
  });

  test('publish ignores a socket that has not finished connecting', () async {
    final relay = await _FakeRelayServer.start();
    addTearDown(relay.stop);

    final client = WebSocketNostrRelayClient(relayUrls: [relay.url]);
    addTearDown(client.dispose);
    client.start();

    // Synchronously after start() the channel object exists but the upgrade has
    // not happened. Publishing here used to write into it and report success.
    expect(client.isConnected, isFalse);

    await _until(() => client.isConnected, reason: 'connect');
    expect(client.states[relay.url], RelayState.connected);
  });
}
