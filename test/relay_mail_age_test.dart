import 'dart:io';
import 'dart:typed_data';

import 'package:cubechat/core/transport/envelope.dart';
import 'package:cubechat/core/transport/inner_payload.dart';
import 'package:cubechat/features/chat/data/message_farewell.dart';
import 'package:cubechat/features/chat/data/messages_controller.dart';
import 'package:cubechat/features/chat/data/withdrawn_messages.dart';
import 'package:cubechat/features/chat/models/message.dart';
import 'package:cubechat/features/chats/data/read_markers_controller.dart';
import 'package:cubechat/features/chats/presentation/chats_list_screen.dart';
import 'package:cubechat/features/peers/data/known_peers_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/hive_settle.dart';
import 'support/inbound_harness.dart';

/// Mail that waited on a relay longer than a routing id lives.
///
/// Our relay keeps a frame for fourteen days; the ids on it change every hour.
/// Matched against the live hours only, a text two hours old was taken for
/// somebody else's — held for them, flooded on over Bluetooth, and never
/// shown — while its sender had read "delivered" since the relay took it.
/// Found 2026-12-16, writing the stations spec.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late InboundHarness h;

  setUp(() async {
    tempDir = await initTestHive('cubechat_relay_age_');
    h = await InboundHarness.start();
  });

  tearDown(() async {
    await h.dispose();
    await closeTestHive(tempDir);
  });

  DateTime ago(Duration d) => DateTime.now().subtract(d);

  /// The copies of [msgId] in the sender's own conversation. Filed anywhere
  /// else — under the relay's link id, say — is as good as lost.
  List<Message> stored(Uint8List msgId) {
    final wire = TransportEnvelope.hashHex(msgId);
    final chats = h.container.read(messagesControllerProvider);
    return [
      for (final m in chats[h.peer.pubHex] ?? const <Message>[])
        if (m.wireId == wire) m,
    ];
  }

  for (final (label, age) in const [
    ('just now', Duration.zero),
    ('an hour', Duration(hours: 1)),
    ('two hours', Duration(hours: 2)),
    ('a night', Duration(hours: 9)),
    ('thirteen days', Duration(days: 13)),
  ]) {
    for (final fs in [false, true]) {
      test('a ${fs ? 'forward-secret ' : ''}text from $label ago is shown',
          () async {
        final id = await h.direct(
          InnerPayloadType.text,
          textBody('привіт'),
          mintedAt: ago(age),
          viaRelay: true,
          forwardSecret: fs,
        );
        final found = stored(id);
        expect(found, hasLength(1));
        expect(found.single.text, 'привіт');
        expect(found.single.forwardSecret, fs);
        expect(found.single.route, MessageRoute.internet);
        expect(
          h.service.debugHeldFrameCount,
          0,
          reason: 'our own mail is not kept for somebody else',
        );
      });
    }
  }

  test('a backlog spread over days all lands, each once', () async {
    final ids = <Uint8List>[
      for (var i = 0; i < 20; i++)
        await h.direct(
          InnerPayloadType.text,
          textBody('m$i'),
          mintedAt: ago(Duration(hours: i * 13)),
          viaRelay: true,
          forwardSecret: i.isOdd,
        ),
    ];
    for (final id in ids) {
      expect(stored(id), hasLength(1));
    }
  });

  test('an old frame for somebody else is still not ours', () async {
    final other = await TestPhone.make();
    final id = await h.direct(
      InnerPayloadType.text,
      textBody('не тобі'),
      mintedAt: ago(const Duration(hours: 9)),
      viaRelay: true,
      to: other,
    );
    expect(stored(id), isEmpty);
    expect(h.service.debugHeldFrameCount, 1);
  });

  Future<Uint8List> mail(
    InnerPayloadType type,
    Uint8List body,
    Duration age, {
    Uint8List? msgId,
    bool forwardSecret = false,
  }) =>
      h.direct(
        type,
        body,
        mintedAt: ago(age),
        viaRelay: true,
        forwardSecret: forwardSecret,
        msgId: msgId,
      );

  Future<void> edit(Uint8List target, String text, Duration age) => mail(
        InnerPayloadType.edit,
        MessageEdit(targetMsgId: target, text: text).encode(),
        age,
      );

  Future<void> delete(Uint8List target, Duration age) async {
    await mail(
      InnerPayloadType.delete,
      MessageDelete(targetMsgId: target).encode(),
      age,
    );
    // The row plays itself out before it goes.
    await Future<void>.delayed(MessageFarewell.duration * 1.5);
  }

  const h1 = Duration(hours: 1);

  group('what its author did to it afterwards', () {
    test('a text deleted for everyone while we were away goes', () async {
      final id = await mail(InnerPayloadType.text, textBody('ой'), h1 * 5);
      expect(stored(id), hasLength(1));
      await delete(id, h1 * 4);
      expect(stored(id), isEmpty);
    });

    // A relay hands stored events over newest first.
    test('and is never shown when the delete comes first', () async {
      final id = TransportEnvelope.newMsgId(initialTtl: 7);
      await delete(id, h1 * 4);
      await mail(InnerPayloadType.text, textBody('ой'), h1 * 5, msgId: id);
      expect(stored(id), isEmpty);
    });

    test('nobody can keep out a message by somebody else', () async {
      final other = await TestPhone.make();
      h.container.read(knownPeersControllerProvider.notifier).upsert(
            pubkeyHex: other.pubHex,
            displayName: 'Mallory',
            signPublicKey: other.signPub,
          );
      final id = TransportEnvelope.newMsgId(initialTtl: 7);
      await h.direct(
        InnerPayloadType.delete,
        MessageDelete(targetMsgId: id).encode(),
        from: other,
      );
      await mail(InnerPayloadType.text, textBody('тут'), h1 * 5, msgId: id);
      expect(stored(id), hasLength(1));
    });

    test('edits land in the order they were made, whatever order they come in',
        () async {
      final id = await mail(InnerPayloadType.text, textBody('перше'), h1 * 9);
      await edit(id, 'третє', h1 * 3);
      await edit(id, 'друге', h1 * 6);
      expect(stored(id).single.text, 'третє');
      await edit(id, 'четверте', h1 * 2);
      expect(stored(id).single.text, 'четверте');
    });

    test('an edit back to the same words is not undone by an older one',
        () async {
      final id = await mail(InnerPayloadType.text, textBody('а'), h1 * 9);
      await edit(id, 'а', h1 * 3);
      await edit(id, 'б', h1 * 6);
      expect(stored(id).single.text, 'а');
    });

    test('edits that come before the text wait for it', () async {
      final id = TransportEnvelope.newMsgId(initialTtl: 7);
      await edit(id, 'третє', h1 * 3);
      await edit(id, 'друге', h1 * 6);
      await mail(InnerPayloadType.text, textBody('перше'), h1 * 9, msgId: id);
      expect(stored(id).single.text, 'третє');
      expect(stored(id).single.editedAt, isNotNull);
    });
  });

  group('a frame somebody kept a copy of', () {
    test('does not bring back a message deleted here', () async {
      final id = TransportEnvelope.newMsgId(initialTtl: 7);
      await mail(InnerPayloadType.text, textBody('тихо'), h1 * 30, msgId: id);
      h.container
          .read(messagesControllerProvider.notifier)
          .deleteLocal(h.peer.pubHex, stored(id).single.id);
      // Another hour, another routing id: past the in-memory memory of seen
      // frames, which a real copy outlives by waiting an hour.
      await mail(InnerPayloadType.text, textBody('тихо'), h1 * 32, msgId: id);
      expect(stored(id), isEmpty);
    });

    test('nor one from a chat that was cleared, after a restart too', () async {
      final id = TransportEnvelope.newMsgId(initialTtl: 7);
      await mail(InnerPayloadType.text, textBody('тихо'), h1 * 30, msgId: id);
      await h.container
          .read(messagesControllerProvider.notifier)
          .clearForChat(h.peer.pubHex);
      final gone = WithdrawnMessages();
      await gone.load();
      expect(gone.length, 1);
    });

    test('an undone delete can be delivered again', () async {
      final id = await mail(InnerPayloadType.text, textBody('ні'), h1 * 30);
      final messages = h.container.read(messagesControllerProvider.notifier);
      final message = stored(id).single;
      messages.deleteLocal(h.peer.pubHex, message.id);
      messages.restoreLocal(h.peer.pubHex, message, 0);
      expect(stored(id), hasLength(1));
      messages.deleteLocal(h.peer.pubHex, message.id);
      messages.restoreLocal(h.peer.pubHex, message, 0);
      expect(stored(id), hasLength(1));
    });

    test('is not ours at all once no relay could still hold it', () async {
      final id = await mail(
        InnerPayloadType.text,
        textBody('давно'),
        const Duration(days: 90),
      );
      expect(stored(id), isEmpty);
    });
  });

  test('a held text is read when its sender\'s key arrives, however old',
      () async {
    final stranger = await TestPhone.make();
    final peers = h.container.read(knownPeersControllerProvider.notifier);
    peers.upsert(pubkeyHex: stranger.pubHex, displayName: 'Bob');
    final id = await h.direct(
      InnerPayloadType.text,
      textBody('чекав'),
      from: stranger,
      mintedAt: ago(h1 * 9),
      viaRelay: true,
      forwardSecret: true,
    );
    final wire = TransportEnvelope.hashHex(id);
    bool shown() => (h.container
                .read(messagesControllerProvider)[stranger.pubHex] ??
            const <Message>[])
        .any((m) => m.wireId == wire);
    expect(shown(), isFalse);

    peers.upsert(
      pubkeyHex: stranger.pubHex,
      displayName: 'Bob',
      signPublicKey: stranger.signPub,
    );
    await drainEventQueue(times: 60);
    expect(shown(), isTrue);
  });

  test('a day of mail handed over newest first reads in order', () async {
    for (final age in [2, 4, 6, 8, 11]) {
      await mail(InnerPayloadType.text, textBody('$age'), h1 * age);
    }
    expect(
      [
        for (final m in h.container
            .read(messagesControllerProvider)[h.peer.pubHex]!)
          m.text,
      ],
      ['11', '8', '6', '4', '2'],
    );
  });

  group('mail older than what was read', () {
    test('is unread, and is not reported as read', () async {
      final reads = h.container.read(readMarkersControllerProvider.notifier);
      await reads.loaded;
      await reads.markRead(h.peer.pubHex);
      final id = await mail(InnerPayloadType.text, textBody('пізно'), h1 * 5);
      final wire = TransportEnvelope.hashHex(id);

      int unread() => unreadMessageCount(
            h.container.read(messagesControllerProvider)[h.peer.pubHex]!,
            reads.lastReadAt(h.peer.pubHex),
            late: reads.lateUnreadIds(h.peer.pubHex),
          );
      expect(unread(), 1);
      expect(reads.isLateUnread(h.peer.pubHex, wire), isTrue);

      // The chat is opened: the marker has nowhere to move, and it is read.
      await reads.markRead(h.peer.pubHex, at: ago(h1 * 5));
      expect(unread(), 0);
      expect(reads.isLateUnread(h.peer.pubHex, wire), isFalse);
    });

    test('but not if it was read on another device', () async {
      final reads = h.container.read(readMarkersControllerProvider.notifier);
      await reads.loaded;
      await reads.markRead(h.peer.pubHex, at: ago(h1 * 3), elsewhere: true);
      await reads.markRead(h.peer.pubHex);
      final seen = await mail(InnerPayloadType.text, textBody('а'), h1 * 5);
      final not = await mail(InnerPayloadType.text, textBody('б'), h1 * 2);
      expect(
        reads.lateUnreadIds(h.peer.pubHex),
        {TransportEnvelope.hashHex(not)},
      );
      expect(stored(seen), hasLength(1));
      await reads.markRead(h.peer.pubHex, at: ago(h1), elsewhere: true);
      expect(reads.lateUnreadIds(h.peer.pubHex), isEmpty);
    });

    test('deleting it takes it off the count', () async {
      final reads = h.container.read(readMarkersControllerProvider.notifier);
      await reads.loaded;
      await reads.markRead(h.peer.pubHex);
      final id = await mail(InnerPayloadType.text, textBody('ой'), h1 * 5);
      await delete(id, h1 * 4);
      expect(reads.lateUnreadIds(h.peer.pubHex), isEmpty);
    });

    test('and it is still unread after a restart', () async {
      final reads = h.container.read(readMarkersControllerProvider.notifier);
      await reads.loaded;
      await reads.markRead(h.peer.pubHex);
      await mail(InnerPayloadType.text, textBody('пізно'), h1 * 5);
      await settleBackgroundStorage();
      final again = ProviderContainer();
      addTearDown(again.dispose);
      final reread = again.read(readMarkersControllerProvider.notifier);
      await reread.loaded;
      expect(reread.lateUnreadIds(h.peer.pubHex), hasLength(1));
    });
  });

  test('over Bluetooth nobody vouches for the hour, so the window stands',
      () async {
    final id = await h.direct(
      InnerPayloadType.text,
      textBody('з повітря'),
      mintedAt: ago(const Duration(hours: 9)),
    );
    expect(stored(id), isEmpty);
  });
}
