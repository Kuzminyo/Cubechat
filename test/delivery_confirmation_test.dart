import 'dart:io';
import 'dart:typed_data';

import 'package:cubechat/core/crypto/identity_keys.dart';
import 'package:cubechat/core/crypto/sealed_box.dart';
import 'package:cubechat/core/crypto/signed_payload.dart';
import 'package:cubechat/core/transport/ble_gatt_client.dart';
import 'package:cubechat/core/transport/chat_session.dart';
import 'package:cubechat/core/transport/chat_session_manager.dart';
import 'package:cubechat/core/transport/delivery_confirmations.dart';
import 'package:cubechat/core/transport/envelope.dart';
import 'package:cubechat/core/transport/frame.dart';
import 'package:cubechat/core/transport/inner_payload.dart';
import 'package:cubechat/core/transport/nostr/nostr_event.dart';
import 'package:cubechat/core/transport/nostr/nostr_frame_codec.dart';
import 'package:cubechat/core/transport/nostr/nostr_signer.dart';
import 'package:cubechat/core/transport/nostr/nostr_transport.dart';
import 'package:cubechat/core/transport/nostr/websocket_relay_client.dart';
import 'package:cubechat/core/transport/ports/moderation.dart';
import 'package:cubechat/core/transport/shared_location.dart';
import 'package:cubechat/features/chat/data/messages_controller.dart';
import 'package:cubechat/features/chat/models/message.dart';
import 'package:cubechat/features/peers/data/known_peers_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/inbound_harness.dart';

/// A Bluetooth link this phone dialled. Keeps the envelopes that went out on
/// it; the frames here are all small enough to need no fragments.
class _Link implements BleGattClient {
  _Link(this.peerId);

  @override
  final String peerId;

  final sent = <TransportEnvelope>[];

  @override
  bool get isReady => true;

  @override
  bool get isConnected => true;

  @override
  int get negotiatedMtu => 517;

  @override
  Future<void> writeOutbound(Uint8List bytes) async {
    final frame = Frame.decode(bytes);
    if (frame.type != FrameType.transport) return;
    final env = TransportEnvelope.decode(frame.payload);
    if (!env.isBroadcast) sent.add(env);
  }

  Iterable<String> get ids =>
      sent.map((e) => TransportEnvelope.hashHex(e.msgId));

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A relay pool that is up and takes everything. No socket is opened.
class _Pool extends WebSocketNostrRelayClient {
  _Pool() : super(relayUrls: const ['ws://localhost:1']);

  final published = <NostrEvent>[];

  /// Until this is set, nothing is accepted.
  bool up = true;

  @override
  bool get isConnected => up;

  @override
  Future<PublishReceipt> publish(
    NostrEvent event, {
    RelayLane lane = RelayLane.conversation,
  }) async {
    if (!up) return const PublishReceipt(sentTo: 0, accepted: 0, rejected: 0);
    published.add(event);
    return const PublishReceipt(sentTo: 1, accepted: 1, rejected: 0);
  }

  /// The private frames among them, and whether each rang the doorbell.
  Map<String, bool> get rang => {
        for (final event in published)
          if (Frame.decode(NostrFrameCodec.decodeContent(event.content)!)
              case final frame when frame.type == FrameType.transport)
            TransportEnvelope.hashHex(
              TransportEnvelope.decode(frame.payload).msgId,
            ): event.tags.any((t) => t.isNotEmpty && t.first == kWakeTag),
      };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late InboundHarness h;

  /// How far ahead of the wall clock the confirmations think it is.
  late Duration later;

  /// A phone nearby that is not the one being written to.
  late _Link stranger;

  setUp(() async {
    tempDir = await initTestHive('cubechat_confirm_');
    later = Duration.zero;
    h = await InboundHarness.start(
      overrides: [
        deliveryConfirmationsProvider.overrideWith(
          (ref) => DeliveryConfirmations(now: () => DateTime.now().add(later)),
        ),
      ],
    );
    stranger = _Link(InboundHarness.linkId);
    h.service.debugUseLink(stranger);
    // Long enough for an answer handed in at once to win.
    h.service.debugConfirmWait = const Duration(milliseconds: 600);
  });

  tearDown(() async {
    await h.dispose();
    await closeTestHive(tempDir);
  });

  MessagesController messages() =>
      h.container.read(messagesControllerProvider.notifier);
  DeliveryConfirmations confirmations() =>
      h.container.read(deliveryConfirmationsProvider);

  Message ours(Message sent) => h.container
      .read(messagesControllerProvider)[h.peer.pubHex]!
      .firstWhere((m) => m.id == sent.id);

  /// The contact's phone answers for [wireIds].
  Future<void> answer(
    List<String> wireIds, {
    ReceiptStatus status = ReceiptStatus.delivered,
    DateTime? mintedAt,
    bool viaRelay = false,
    TestPhone? from,
  }) =>
      h.direct(
        InnerPayloadType.receipt,
        ReadReceipt(
          status: status,
          msgIds: [for (final id in wireIds) _bytes(id)],
        ).encode(),
        mintedAt: mintedAt,
        viaRelay: viaRelay,
        from: from,
      );

  /// A contact on a build that answers, and no road to them: what they last
  /// said is too old to lead anywhere.
  Future<void> contactAnswers() async {
    await answer(
      ['ee' * 16],
      mintedAt: DateTime.now().subtract(const Duration(minutes: 6)),
    );
    stranger.sent.clear();
  }

  Future<_Pool> internet({bool up = true}) async {
    // What the first send starts in the background ends with the fallback off
    // in settings, which takes out a pool handed in any earlier.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final pool = _Pool()..up = up;
    addTearDown(pool.dispose);
    final signer = await Secp256k1NostrSigner.deriveFromSeed(
      Uint8List.fromList(List<int>.generate(32, (i) => i + 7)),
    );
    h.service.debugUseRelay(pool, NostrTransport(signer: signer, relay: pool));
    h.container.read(knownPeersControllerProvider.notifier).upsert(
          pubkeyHex: h.peer.pubHex,
          displayName: 'Alice',
          signPublicKey: h.peer.signPub,
          nostrPubkey: Uint8List.fromList(List<int>.filled(32, 0xcd)),
        );
    return pool;
  }

  /// What the contact's phone would read out of [envelopes].
  Future<List<ReadReceipt>> receiptsIn(List<TransportEnvelope> envelopes) async {
    final out = <ReadReceipt>[];
    for (final env in envelopes) {
      final plain = await SealedBox.open(
        Uint8List.sublistView(env.body, 1),
        recipientKeyPair: await h.peer.keyPair.extract(),
        recipientPubkey: h.peer.pub,
      );
      final signed = await SignedPayload.verify(
        wire: plain,
        context: SignedPayload.contextBytes(
          originPubkeyHash: env.originPubkeyHash,
          destPubkeyHash: env.destPubkeyHash,
          msgId: env.msgId,
        ),
      );
      final inner = unpackInnerPayload(signed.inner);
      if (inner.type == InnerPayloadType.receipt) {
        out.add(ReadReceipt.decode(inner.body));
      }
    }
    return out;
  }

  Future<Set<String>> confirmedByUs() async => {
        for (final r in await receiptsIn(stranger.sent))
          if (r.status == ReceiptStatus.delivered)
            for (final id in r.msgIds) TransportEnvelope.hashHex(id),
      };

  group('what we wrote', () {
    test('is only sent while a stranger\'s phone is all that took it', () async {
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      expect(stranger.ids, contains(msg.wireId));
      expect(ours(msg).status, MessageStatus.sent);
      expect(ours(msg).route, MessageRoute.mesh);
    });

    test('is delivered when the contact\'s phone says so', () async {
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      await answer([msg.wireId!]);
      expect(ours(msg).status, MessageStatus.delivered);
      expect(confirmations().waitingCount, 0);
    });

    test('an answer that waited on a relay for hours still counts', () async {
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      await answer(
        [msg.wireId!],
        mintedAt: DateTime.now().subtract(const Duration(hours: 5)),
        viaRelay: true,
      );
      expect(ours(msg).status, MessageStatus.delivered);
    });

    test('nobody else can say it arrived', () async {
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      final other = await TestPhone.make();
      h.container.read(knownPeersControllerProvider.notifier).upsert(
            pubkeyHex: other.pubHex,
            displayName: 'Bob',
            signPublicKey: other.signPub,
          );
      await answer([msg.wireId!], from: other);
      expect(ours(msg).status, MessageStatus.sent);
      expect(confirmations().waitingCount, 1);
    });

    test('read stays read when the arrival is reported late', () async {
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      await answer([msg.wireId!], status: ReceiptStatus.read);
      expect(ours(msg).status, MessageStatus.read);
      await answer([msg.wireId!]);
      expect(ours(msg).status, MessageStatus.read);
      messages().updateStatus(h.peer.pubHex, msg.id, MessageStatus.sent);
      expect(ours(msg).status, MessageStatus.read);
    });

    test('survives a restart as what it was', () {
      final msg = Message(
        id: 'm1',
        chatId: h.peer.pubHex,
        text: 'x',
        sentAt: DateTime(2026, 12, 30),
        isMine: true,
      );
      Message reopened(Message m) => MessagesController.decodeForTest(
            MessagesController.encodeForTest(m),
          );
      for (final status in MessageStatus.values) {
        expect(reopened(msg.copyWith(status: status)).status, status);
      }
    });

    test('an old "delivered" is shown as what it meant', () {
      final row = MessagesController.encodeForTest(
        Message(
          id: 'm1',
          chatId: h.peer.pubHex,
          text: 'x',
          sentAt: DateTime(2026, 12, 1),
          isMine: true,
        ),
      )..remove('confirmed');
      expect(row['status'], 'delivered');
      expect(
        MessagesController.decodeForTest(row).status,
        MessageStatus.sent,
      );
      // Theirs has nothing to confirm.
      expect(
        MessagesController.decodeForTest({...row, 'isMine': false}).status,
        MessageStatus.delivered,
      );
    });
  });

  group('trying again', () {
    /// A publish waits up to 1.5 s for a socket that is about to open.
    const gaveUp = Duration(milliseconds: 1900);

    test('the internet is asked too when only a stranger is near', () async {
      await h.service.sendText(h.peer.pubHex, 'перший');
      final pool = await internet();
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      await drainEventQueue();
      expect(stranger.ids, contains(msg.wireId));
      expect(pool.rang, {msg.wireId: true});
      expect(ours(msg).status, MessageStatus.sent);
      expect(ours(msg).route, MessageRoute.internet);
    });

    test('a contact heard through the mesh is given time to answer', () async {
      await h.service.sendText(h.peer.pubHex, 'перший');
      final pool = await internet();
      await answer(['ee' * 16]);
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      await drainEventQueue();
      expect(pool.rang, isNot(contains(msg.wireId)));
      // No answer, so it goes there after all.
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(pool.rang[msg.wireId], isTrue);
    });

    test('and is not rung for a message they have answered for', () async {
      await h.service.sendText(h.peer.pubHex, 'перший');
      final pool = await internet();
      await answer(['ee' * 16]);
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      await answer([msg.wireId!]);
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(pool.rang, isNot(contains(msg.wireId)));
    });

    test('a relay that comes up later takes what nobody confirmed', () async {
      await h.service.sendText(h.peer.pubHex, 'перший');
      final pool = await internet(up: false);
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      await Future<void>.delayed(gaveUp);
      expect(pool.published, isEmpty);
      pool.up = true;
      await h.service.debugOfferUnconfirmedToRelay();
      expect(pool.rang.keys, contains(msg.wireId));
      expect(pool.rang[msg.wireId], isFalse, reason: 'this build never answers');
      final count = pool.published.length;
      await h.service.debugOfferUnconfirmedToRelay();
      expect(pool.published, hasLength(count), reason: 'once is enough');
    });

    test('a deleted message is not sent again', () async {
      await h.service.sendText(h.peer.pubHex, 'перший');
      final pool = await internet(up: false);
      final msg = await h.service.sendText(h.peer.pubHex, 'не те');
      await Future<void>.delayed(gaveUp);
      messages().deleteLocal(h.peer.pubHex, msg.id);
      pool.up = true;
      await h.service.debugOfferUnconfirmedToRelay();
      expect(pool.rang, isNot(contains(msg.wireId)));
      expect(confirmations()[msg.wireId!], isNull);
    });

    test('once more on the mesh, then again after an hour', () async {
      await contactAnswers();
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      int times() => stranger.ids.where((id) => id == msg.wireId).length;
      expect(times(), 1);
      await h.service.debugRetryUnconfirmed();
      expect(times(), 1, reason: 'it has barely left');

      final held = confirmations()[msg.wireId!]!;
      final first = held.frame;
      held.mintedAt = DateTime.now().subtract(const Duration(seconds: 30));
      await h.service.debugRetryUnconfirmed();
      expect(times(), 2);
      await h.service.debugRetryUnconfirmed();
      expect(times(), 2, reason: 'the early try is one');

      held.mintedAt = DateTime.now().subtract(const Duration(minutes: 62));
      await h.service.debugRetryUnconfirmed();
      expect(times(), 3);
      expect(
        confirmations()[msg.wireId!]!.frame,
        isNot(first),
        reason: 'signed again: a receiver judges it by the age of that',
      );
      expect(ours(msg).status, MessageStatus.sent);
      expect(
        h.container.read(messagesControllerProvider)[h.peer.pubHex],
        hasLength(1),
        reason: 'the same message, not another bubble',
      );
    });

    test('a contact whose phone never answers is left alone', () async {
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      confirmations()[msg.wireId!]!.mintedAt =
          DateTime.now().subtract(const Duration(minutes: 62));
      await h.service.debugRetryUnconfirmed();
      expect(stranger.ids.where((id) => id == msg.wireId), hasLength(1));
    });

    test('the contact walking up gets it on their own link', () async {
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      final (session, link) = await _meet(h, h.peer, 'alice');
      await h.service.debugHandOverUnconfirmed(session);
      expect(link.ids, contains(msg.wireId));
      expect(ours(msg).route, MessageRoute.bluetooth);
      expect(ours(msg).status, MessageStatus.sent);
    });

    test('somebody else walking up carries it once', () async {
      await contactAnswers();
      final msg = await h.service.sendText(h.peer.pubHex, 'ти де?');
      final (session, link) = await _meet(h, await TestPhone.make(), 'carol');
      await h.service.debugHandOverUnconfirmed(session);
      await h.service.debugHandOverUnconfirmed(session);
      expect(link.ids.where((id) => id == msg.wireId), hasLength(1));
    });
  });

  group('what they wrote', () {
    test('is confirmed, whole batches in one frame', () async {
      final a = await h.direct(InnerPayloadType.text, textBody('раз'));
      final b = await h.direct(InnerPayloadType.text, textBody('два'));
      await h.service.debugSendConfirmations();
      final receipts = await receiptsIn(stranger.sent);
      expect(receipts, hasLength(1));
      expect(receipts.single.status, ReceiptStatus.delivered);
      expect(
        await confirmedByUs(),
        {TransportEnvelope.hashHex(a), TransportEnvelope.hashHex(b)},
      );
      stranger.sent.clear();
      await h.service.debugSendConfirmations();
      expect(stranger.sent, isEmpty, reason: 'said once');
    });

    test('is confirmed on its own, without anybody asking', () async {
      final id = await h.direct(InnerPayloadType.text, textBody('раз'));
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(await confirmedByUs(), {TransportEnvelope.hashHex(id)});
    });

    test('is confirmed again when they ask again', () async {
      final id = await h.direct(InnerPayloadType.text, textBody('раз'));
      await h.service.debugSendConfirmations();
      stranger.sent.clear();

      // Straight away it is another neighbour's copy of the same flood.
      await h.direct(InnerPayloadType.text, textBody('раз'), msgId: id);
      await h.service.debugSendConfirmations();
      expect(stranger.sent, isEmpty);

      // Later it is their phone, which never heard the answer. The copy is
      // dropped as a duplicate before it is opened, and answered all the same.
      later = const Duration(seconds: 30);
      await h.direct(InnerPayloadType.text, textBody('раз'), msgId: id);
      await h.service.debugSendConfirmations();
      expect(await confirmedByUs(), {TransportEnvelope.hashHex(id)});
      expect(
        h.container.read(messagesControllerProvider)[h.peer.pubHex],
        hasLength(1),
      );
    });

    test('a backlog from days ago, handed over again, is not', () async {
      final id = _bytes('ab' * 16);
      final old = DateTime.now().subtract(const Duration(days: 3));
      messages().append(
        h.peer.pubHex,
        Message(
          id: 'old',
          chatId: h.peer.pubHex,
          text: 'раз',
          sentAt: old,
          isMine: false,
          wireId: 'ab' * 16,
        ),
      );
      await h.direct(
        InnerPayloadType.text,
        textBody('раз'),
        msgId: id,
        mintedAt: old,
        viaRelay: true,
      );
      expect(confirmations().owesAnything, isFalse);
    });

    test('a map beacon is not', () async {
      final beacon = SharedLocation(
        latitude: 50.45,
        longitude: 30.52,
        expiresAt: DateTime.now().add(const Duration(minutes: 2)),
      ).encode();
      expect(SharedLocation.isBeaconText(beacon, DateTime.now()), isTrue);
      await h.direct(InnerPayloadType.text, textBody(beacon));
      expect(confirmations().owesAnything, isFalse);
    });

    test('a stranger still waiting for an answer learns nothing', () async {
      await h.container
          .read(messageRequestBookProvider)
          .markPending(h.peer.pubHex);
      await h.direct(InnerPayloadType.text, textBody('агов'));
      expect(confirmations().owesAnything, isFalse);
    });
  });

  group('the bookkeeping', () {
    late DateTime now;
    late DeliveryConfirmations book;

    setUp(() {
      now = DateTime(2026, 12, 30, 12);
      book = DeliveryConfirmations(now: () => now);
    });

    test('a copy is answered again after a while, and not for ever', () {
      book.owe('alice', 'aa');
      expect(book.takeOwed(), {
        'alice': {'aa'},
      });
      book.heardAgain('aa');
      expect(book.owesAnything, isFalse, reason: 'the same flood');
      var again = 0;
      for (var i = 0; i < 10; i++) {
        now = now.add(const Duration(minutes: 1));
        book.heardAgain('aa');
        again += book.takeOwed().length;
      }
      expect(again, DeliveryConfirmations.maxAnswers - 1);
      book.heardAgain('never seen');
      expect(book.owesAnything, isFalse);
    });

    test('what is waiting survives a restart, and not for ever', () {
      UnconfirmedText text(String id) => UnconfirmedText(
            canonicalId: 'alice',
            messageId: 'm$id',
            wireId: id,
            frame: Uint8List.fromList([1, 2, 3]),
            mintedAt: now,
            firstSentAt: now,
          );
      book
        ..watch(text('aa')..onRelay = true)
        ..arrived('alice', {'bb'}, delivered: true);
      final after = DeliveryConfirmations(now: () => now)
        ..watch(text('cc'))
        ..restore(
          waiting: [
            ...book.exportWaiting(),
            {'peer': 'half a row'},
          ],
          confirming: book.exportConfirming(),
        );
      expect([for (final t in after.waiting) t.wireId], ['aa', 'cc']);
      expect(after['aa']!.onRelay, isTrue);
      expect(after['aa']!.frame, [1, 2, 3]);
      expect(after.confirms('alice'), isTrue);

      now = now.add(DeliveryConfirmations.keepFor + const Duration(hours: 1));
      expect(after.waiting, isEmpty);
    });

    test('a read receipt settles a text without proving the phone answers',
        () {
      book
        ..watch(
          UnconfirmedText(
            canonicalId: 'alice',
            messageId: 'm',
            wireId: 'aa',
            frame: Uint8List(1),
            mintedAt: now,
            firstSentAt: now,
          ),
        )
        ..arrived('alice', {'aa'}, delivered: false);
      expect(book.waitingCount, 0);
      expect(book.confirms('alice'), isFalse);
    });
  });
}

Uint8List _bytes(String hex) => Uint8List.fromList([
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ]);

/// A Noise session with [phone] over a link of its own.
Future<(ChatSession, _Link)> _meet(
  InboundHarness h,
  TestPhone phone,
  String linkId,
) async {
  final pair = await phone.keyPair.extract();
  final theirs = await ChatSession.respondIk(
    peerId: 'us',
    peerLabel: 'us',
    identity: IdentityKeys(
      publicKey: phone.pub,
      privateKey: Uint8List.fromList(pair.bytes),
      signPublicKey: phone.signPub,
      signPrivateKey: Uint8List.fromList(phone.signKeyPair.bytes),
    ),
  );
  final session = await h.container
      .read(chatSessionManagerProvider.notifier)
      .startInitiatorIk(linkId, peerLabel: linkId, remoteStatic: phone.pub);
  final reply =
      await theirs.handleHandshakeFrame((await session.nextHandshakeFrame())!);
  await session.handleHandshakeFrame(reply!);
  expect(session.isEstablished, isTrue);
  final link = _Link(linkId);
  h.service.debugUseLink(link);
  return (session, link);
}
