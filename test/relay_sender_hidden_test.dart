import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cubechat/core/crypto/sealed_box.dart';
import 'package:cubechat/core/transport/delivery_confirmations.dart';
import 'package:cubechat/core/transport/frame.dart';
import 'package:cubechat/core/transport/inner_payload.dart';
import 'package:cubechat/core/transport/mtu_budget.dart';
import 'package:cubechat/core/transport/nostr/nostr_event.dart';
import 'package:cubechat/core/transport/nostr/nostr_frame_codec.dart';
import 'package:cubechat/core/transport/nostr/nostr_relay_protocol.dart';
import 'package:cubechat/core/transport/nostr/nostr_signer.dart';
import 'package:cubechat/core/transport/nostr/nostr_transport.dart';
import 'package:cubechat/core/transport/nostr/relay_wrap.dart';
import 'package:cubechat/core/transport/nostr/websocket_relay_client.dart';
import 'package:cubechat/core/transport/peer_id.dart';
import 'package:cubechat/features/chat/data/messages_controller.dart';
import 'package:cubechat/features/peers/data/known_peers_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/inbound_harness.dart';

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
}

/// What a relay can read about who sent what (`nostr/relay_wrap.dart`).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final seed = Uint8List.fromList(List<int>.generate(32, (i) => i + 7));
  final inbox = 'cd' * 32;

  group('an event', () {
    final frame = Uint8List.fromList(List<int>.generate(400, (i) => i & 0xff));

    Future<NostrEvent> build(Uint8List frame, {Uint8List? sealTo}) =>
        RelayWrap.event(
          frame: frame,
          sealTo: sealTo,
          kind: kCubechatFrameKind,
          createdAt: 1700000000,
          tags: [
            [kRecipientTag, inbox],
          ],
        );

    test('is signed by a key of its own, and passes the relay\'s check',
        () async {
      final account = await Secp256k1NostrSigner.deriveFromSeed(seed);
      final events = [for (var i = 0; i < 5; i++) await build(frame)];
      expect(events.map((e) => e.pubkey).toSet(), hasLength(5));
      expect(events.map((e) => e.pubkey), isNot(contains(account.npubHex)));
      for (final e in events) {
        expect(await NostrRelayProtocol.verifyInboundEvent(e), isTrue);
      }
    });

    test('sealed, opens for its recipient and for nobody else', () async {
      final to = await TestPhone.make();
      final other = await TestPhone.make();
      // Both sides of the size from which the work moves to an isolate.
      for (final size in [400, RelayWrap.offloadBytes * 2]) {
        final frame = Uint8List(size)..[size - 1] = 7;
        final event = await build(frame, sealTo: to.pub);
        expect(await NostrRelayProtocol.verifyInboundEvent(event), isTrue);
        expect(NostrFrameCodec.decodeContent(event.content), isNull);
        final sealed = NostrFrameCodec.decodeSealed(event.content)!;

        Future<Uint8List> openAs(TestPhone phone) async => RelayWrap.open(
              sealed,
              privateKey: Uint8List.fromList(
                await phone.keyPair.extractPrivateKeyBytes(),
              ),
              publicKey: phone.pub,
            );
        expect(await openAs(to), frame);
        await expectLater(
          openAs(other),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
      }
    });

    test('of the largest chunk still fits every relay of the media lane',
        () async {
      final to = await TestPhone.make();
      final event = await build(
        Uint8List(kRelayMediaChunkData + 512),
        sealTo: to.pub,
      );
      final message = jsonEncode(['EVENT', event.toJson()]);
      expect(message.length, lessThan(131072));
    });
  });

  test('a sealed frame reaches the inbox beside a plain one, in order',
      () async {
    final me = await TestPhone.make();
    final events = <NostrEvent>[
      for (final (i, sealTo) in [(1, null), (2, me.pub), (3, null)])
        await RelayWrap.event(
          frame: Uint8List.fromList([i]),
          sealTo: sealTo,
          kind: kCubechatFrameKind,
          createdAt: 1700000000 + i,
          tags: const [],
        ),
      // Noise anybody can publish to a known address.
      await RelayWrap.event(
        frame: Uint8List.fromList([4]),
        sealTo: (await TestPhone.make()).pub,
        kind: kCubechatFrameKind,
        createdAt: 1700000004,
        tags: const [],
      ),
      await RelayWrap.event(
        frame: Uint8List.fromList([5]),
        sealTo: me.pub,
        kind: kCubechatFrameKind,
        createdAt: 1700000005,
        tags: const [],
      ),
    ];
    final privateKey =
        Uint8List.fromList(await me.keyPair.extractPrivateKeyBytes());
    final transport = NostrTransport(
      signer: await Secp256k1NostrSigner.deriveFromSeed(seed),
      relay: _Replay(events),
      openSealed: (sealed) => RelayWrap.open(
        sealed,
        privateKey: privateKey,
        publicKey: me.pub,
      ),
    );
    final got = await transport.inboundFramesTimed().toList();
    expect(got.map((f) => f.bytes.single), [1, 2, 3, 5]);
    expect(
      got[1].sentAt,
      DateTime.fromMillisecondsSinceEpoch(1700000002 * 1000),
    );
  });

  group('the answer that allows it', () {
    final ids = [Uint8List(16)..[0] = 1, Uint8List(16)..[0] = 2];

    ReadReceipt round(ReceiptStatus status, bool? opensSealed) =>
        ReadReceipt.decode(
          ReadReceipt(status: status, msgIds: ids, opensSealed: opensSealed)
              .encode(),
        );

    test('says yes, no, or nothing', () {
      for (final said in [true, false, null]) {
        final back = round(ReceiptStatus.delivered, said);
        expect(back.opensSealed, said);
        expect(back.msgIds, hasLength(2));
      }
    });

    test('is not in a read receipt, which stays byte for byte what it was', () {
      expect(round(ReceiptStatus.read, true).opensSealed, isNull);
      expect(
        ReadReceipt(
          status: ReceiptStatus.read,
          msgIds: ids,
          opensSealed: true,
        ).encode(),
        hasLength(2 + 2 * 16),
      );
    });

    test('is undone by a no, not by silence, and survives a restart', () {
      final c = DeliveryConfirmations();
      void hear(bool? said) =>
          c.arrived('peer', const {}, delivered: true, opensSealed: said);
      expect(c.opensSealed('peer'), isFalse);
      hear(null);
      expect(c.opensSealed('peer'), isFalse);
      hear(true);
      hear(null);
      expect(c.opensSealed('peer'), isTrue);

      final after = DeliveryConfirmations()
        ..restore(
          waiting: const [],
          confirming: c.exportConfirming(),
          sealed: c.exportSealed(),
        );
      expect(after.opensSealed('peer'), isTrue);

      hear(false);
      expect(c.opensSealed('peer'), isFalse);
      after.clear();
      expect(after.opensSealed('peer'), isFalse);
    });
  });

  group('a text to a contact', () {
    late Directory tempDir;
    late InboundHarness h;
    late _Pool pool;

    setUp(() async {
      tempDir = await initTestHive('cubechat_hidden_');
      h = await InboundHarness.start();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      pool = _Pool();
      h.service.debugUseRelay(
        pool,
        NostrTransport(
          signer: await Secp256k1NostrSigner.deriveFromSeed(seed),
          relay: pool,
        ),
      );
      final prekey =
          await (await X25519().newKeyPair()).extractPublicKey();
      h.container.read(knownPeersControllerProvider.notifier).upsert(
            pubkeyHex: h.peer.pubHex,
            displayName: 'Alice',
            signPublicKey: h.peer.signPub,
            signedPrekeyPub: Uint8List.fromList(prekey.bytes),
            nostrPubkey: Uint8List.fromList(List<int>.filled(32, 0xcd)),
          );
    });

    tearDown(() async {
      pool.dispose();
      await h.dispose();
      await closeTestHive(tempDir);
    });

    /// Everything the relay holds, as hex, base64 undone.
    String seenByRelay() => [
          for (final e in pool.published) ...[
            e.pubkey,
            jsonEncode(e.tags),
            hexOf(base64.decode(e.content.substring(4))),
          ],
        ].join(' ');

    Future<List<String>> namesOfOurs() async => [
          (await Secp256k1NostrSigner.deriveFromSeed(seed)).npubHex,
          hexOf(h.myPub),
          for (final epoch in PeerId.activeEpochs(DateTime.now()))
            hexOf(await PeerId.derive(h.myPub, epoch)),
        ];

    Future<void> theyAnswer(String wireId, {required bool? opensSealed}) =>
        h.direct(
          InnerPayloadType.receipt,
          ReadReceipt(
            status: ReceiptStatus.delivered,
            msgIds: [
              Uint8List.fromList([
                for (var i = 0; i < 32; i += 2)
                  int.parse(wireId.substring(i, i + 2), radix: 16),
              ]),
            ],
            opensSealed: opensSealed,
          ).encode(),
        );

    test('names nobody once their phone has said it opens a sealed one',
        () async {
      final first = await h.service.sendText(h.peer.pubHex, 'перше');
      expect(pool.published, isNotEmpty);
      final before = seenByRelay();
      final [npub, identity, ...routing] = await namesOfOurs();
      // The account's key is gone from the outside at once, for everybody.
      expect(before, isNot(contains(npub)));
      // The frame inside still names us: they may be on an older build.
      expect(before, contains(identity));
      expect(routing.where(before.contains), isNotEmpty);

      await theyAnswer(first.wireId!, opensSealed: true);
      pool.published.clear();
      await h.service.sendText(h.peer.pubHex, 'друге');
      expect(pool.published, isNotEmpty);
      final after = seenByRelay();
      for (final name in [npub, identity, ...routing]) {
        expect(after, isNot(contains(name)));
      }

      // And their phone finds the ordinary frame inside.
      final event = pool.published.last;
      expect(event.tags.first, [kRecipientTag, inbox]);
      final opened = await SealedBox.open(
        NostrFrameCodec.decodeSealed(event.content)!,
        recipientKeyPair: await h.peer.keyPair.extract(),
        recipientPubkey: h.peer.pub,
      );
      expect(Frame.decode(opened).type, FrameType.transport);
    });

    test('goes as before when they link a computer that cannot', () async {
      final first = await h.service.sendText(h.peer.pubHex, 'перше');
      await theyAnswer(first.wireId!, opensSealed: true);
      await theyAnswer(first.wireId!, opensSealed: false);
      pool.published.clear();
      await h.service.sendText(h.peer.pubHex, 'друге');
      expect(
        NostrFrameCodec.decodeContent(pool.published.last.content),
        isNotNull,
      );
    });

    test('is sent again, unsealed, when they write and never got it', () async {
      final first = await h.service.sendText(h.peer.pubHex, 'перше');
      await theyAnswer(first.wireId!, opensSealed: true);
      final second = await h.service.sendText(h.peer.pubHex, 'друге');
      final confirmations = h.container.read(deliveryConfirmationsProvider);

      // Just sent: their text says nothing about it yet.
      await h.direct(InnerPayloadType.text, textBody('ти тут?'));
      pool.published.clear();
      await h.service.debugRetryUnconfirmed();
      expect(pool.published, isEmpty);
      expect(confirmations.opensSealed(h.peer.pubHex), isTrue);

      // Their account now lives on a phone with an older build.
      final lost = confirmations[second.wireId!]!;
      expect(lost.onRelay, isTrue);
      confirmations.watch(
        UnconfirmedText(
          canonicalId: lost.canonicalId,
          messageId: lost.messageId,
          wireId: lost.wireId,
          frame: lost.frame,
          mintedAt: lost.mintedAt,
          firstSentAt: lost.firstSentAt.subtract(const Duration(minutes: 5)),
          onRelay: true,
        ),
      );
      await h.service.debugRetryUnconfirmed();
      expect(pool.published, isEmpty, reason: 'silence alone means offline');
      await h.direct(InnerPayloadType.text, textBody('агов'));
      pool.published.clear();
      await h.service.debugRetryUnconfirmed();
      expect(confirmations.opensSealed(h.peer.pubHex), isFalse);
      expect(
        pool.published.map((e) => NostrFrameCodec.decodeContent(e.content)),
        contains(equals(lost.frame)),
      );
    });

    test('from a contact, sealed to us, is opened with our own key', () async {
      final frame = Uint8List.fromList([9, 8, 7]);
      expect(
        await h.service
            .debugOpenFromRelay(await SealedBox.seal(frame, h.myPub)),
        frame,
      );
    });

    test('we say so ourselves only when every device of ours can', () async {
      for (final said in [null, false, true]) {
        h.service.ownDevicesOpenSealed = said;
        pool.published.clear();
        await h.direct(InnerPayloadType.text, textBody('привіт $said'));
        await h.service.debugSendConfirmations();
        final receipts = <ReadReceipt>[
          for (final e in pool.published)
            if (await readReceipt(h, e) case final r?) r,
        ];
        expect(receipts.single.opensSealed, said);
      }
      expect(
        h.container.read(messagesControllerProvider)[h.peer.pubHex],
        hasLength(3),
      );
    });
  });
}

/// The receipt inside [event], as the contact's phone reads it.
Future<ReadReceipt?> readReceipt(InboundHarness h, NostrEvent event) async {
  final frame = Frame.decode(NostrFrameCodec.decodeContent(event.content)!);
  if (frame.type != FrameType.transport) return null;
  final inner = await h.openedByPeer(frame.payload);
  return inner?.type == InnerPayloadType.receipt
      ? ReadReceipt.decode(inner!.body)
      : null;
}

/// A relay that hands over [events] and hangs up.
class _Replay implements NostrRelayClient {
  _Replay(this.events);

  final List<NostrEvent> events;

  @override
  Future<PublishReceipt> publish(
    NostrEvent event, {
    RelayLane lane = RelayLane.conversation,
  }) async =>
      PublishReceipt.none;

  @override
  Stream<NostrEvent> subscribe({required String recipientPubkeyHex}) =>
      Stream.fromIterable(events);
}
