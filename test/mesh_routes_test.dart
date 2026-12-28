import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cubechat/core/ble/ble_peripheral.dart';
import 'package:cubechat/core/crypto/identity_keys.dart';
import 'package:cubechat/core/models/channel.dart';
import 'package:cubechat/core/transport/ble_gatt_client.dart';
import 'package:cubechat/core/transport/channel_admin.dart';
import 'package:cubechat/core/transport/chat_session.dart';
import 'package:cubechat/core/transport/envelope.dart';
import 'package:cubechat/core/transport/frame.dart';
import 'package:cubechat/core/transport/frame_fragment.dart';
import 'package:cubechat/core/transport/inner_payload.dart';
import 'package:cubechat/core/transport/mesh_routes.dart';
import 'package:cubechat/core/transport/nostr/nostr_event.dart';
import 'package:cubechat/core/transport/nostr/nostr_frame_codec.dart';
import 'package:cubechat/core/transport/nostr/nostr_signer.dart';
import 'package:cubechat/core/transport/nostr/nostr_transport.dart';
import 'package:cubechat/core/transport/nostr/websocket_relay_client.dart';
import 'package:cubechat/core/transport/peer_id.dart';
import 'package:cubechat/core/transport/ports/peer_extras.dart';
import 'package:cubechat/features/channels/data/channel_controller.dart';
import 'package:cubechat/features/channels/data/channel_roster_controller.dart';
import 'package:cubechat/features/chat/data/messages_controller.dart';
import 'package:cubechat/features/chat/models/message.dart';
import 'package:cubechat/features/chats/data/read_markers_controller.dart';
import 'package:cubechat/features/peers/data/known_peers_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'support/inbound_harness.dart';

/// What left on one link, as whole envelopes. Handshakes and announcements,
/// which come and go on their own, are left out.
class _Outbound {
  final _joiner = FrameFragmentReassembler();
  final sent = <TransportEnvelope>[];

  /// The pieces of a photo, a voice note or a file: nothing else these tests
  /// send is over two kilobytes.
  List<TransportEnvelope> get chunks =>
      [for (final e in sent) if (e.body.length > 2048) e];

  void take(Uint8List bytes) {
    final frame = Frame.decode(bytes);
    final whole = frame.type == FrameType.fragment
        ? _joiner.ingest('out', frame.payload)
        : bytes;
    if (whole == null) return;
    final joined = Frame.decode(whole);
    if (joined.type == FrameType.transport) {
      sent.add(TransportEnvelope.decode(joined.payload));
    }
  }
}

/// The phones that dialled this one: one notify reaches them all.
class _Peripheral extends _Outbound implements BlePeripheral {
  @override
  Stream<PeripheralEvent> events() => const Stream.empty();

  @override
  Future<void> stop() async {}

  @override
  Future<bool> notifyInbound(Uint8List bytes) async {
    take(bytes);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A phone this one dialled itself: a link of its own.
class _Link extends _Outbound implements BleGattClient {
  _Link(this.peerId);

  @override
  final String peerId;

  /// Connected as far as anybody knows, and nothing gets through.
  bool dead = false;

  @override
  bool get isReady => true;

  @override
  bool get isConnected => true;

  @override
  int get negotiatedMtu => 185;

  @override
  Future<void> writeOutbound(Uint8List bytes) async {
    if (dead) throw StateError('link lost');
    take(bytes);
  }

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A relay pool that is up and takes everything. No socket is opened.
class _Pool extends WebSocketNostrRelayClient {
  _Pool() : super(relayUrls: const ['ws://localhost:1']);

  final published = <NostrEvent>[];

  @override
  bool get isConnected => true;

  @override
  Future<PublishReceipt> publish(
    NostrEvent event, {
    RelayLane lane = RelayLane.conversation,
  }) async {
    published.add(event);
    return const PublishReceipt(sentTo: 1, accepted: 1, rejected: 0);
  }

  /// The room frames among them.
  List<TransportEnvelope> get roomFrames {
    final out = <TransportEnvelope>[];
    for (final event in published) {
      final frame = Frame.decode(NostrFrameCodec.decodeContent(event.content)!);
      if (frame.type != FrameType.transport) continue;
      final env = TransportEnvelope.decode(frame.payload);
      if (env.isBroadcast) out.add(env);
    }
    return out;
  }
}

/// `sendFile` keeps its own copy in the app's documents.
class _Paths extends PathProviderPlatform with MockPlatformInterfaceMixin {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

Uint8List _hash(int b) => Uint8List(8)..fillRange(0, 8, b);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MeshRoutes', () {
    final noon = DateTime(2026, 12, 26, 12);

    test('the newest frame from somebody names the road back', () {
      final routes = MeshRoutes(now: () => noon)
        ..learn(_hash(1), 'a', sentAt: noon)
        ..learn(_hash(1), 'b', sentAt: noon);
      expect(routes.towards(_hash(1)), 'b');
      expect(routes.towards(_hash(2)), isNull);
      routes.forget(_hash(1));
      expect(routes.towards(_hash(1)), isNull);
    });

    test('an old road is not believed', () {
      var now = noon;
      final routes = MeshRoutes(now: () => now)
        ..learn(_hash(1), 'a', sentAt: noon);
      now = now.add(const Duration(minutes: 5));
      expect(routes.towards(_hash(1)), 'a');
      now = now.add(const Duration(seconds: 1));
      expect(routes.towards(_hash(1)), isNull);
      expect(routes.size, 0);
    });

    test('a road is as old as the frame, not as its arrival', () {
      var now = noon;
      final routes = MeshRoutes(now: () => now)
        ..learn(
          _hash(1),
          'a',
          sentAt: noon.subtract(const Duration(minutes: 6)),
        );
      expect(routes.size, 0, reason: 'carried around for too long');

      routes.learn(
        _hash(1),
        'a',
        sentAt: noon.subtract(const Duration(minutes: 4)),
      );
      expect(routes.towards(_hash(1)), 'a');
      now = now.add(const Duration(minutes: 1, seconds: 1));
      expect(routes.towards(_hash(1)), isNull);
    });

    test('late mail does not undo what a newer frame has said', () {
      final routes = MeshRoutes(now: () => noon)
        ..learn(_hash(1), 'here', sentAt: noon)
        ..learn(
          _hash(1),
          'carrier',
          sentAt: noon.subtract(const Duration(minutes: 3)),
        );
      expect(routes.towards(_hash(1)), 'here');
    });

    test('a sender whose clock runs ahead gains no extra time', () {
      var now = noon;
      final routes = MeshRoutes(now: () => now)
        ..learn(
          _hash(1),
          'a',
          sentAt: noon.add(const Duration(minutes: 4)),
        );
      now = now.add(const Duration(minutes: 5, seconds: 1));
      expect(routes.towards(_hash(1)), isNull);
    });

    test('ids that have rotated away cannot grow it without end', () {
      final routes = MeshRoutes(capacity: 3, now: () => noon);
      for (var i = 1; i <= 10; i++) {
        routes.learn(_hash(i), 'a', sentAt: noon);
      }
      expect(routes.size, 3);
      expect(routes.towards(_hash(1)), isNull);
      expect(routes.towards(_hash(10)), 'a');
    });

    test('a frame that names nobody teaches nothing', () {
      final routes = MeshRoutes(now: () => noon)
        ..learn(Uint8List(8), 'a', sentAt: noon);
      expect(routes.size, 0);
    });
  });

  group('on the mesh', () {
    late Directory tempDir;
    late InboundHarness h;

    /// The phones that dialled us, `far` among them.
    late _Peripheral radio;

    /// The one phone we dialled. What [InboundHarness.direct] hands in arrives
    /// from here, so this is the road a message from the contact teaches.
    late _Link near;

    const nearId = InboundHarness.linkId;
    const far = 'link-b';
    final alice = _hash(0xa1);
    final bob = _hash(0xb0);

    setUp(() async {
      tempDir = await initTestHive('cubechat_routes_');
      PathProviderPlatform.instance = _Paths(tempDir.path);
      radio = _Peripheral();
      near = _Link(nearId);
      h = await InboundHarness.start(
        overrides: [
          blePeripheralProvider.overrideWithValue(radio),
          connectedCentralsProvider.overrideWithValue({far}),
        ],
      );
      h.service.debugUseLink(near);
    });

    tearDown(() async {
      await h.dispose();
      await closeTestHive(tempDir);
    });

    /// Until [done], or five seconds: the fragments of a large frame and the
    /// pause before a broadcast run on the real clock.
    Future<void> until(bool Function() done) async {
      final clock = Stopwatch()..start();
      while (!done() && clock.elapsed < const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    void forgetSent() {
      radio.sent.clear();
      near.sent.clear();
    }

    /// Hand in a frame that is not for us, and wait for it to be passed on.
    Future<void> hear(
      String link, {
      required Uint8List from,
      required Uint8List to,
      int size = 200,
      int ttl = 7,
      int cipher = 0x01,
    }) async {
      final env = TransportEnvelope(
        originPubkeyHash: from,
        destPubkeyHash: to,
        msgId: TransportEnvelope.newMsgId(initialTtl: ttl),
        ttl: ttl,
        body: Uint8List(size)..[0] = cipher,
      );
      await h.service.debugReceiveFrame(
        link,
        Frame(type: FrameType.transport, payload: env.encode()).encode(),
      );
      await until(() => radio.sent.isNotEmpty);
    }

    /// What the contact's phone is called on the air this hour.
    Future<Uint8List> contactId() =>
        PeerId.derive(h.peer.pub, PeerId.epochAt(DateTime.now()));

    /// The contact writes to us over [nearId], [ago] before now.
    ///
    /// A road is filed under the sender's id, which changes on the hour, so
    /// the last seconds of one are waited out.
    Future<void> contactWrites({Duration ago = Duration.zero}) async {
      final now = DateTime.now().toUtc();
      final left = 3600 - now.minute * 60 - now.second;
      if (left < 10) await Future<void>.delayed(Duration(seconds: left + 1));
      await h.direct(
        InnerPayloadType.text,
        textBody('я тут'),
        mintedAt: DateTime.now().subtract(ago),
      );
      forgetSent();
    }

    /// One chunk's worth of a file.
    Future<void> sendFile() async {
      final file = File('${tempDir.path}/notes.bin');
      await file.writeAsBytes(Uint8List(3000));
      await h.service.sendFile(
        h.peer.pubHex,
        file: file,
        fileName: 'notes.bin',
      );
    }

    // What a phone in the middle holds is ciphertext. A photo, a file and, for
    // a contact with no prekey, any chunk at all look the same, and a text of a
    // thousand Cyrillic letters is as large as one.
    for (final (name, cipher) in [
      ('sealed', 0x01),
      ('forward-secret', 0x02),
      ('media', 0x04),
    ]) {
      test('a large $name frame is passed on everywhere, road or no road',
          () async {
        await contactWrites();
        final contact = await contactId();

        await hear(far, from: alice, to: contact, size: 3000, cipher: cipher);
        expect(near.sent, hasLength(1));
        expect(radio.sent, hasLength(1), reason: 'not only down the road');
        expect(radio.sent.single.ttl, 6);

        forgetSent();
        await hear(nearId, from: alice, to: contact, size: 3000, cipher: cipher);
        expect(radio.sent, hasLength(1), reason: 'the road leads back');
        expect(near.sent, isEmpty, reason: 'it came from there');
      });
    }

    test('a file goes down the road its receiver last wrote from', () async {
      await contactWrites();
      await sendFile();
      expect(near.chunks, hasLength(1));
      expect(radio.chunks, isEmpty);
      expect(radio.sent, isNotEmpty, reason: 'the manifest still floods');
    });

    test('a file is flooded when nobody has said where they are', () async {
      await sendFile();
      expect(near.chunks, hasLength(1));
      expect(radio.chunks, hasLength(1));
    });

    test('a file is flooded when the road turns out to be closed', () async {
      await contactWrites();
      near.dead = true;
      await sendFile();
      expect(radio.chunks, hasLength(1));
    });

    test('a photo and a voice note go everywhere, road or no road', () async {
      await contactWrites();
      await h.service.sendImage(
        h.peer.pubHex,
        bytes: Uint8List(3000),
        mime: 'image/jpeg',
      );
      expect(near.chunks, hasLength(1));
      expect(radio.chunks, hasLength(1));

      forgetSent();
      await h.service.sendAudio(
        h.peer.pubHex,
        bytes: Uint8List(3000),
        mime: 'audio/mp4',
        durationMs: 1000,
      );
      expect(near.chunks, hasLength(1));
      expect(radio.chunks, hasLength(1));
    });

    test('a message somebody carried for a while teaches no road', () async {
      await contactWrites(ago: const Duration(minutes: 6));
      await sendFile();
      expect(near.chunks, hasLength(1));
      expect(radio.chunks, hasLength(1));
    });

    test('an envelope that only claims to be from somebody teaches no road',
        () async {
      await contactWrites();
      await hear(far, from: await contactId(), to: bob);
      forgetSent();
      await sendFile();
      expect(near.chunks, hasLength(1));
      expect(radio.chunks, isEmpty);
    });

    test('a text keeps its unlimited budget', () async {
      await hear(far, from: alice, to: bob, ttl: TransportEnvelope.textTtl);
      expect(radio.sent, hasLength(1));
      expect(radio.sent.single.ttl, TransportEnvelope.textTtl - 1);
    });

    test('a text is passed on once, however often it comes round', () async {
      final env = TransportEnvelope(
        originPubkeyHash: alice,
        destPubkeyHash: bob,
        msgId:
            TransportEnvelope.newMsgId(initialTtl: TransportEnvelope.textTtl),
        ttl: TransportEnvelope.textTtl,
        body: Uint8List(200)..[0] = 1,
      );
      for (var lap = 0; lap < 5; lap++) {
        await h.service.debugReceiveFrame(
          lap.isEven ? nearId : far,
          Frame(
            type: FrameType.transport,
            payload: env.withTtl(env.ttl - lap * 3).encode(),
          ).encode(),
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(radio.sent, hasLength(1));
    });

    /// Everything that left had [ttl], in the envelope and in the stamp the
    /// receiver counts hops from.
    void expectBudget(int ttl, {required int frames}) {
      expect(radio.sent, hasLength(frames));
      for (final env in radio.sent) {
        expect(env.ttl, ttl);
        expect(env.initialTtl, ttl);
      }
    }

    test('what we write goes out unlimited, what we signal does not',
        () async {
      await h.service.sendText(h.peer.pubHex, 'hello');
      await h.service.sendReaction(
        h.peer.pubHex,
        '00' * 16,
        '👍',
        add: true,
      );
      await until(() => radio.sent.length >= 2);
      expectBudget(TransportEnvelope.textTtl, frames: 2);

      forgetSent();
      await h.service.requestMediaAgain(h.peer.pubHex, '11' * 16);
      expectBudget(TransportEnvelope.defaultTtl, frames: 1);
    });

    test('clearing a chat and crediting a forward go as far as the texts',
        () async {
      await h.service.sendConversationClear(h.peer.pubHex);
      await h.service.announceForwardedFrom(
        canonicalId: h.peer.pubHex,
        wireIdHex: '00' * 16,
        name: 'Оля',
      );
      expectBudget(TransportEnvelope.textTtl, frames: 2);
    });

    Future<Channel> joined() =>
        h.container.read(channelControllerProvider.notifier).join('#двір');

    test('closing a room goes as far as its posts', () async {
      final room = await joined();
      final roster =
          h.container.read(channelRosterControllerProvider.notifier);
      // The first settled seat is the owner's, and only the owner may close.
      await roster.setAdmin(room.name, await roster.selfMemberId(), true);
      await h.service.sendChannelDeleteForEveryone(room.name);
      expectBudget(TransportEnvelope.textTtl, frames: 1);
    });

    test('the rules of a room go as far as its posts', () async {
      final room = await joined();
      await h.service.sendChannelModeration(
        room.name,
        memberId: h.peer.authorId,
        action: ChannelModerationAction.mute,
        until: DateTime.now().add(const Duration(hours: 1)),
      );
      await h.service.announceChannelSeat(room.name);
      await h.service
          .sendChannelAdminChange(room.name, h.peer.authorId, true);
      expectBudget(TransportEnvelope.textTtl, frames: 3);

      forgetSent();
      // Says who the administrator is first, then the rule.
      await h.service.sendChannelAdminOnly(room.name, true);
      expectBudget(TransportEnvelope.textTtl, frames: 2);
    });

    test('a read receipt goes far to one person, not to a whole room',
        () async {
      final markers =
          h.container.read(readMarkersControllerProvider.notifier);

      await h.direct(InnerPayloadType.text, textBody('бачиш?'));
      await markers.markRead(h.peer.pubHex);
      forgetSent();
      await h.service.sendReadReceipts(h.peer.pubHex);
      expectBudget(TransportEnvelope.textTtl, frames: 1);

      final room = await joined();
      await h.room(room, InnerPayloadType.text, textBody('всім привіт'));
      await markers.markRead(room.name);
      forgetSent();
      await h.service.sendReadReceipts(room.name);
      expectBudget(TransportEnvelope.defaultTtl, frames: 1);
    });

    test('a post handed to a neighbour who came late has the ordinary budget',
        () async {
      final room = await joined();
      await h.service.sendChannelText(room.name, 'всім привіт');
      final post = radio.sent.single;
      expect(post.ttl, TransportEnvelope.textTtl);

      // Somebody who holds our key already opens a session with one frame.
      forgetSent();
      final late = await TestPhone.make();
      final session = await ChatSession.initiateIk(
        peerId: 'us',
        peerLabel: 'us',
        identity: IdentityKeys(
          publicKey: late.pub,
          privateKey: Uint8List.fromList(
            await late.keyPair.extractPrivateKeyBytes(),
          ),
          signPublicKey: late.signPub,
          signPrivateKey: Uint8List.fromList(late.signKeyPair.bytes),
        ),
        remoteStatic: h.myPub,
      );
      await h.service.debugReceiveFrame(
        nearId,
        (await session.nextHandshakeFrame())!.encode(),
      );
      await until(() => near.sent.any((e) => e.isBroadcast));

      final handed = near.sent.singleWhere((e) => e.isBroadcast);
      expect(handed.msgId, post.msgId, reason: 'the same post, not a new one');
      expect(handed.ttl, TransportEnvelope.defaultTtl);
    });

    group('a room on the internet', () {
      late _Pool pool;

      setUp(() async {
        // A contact to publish to, besides the one who posts.
        final other = await TestPhone.make();
        h.container.read(knownPeersControllerProvider.notifier).upsert(
              pubkeyHex: other.pubHex,
              displayName: 'Bob',
              signPublicKey: other.signPub,
              nostrPubkey: Uint8List.fromList(List<int>.filled(32, 0xcd)),
            );
        // The first send brings the service up, and with the fallback switched
        // off in settings that takes out a pool handed in any earlier.
        await h.service.sendText(h.peer.pubHex, 'перший');
        await Future<void>.delayed(const Duration(milliseconds: 200));
        pool = _Pool();
        addTearDown(pool.dispose);
        final signer = await Secp256k1NostrSigner.deriveFromSeed(
          Uint8List.fromList(List<int>.generate(32, (i) => i + 7)),
        );
        h.service.debugUseRelay(
          pool,
          NostrTransport(signer: signer, relay: pool),
        );
        forgetSent();
      });

      test('our own post is unlimited on the mesh and not on the relays',
          () async {
        final room = await joined();
        await h.service.sendChannelText(room.name, 'всім привіт');
        expect(radio.sent.single.ttl, TransportEnvelope.textTtl);
        expect(pool.roomFrames, hasLength(1));
        expect(pool.roomFrames.single.ttl, TransportEnvelope.defaultTtl);
        expect(pool.roomFrames.single.msgId, radio.sent.single.msgId);
      });

      test('so is one we carry on for somebody else', () async {
        final room = await joined();
        await h.room(
          room,
          InnerPayloadType.text,
          textBody('всім привіт'),
          ttl: TransportEnvelope.textTtl,
        );
        await until(
          () => radio.sent.isNotEmpty && pool.roomFrames.isNotEmpty,
        );
        expect(radio.sent.single.ttl, TransportEnvelope.textTtl - 1);
        expect(pool.roomFrames.single.ttl, TransportEnvelope.defaultTtl);
      });

      test('a post nearly out of hops is not given more', () async {
        final room = await joined();
        await h.room(
          room,
          InnerPayloadType.text,
          textBody('всім привіт'),
          ttl: 3,
        );
        await until(() => pool.roomFrames.isNotEmpty);
        expect(pool.roomFrames.single.ttl, 2);
      });
    });

    test('a text whose budget a relay cut is filed without a made-up hop count',
        () async {
      // The harness always delivers with ttl 7: what is left once an older
      // build has relayed it.
      await h.direct(
        InnerPayloadType.text,
        Uint8List.fromList(utf8.encode('from afar')),
        msgId:
            TransportEnvelope.newMsgId(initialTtl: TransportEnvelope.textTtl),
      );
      final filed =
          h.container.read(messagesControllerProvider)[h.peer.pubHex]!.single;
      expect(filed.text, 'from afar');
      expect(filed.route, MessageRoute.mesh);
      expect(filed.routeHops, isNull);
    });
  });
}
