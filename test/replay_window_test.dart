import 'dart:typed_data';

import 'package:cubechat/core/transport/inner_payload.dart';
import 'package:cubechat/core/transport/messaging_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Which payloads are allowed to arrive late.
///
/// The replay window is an hour, and it used to be the whole answer: past it,
/// dropped, whatever it was. A phone out of contact for longer therefore
/// received the mail waiting for it on the relay and destroyed it — seen in a
/// real log with two messages in it, 62 and 64 minutes old, gone with one
/// `drop signed body … stale` line and no gap in the conversation to notice.
///
/// The line drawn instead is the subject of this file, and it is worth pinning
/// because getting it wrong is silent in both directions: too generous and a
/// captured control frame can be replayed at leisure; too strict and mail is
/// destroyed again. Nothing about it produces a compile error or a crash.
void main() {
  group('what survives the replay window', () {
    test('a message and the media that travels with it', () {
      // These land in the message store, which dedupes by the sender's own id
      // and does so permanently — `skip already-stored message`. The window was
      // never their defence, so lifting it takes nothing away.
      for (final type in [
        InnerPayloadType.text,
        InnerPayloadType.textReply,
        InnerPayloadType.imageChunk,
        InnerPayloadType.audioChunk,
        InnerPayloadType.fileChunk,
        InnerPayloadType.mediaManifest,
      ]) {
        expect(
          MessagingService.survivesReplayWindow(type),
          isTrue,
          reason: '${type.name} is mail and must not be destroyed by waiting',
        );
      }
    });

    test('its author correcting it or taking it back', () {
      // Refused until 2026-12-22, and so a text fetched after a few hours
      // stayed for good though its author had deleted it. An edit replayed
      // cannot put back a version since replaced, because the store applies
      // only a newer one; a delete replayed finds nothing left to delete.
      for (final type in [InnerPayloadType.edit, InnerPayloadType.delete]) {
        expect(
          MessagingService.survivesReplayWindow(type),
          isTrue,
          reason: '${type.name} waits as long as the text it is about',
        );
      }
    });

    test('nothing else that changes a message already delivered', () {
      // They act on something already in the store, and the store cannot tell
      // a late one from a replayed one.
      for (final type in [
        InnerPayloadType.reaction,
        InnerPayloadType.receipt,
      ]) {
        expect(
          MessagingService.survivesReplayWindow(type),
          isFalse,
          reason: '${type.name} keeps the hard window',
        );
      }
    });

    test('except a receipt that says a message arrived', () {
      // Its reader may have been offline for hours, and it can only move
      // "sent" to "delivered" for something that did arrive.
      Uint8List receipt(ReceiptStatus status) =>
          ReadReceipt(status: status, msgIds: [Uint8List(16)]).encode();
      bool arrived(InnerPayloadType type, Uint8List body) =>
          MessagingService.saysItArrived(type, body);
      expect(
        arrived(InnerPayloadType.receipt, receipt(ReceiptStatus.delivered)),
        isTrue,
      );
      expect(
        arrived(InnerPayloadType.receipt, receipt(ReceiptStatus.read)),
        isFalse,
      );
      expect(arrived(InnerPayloadType.receipt, Uint8List(0)), isFalse);
      expect(
        arrived(InnerPayloadType.reaction, receipt(ReceiptStatus.delivered)),
        isFalse,
      );
    });

    test('nothing that changes a setting or a room', () {
      for (final type in [
        InnerPayloadType.presence,
        InnerPayloadType.copyRestriction,
        InnerPayloadType.forwardPrivacy,
        InnerPayloadType.conversationClear,
        InnerPayloadType.channelAdmin,
        InnerPayloadType.channelModeration,
        InnerPayloadType.channelInvite,
      ]) {
        expect(
          MessagingService.survivesReplayWindow(type),
          isFalse,
          reason: '${type.name} keeps the hard window',
        );
      }
    });

    test('the list is a decision, not a default', () {
      // A payload type added later inherits the strict window, which is the
      // safe direction: mail that is refused is reported, a control frame that
      // is accepted late is not.
      final survives = InnerPayloadType.values
          .where(MessagingService.survivesReplayWindow)
          .length;
      // Seven since 2026-10-12: ownDevice, so a device switched off for days
      // still gets its sign-out. A sign-out names a device id that changes on
      // sign-out, and an old hello cannot move "last seen" back.
      // Eight since 2026-11-01: keyRotation, so a phone off for a week still
      // learns a contact's new keys. Replaying it is harmless — the same
      // rotation twice moves nothing, a different one is refused.
      // Ten since 2026-12-22: edit and delete, see above.
      expect(survives, 10);
      expect(
        MessagingService.survivesReplayWindow(InnerPayloadType.ownDevice),
        isTrue,
      );
      expect(
        MessagingService.survivesReplayWindow(InnerPayloadType.keyRotation),
        isTrue,
      );
    });
  });
}
