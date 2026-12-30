import 'dart:io';
import 'dart:typed_data';

import 'package:cubechat/core/crypto/channel_crypto.dart';
import 'package:cubechat/core/crypto/identity_service.dart';
import 'package:cubechat/core/models/channel.dart';
import 'package:cubechat/core/models/channel_member.dart';
import 'package:cubechat/core/transport/channel_admin.dart';
import 'package:cubechat/core/transport/frame.dart';
import 'package:cubechat/core/transport/inner_payload.dart';
import 'package:cubechat/core/transport/messaging_service.dart';
import 'package:cubechat/core/transport/nostr/nostr_event.dart';
import 'package:cubechat/core/transport/nostr/nostr_frame_codec.dart';
import 'package:cubechat/core/transport/nostr/nostr_signer.dart';
import 'package:cubechat/core/transport/nostr/nostr_transport.dart';
import 'package:cubechat/core/transport/nostr/websocket_relay_client.dart';
import 'package:cubechat/core/transport/room_key_change.dart';
import 'package:cubechat/features/channels/data/channel_controller.dart';
import 'package:cubechat/features/channels/data/channel_roster_controller.dart';
import 'package:cubechat/features/chat/data/messages_controller.dart';
import 'package:cubechat/features/chat/models/message.dart';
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

Uint8List _bytes(int n, int v) => Uint8List(n)..fillRange(0, n, v);

/// Removing somebody from a room changes its key (`room_key_change.dart`).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<RoomKeyChange> signedBy(
    TestPhone admin, {
    int epoch = 1,
    String name = '#ops',
    Uint8List? key,
    Uint8List? replaces,
    Set<String> removed = const {},
    Set<String> told = const {},
    DateTime? at,
  }) =>
      RoomKeyChange.sign(
        epoch: epoch,
        at: at ?? DateTime.now(),
        replaces: replaces ?? _bytes(8, 9),
        name: name,
        key: key ?? _bytes(32, 7),
        removed: removed,
        told: told,
        signKeyPair: admin.signKeyPair,
        adminEdPub: admin.signPub,
      );

  group('the record', () {
    test('reads back what was signed, and nothing else passes', () async {
      final admin = await TestPhone.make();
      final change = await signedBy(
        admin,
        epoch: 3,
        name: '#рейв1',
        removed: {'ab' * 8},
        told: {'cd' * 8, 'ef' * 8},
      );
      final back = RoomKeyChange.decode(change.bytes);
      expect(back.epoch, 3);
      expect(back.name, '#рейв1');
      expect(back.key, _bytes(32, 7));
      expect(back.replaces, _bytes(8, 9));
      expect(back.removed, {'ab' * 8});
      expect(back.told, {'cd' * 8, 'ef' * 8});
      expect(back.adminId, admin.authorId);
      expect(await back.verify(), isTrue);

      for (var i = 0; i < change.bytes.length; i++) {
        final bent = Uint8List.fromList(change.bytes)..[i] ^= 1;
        var ok = false;
        try {
          ok = await RoomKeyChange.decode(bent).verify();
        } on FormatException {
          // Refused earlier still.
        }
        expect(ok, isFalse, reason: 'byte $i');
      }
      for (var n = 0; n < change.bytes.length; n++) {
        expect(
          () => RoomKeyChange.decode(
            Uint8List.fromList(change.bytes.sublist(0, n)),
          ),
          throwsFormatException,
        );
      }
      expect(
        () => RoomKeyChange.decode(Uint8List.fromList([...change.bytes, 0])),
        throwsFormatException,
      );
    });

    test('is not an invitation to a build that knows only those', () async {
      final change = await signedBy(await TestPhone.make(), name: '#a');
      expect(RoomKeyChange.isOne(change.bytes), isTrue);
      expect(() => ChannelInvite.decode(change.bytes), throwsFormatException);
      final invite = ChannelInvite(name: '#a', key: _bytes(32, 1)).encode();
      expect(RoomKeyChange.isOne(invite), isFalse);
    });

    test('of two made at once, both sides pick the same', () async {
      final a = await signedBy(await TestPhone.make(), key: _bytes(32, 1));
      final b = await signedBy(await TestPhone.make(), key: _bytes(32, 2));
      expect(b.outranks(epoch: a.epoch, key: a.key), isTrue);
      expect(a.outranks(epoch: b.epoch, key: b.key), isFalse);
      expect(a.outranks(epoch: a.epoch, key: a.key), isFalse);
      expect(a.outranks(epoch: 0, key: b.key), isTrue);
    });

    test('is read however late it comes, an invitation is not', () async {
      final change = await signedBy(await TestPhone.make());
      bool late(Uint8List body) => MessagingService.changesRoomKey(
            InnerPayloadType.channelInvite,
            body,
          );
      expect(late(change.bytes), isTrue);
      expect(
        late(ChannelInvite(name: '#a', key: _bytes(32, 1)).encode()),
        isFalse,
      );
    });
  });

  group('a room', () {
    late Directory tempDir;
    late InboundHarness h;
    late _Pool pool;
    late TestPhone bob;
    late TestPhone carol;
    late Channel before;

    ChannelController rooms() =>
        h.container.read(channelControllerProvider.notifier);
    ChannelRosterController roster() =>
        h.container.read(channelRosterControllerProvider.notifier);
    Channel room([String name = '#ops']) => rooms().byName(name)!;
    List<String> texts([String name = '#ops']) => [
          for (final m in h.container.read(messagesControllerProvider)[name] ??
              const <Message>[])
            m.text,
        ];

    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    void meet(TestPhone who, String name, int npub) =>
        h.container.read(knownPeersControllerProvider.notifier).upsert(
              pubkeyHex: who.pubHex,
              displayName: name,
              signPublicKey: who.signPub,
              nostrPubkey: _bytes(32, npub),
            );

    /// What [who]'s phone gets of a key from everything published so far.
    Future<({List<Uint8List> invites, List<RoomKeyChange> changes})> gets(
      TestPhone who,
      int npub,
    ) async {
      final invites = <Uint8List>[];
      final changes = <RoomKeyChange>[];
      for (final e in pool.published) {
        if (e.firstTagValue(kRecipientTag) != hexOf(_bytes(32, npub))) continue;
        final frame = Frame.decode(NostrFrameCodec.decodeContent(e.content)!);
        if (frame.type != FrameType.transport) continue;
        final inner = await h.openedByPeer(frame.payload, by: who);
        if (inner?.type != InnerPayloadType.channelInvite) continue;
        if (RoomKeyChange.isOne(inner!.body)) {
          changes.add(RoomKeyChange.decode(inner.body));
        } else {
          invites.add(ChannelInvite.decode(inner.body).key);
        }
      }
      return (invites: invites, changes: changes);
    }

    setUp(() async {
      tempDir = await initTestHive('cubechat_roomkey_');
      h = await InboundHarness.start();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      pool = _Pool();
      h.service.debugUseRelay(
        pool,
        NostrTransport(
          signer: await Secp256k1NostrSigner.deriveFromSeed(_bytes(32, 5)),
          relay: pool,
        ),
      );
      bob = await TestPhone.make();
      carol = await TestPhone.make();
      meet(bob, 'Bob', 0xb0);
      meet(carol, 'Carol', 0xca);
      before = await rooms().join('#ops', password: 'pw');
      await roster().loaded;
    });

    tearDown(() async {
      await settle();
      pool.dispose();
      await h.dispose();
      await closeTestHive(tempDir);
    });

    group('that we run', () {
      setUp(() async {
        await roster().ensureSelf('#ops', adminWhenFirst: true);
        await h.room(room(), InnerPayloadType.text, textBody('b1'), from: bob);
        await h.room(room(), InnerPayloadType.text, textBody('c1'), from: carol);
        pool.published.clear();
      });

      Future<int> remove(TestPhone who) async {
        final left = await h.service.sendChannelModeration(
          '#ops',
          memberId: who.authorId,
          action: ChannelModerationAction.remove,
        );
        await settle();
        return left;
      }

      test('gets a new key, and the one removed is not given it', () async {
        expect(await remove(bob), 0);
        final now = room();
        expect(now.key, isNot(before.key));
        expect(now.keyEpoch, 1);

        final toCarol = await gets(carol, 0xca);
        expect(toCarol.invites, [now.key], reason: 'for an older build');
        expect(toCarol.changes.single.key, now.key);
        expect(toCarol.changes.single.removed, {bob.authorId});
        expect(await toCarol.changes.single.verify(), isTrue);

        final toBob = await gets(bob, 0xb0);
        expect(toBob.invites, isEmpty);
        expect(toBob.changes, isEmpty);

        // What we write next is under the key Bob does not have.
        pool.published.clear();
        await h.service.sendChannelText('#ops', 'без Боба');
        final post = pool.published.first;
        final body = Frame.decode(
          NostrFrameCodec.decodeContent(post.content)!,
        ).payload;
        expect(hexOf(body), contains(hexOf(now.tag)));
        expect(hexOf(body), isNot(contains(hexOf(before.tag))));
      });

      test('still hears a member who has not heard of it, and tells them again',
          () async {
        await remove(bob);
        await h.room(before, InnerPayloadType.text, textBody('b2'), from: bob);
        final eve = await TestPhone.make();
        await h.room(before, InnerPayloadType.text, textBody('e1'), from: eve);
        expect(texts(), isNot(contains('b2')));
        expect(texts(), isNot(contains('e1')), reason: 'handed the old key');

        expect(room().keyOwedTo, {carol.authorId});
        await h.room(before, InnerPayloadType.text, textBody('c2'), from: carol);
        expect(texts(), contains('c2'));
        expect(room().keyOwedTo, {carol.authorId});
        await h.room(room(), InnerPayloadType.text, textBody('c3'), from: carol);
        await settle();
        expect(texts(), contains('c3'));
        expect(room().keyOwedTo, isEmpty, reason: 'she was heard using it');
      });

      test('counts the members it cannot write to', () async {
        final dave = await TestPhone.make();
        await h.room(room(), InnerPayloadType.text, textBody('d'), from: dave);
        expect(await remove(bob), 1);
      });

      test('does not leave behind somebody invited who never spoke', () async {
        final fay = await TestPhone.make();
        meet(fay, 'Fay', 0xfa);
        await h.service.sendChannelInvite(
          channelName: '#ops',
          peerCanonicalId: fay.pubHex,
        );
        pool.published.clear();
        await remove(bob);
        expect((await gets(fay, 0xfa)).changes.single.key, room().key);
      });

      test('lets somebody back in with a key of its own', () async {
        await remove(bob);
        final without = room().key;
        pool.published.clear();
        await h.service.sendChannelInvite(
          channelName: '#ops',
          peerCanonicalId: bob.pubHex,
        );
        await settle();
        expect(room().keyEpoch, 2);
        expect(room().key, isNot(without));
        final toBob = await gets(bob, 0xb0);
        expect(toBob.changes.single.key, room().key);
        expect(toBob.changes.single.removed, isEmpty);
      });

      test('does not go back to the old key by its name and password',
          () async {
        await remove(bob);
        final now = room().key;
        await rooms().join('#ops', password: 'pw');
        expect(room().key, now);
        await rooms().joinWithKey('#ops', before.key);
        expect(room().key, now);
      });

      test('gives way to a change made at the same time, then makes a third',
          () async {
        await roster().setAdmin('#ops', carol.authorId, true);
        await remove(bob);
        // Carol removed nobody we know of, and never heard of our change.
        final theirs = await signedBy(
          carol,
          key: _bytes(32, 0xff),
          replaces: before.tag,
        );
        await h.direct(
          InnerPayloadType.channelInvite,
          theirs.bytes,
          from: carol,
        );
        await settle();
        expect(room().keyEpoch, 2);
        expect(room().key, isNot(theirs.key));
        expect(
          RoomKeyChange.decode(room().keyRecord!).removed,
          {bob.authorId},
          reason: 'Bob was given Carol\'s key',
        );
      });

      test('keeps its key and its history over a restart', () async {
        await remove(bob);
        final now = room();
        h.container.invalidate(channelControllerProvider);
        await h.container.read(channelControllerProvider.notifier).loaded;
        final back = room();
        expect(back.key, now.key);
        expect(back.keyEpoch, 1);
        expect(back.keyRecord, now.keyRecord);
        expect(back.keyOwedTo, now.keyOwedTo);
        expect(rooms().keyForTag(before.tag)!.key, before.key);
        expect(rooms().keyForTag(before.tag)!.current, isFalse);
      });
    });

    group('run by somebody else', () {
      setUp(() async {
        await roster().setAdmin('#ops', carol.authorId, true);
      });

      Future<void> receive(RoomKeyChange change, {TestPhone? from}) async {
        await h.direct(
          InnerPayloadType.channelInvite,
          change.bytes,
          from: from ?? carol,
        );
        await settle();
      }

      test('moves to its key, comments and all', () async {
        final comments = await rooms().joinCommunity('#ops', asAdmin: false);
        await receive(await signedBy(carol, removed: {bob.authorId}));
        expect(room().key, _bytes(32, 7));
        expect(roster().canPost('#ops', bob.authorId), isFalse);
        final moved = room('#ops-chat');
        expect(moved.key, isNot(comments!.key));
        expect(
          moved.key,
          await ChannelCrypto.deriveCommunityKey(_bytes(32, 7)),
        );
      });

      test('ignores an older record and one for a room we are not in',
          () async {
        await receive(await signedBy(carol, epoch: 4));
        await receive(await signedBy(carol, epoch: 3, key: _bytes(32, 0xfe)));
        expect(room().key, _bytes(32, 7));
        await receive(await signedBy(carol, name: '#else'));
        expect(rooms().byName('#else'), isNull);
      });

      test('does not take a key from a member who does not run it', () async {
        await receive(await signedBy(bob), from: bob);
        expect(room().key, before.key);
        // Forged: Bob's signature under Carol's name.
        final forged = Uint8List.fromList((await signedBy(bob)).bytes);
        forged.setRange(forged.length - 96, forged.length - 64, carol.signPub);
        await receive(RoomKeyChange.decode(forged), from: bob);
        expect(room().key, before.key);
      });

      test('takes it once the author turns out to run the room', () async {
        await receive(await signedBy(bob), from: bob);
        expect(room().key, before.key);
        await roster().setAdmin('#ops', bob.authorId, true);
        await settle();
        expect(room().key, _bytes(32, 7));
      });

      test('takes it from any member who carries it, and carries it on',
          () async {
        final dave = await TestPhone.make();
        meet(dave, 'Dave', 0xda);
        for (final who in [bob, dave]) {
          await roster().record(
            '#ops',
            ChannelMember(
              id: who.authorId,
              name: '',
              isAdmin: false,
              lastSeen: DateTime.now(),
            ),
          );
        }
        pool.published.clear();
        final change = await signedBy(carol, told: {bob.authorId});
        await receive(change, from: bob);
        expect(room().key, _bytes(32, 7));
        expect((await gets(dave, 0xda)).changes.single.bytes, change.bytes);
        expect((await gets(bob, 0xb0)).changes, isEmpty);
        expect((await gets(carol, 0xca)).changes, isEmpty);
      });

      test('changes nothing when the record says we are out', () async {
        final me = await h.container.read(identityProvider.future);
        await receive(
          await signedBy(
            carol,
            removed: {memberFingerprintOf(me.signPublicKey)},
          ),
        );
        expect(room().key, before.key);
      });

      test('cannot be taken over by an invitation', () async {
        final trap = ChannelInvite(name: '#ops', key: _bytes(32, 0x66));
        await h.direct(
          InnerPayloadType.channelInvite,
          trap.encode(),
          from: bob,
        );
        expect(room().key, before.key);
        expect(roster().isAdmin('#ops', bob.authorId), isFalse);
        // Even with the right key it makes nobody an administrator.
        await h.direct(
          InnerPayloadType.channelInvite,
          ChannelInvite(name: '#ops', key: before.key).encode(),
          from: bob,
        );
        expect(roster().isAdmin('#ops', bob.authorId), isFalse);
      });

      test('follows an administrator on an older build', () async {
        await h.direct(
          InnerPayloadType.channelInvite,
          ChannelInvite(name: '#ops', key: _bytes(32, 0x44)).encode(),
          from: carol,
        );
        expect(room().key, _bytes(32, 0x44));
        // An old invitation that comes late does not take it back.
        await h.direct(
          InnerPayloadType.channelInvite,
          ChannelInvite(name: '#ops', key: before.key).encode(),
          from: carol,
        );
        expect(room().key, _bytes(32, 0x44));
      });
    });

    test('joined with a mistyped password is put right by an invitation',
        () async {
      await h.direct(
        InnerPayloadType.channelInvite,
        ChannelInvite(name: '#ops', key: _bytes(32, 0x33)).encode(),
        from: bob,
      );
      expect(room().key, _bytes(32, 0x33));
    });
  });
}
