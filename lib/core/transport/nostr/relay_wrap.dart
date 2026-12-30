/// What a frame wears while it is on a relay, so that nothing on the outside
/// says who sent it.
///
/// Until 2026-12-30 three things did, and any one of them was enough:
///
///   * the event was signed with the account's own Nostr key, so anybody who
///     could read the relay could list who writes to whom;
///   * a forward-secret text carries its sender's X25519 identity key in the
///     clear, because the recipient needs it to open the text (`fs_message.dart`);
///   * every envelope carries its sender's routing id, one for an hour, the
///     same in everything they send to anybody.
///
/// So changing the first alone would have hidden nothing. An event is now
/// signed by a key made for it and thrown away, and the whole frame is sealed
/// to the recipient — [NostrFrameCodec.sealedScheme] — whenever their devices
/// are known to open that. An older build skips the scheme as somebody else's
/// traffic and the message is lost without a word, so a contact gets it only
/// after saying so: see `DeliveryConfirmations.opensSealed`.
///
/// **What a relay still sees:** the recipient's key, the time, the size, and
/// the address the socket came from. Our own relay also asks a phone to prove
/// its key before it hands over mail (NIP-42), on the same socket it publishes
/// on, so whoever runs a relay can still match the two if they set out to.
/// Hiding from that takes Tor. What is gone is the record: a stored event no
/// longer names its sender, to a reader or to whoever takes the database.
library;

import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../../crypto/sealed_box.dart';
import '../../util/cost_meter.dart';
import 'nostr_event.dart';
import 'nostr_frame_codec.dart';
import 'nostr_signer.dart';

class RelayWrap {
  RelayWrap._();

  /// From this large a frame on, the work is done on an isolate of its own —
  /// the same line `Secp256k1NostrSigner.offloadContentChars` draws, measured
  /// before the base64 that adds a third.
  static const int offloadBytes = 12 * 1024;

  /// Build and sign the event that carries [frame].
  ///
  /// The key is new for every event. Measured on 2026-12-30 on a Mac: signing
  /// 2.4 ms as before, the key 0.8 ms and the seal 0.9 ms on top. One key kept
  /// for an hour would save the 0.8 and tie that hour's messages together
  /// again.
  static Future<NostrEvent> event({
    required Uint8List frame,
    required Uint8List? sealTo,
    required int kind,
    required int createdAt,
    required List<List<String>> tags,
  }) {
    if (frame.length < offloadBytes) {
      return _event(frame, sealTo, kind, createdAt, tags);
    }
    return _eventElsewhere(frame, sealTo, kind, createdAt, tags);
  }

  // Static and handed only plain values, so the closure [Isolate.run] copies
  // carries nothing else.
  static Future<NostrEvent> _eventElsewhere(
    Uint8List frame,
    Uint8List? sealTo,
    int kind,
    int createdAt,
    List<List<String>> tags,
  ) =>
      Isolate.run(
        () => _event(frame, sealTo, kind, createdAt, tags),
        debugName: 'relay-wrap',
      );

  static Future<NostrEvent> _event(
    Uint8List frame,
    Uint8List? sealTo,
    int kind,
    int createdAt,
    List<List<String>> tags,
  ) async {
    final signer = await Secp256k1NostrSigner.oneTime();
    return signer.signHere(
      NostrEvent(
        pubkey: signer.npubHex,
        createdAt: createdAt,
        kind: kind,
        tags: tags,
        content: sealTo == null
            ? NostrFrameCodec.encodeContent(frame)
            : NostrFrameCodec.encodeSealed(
                await SealedBox.seal(frame, sealTo),
              ),
      ),
    );
  }

  /// The frame inside [sealed], or an exception when it was not sealed to this
  /// key or was changed on the way.
  static Future<Uint8List> open(
    Uint8List sealed, {
    required Uint8List privateKey,
    required Uint8List publicKey,
  }) =>
      CostMeter.instance.measure(
        'relay-open',
        () => sealed.length < offloadBytes
            ? _open(sealed, privateKey, publicKey)
            : _openElsewhere(sealed, privateKey, publicKey),
      );

  static Future<Uint8List> _openElsewhere(
    Uint8List sealed,
    Uint8List privateKey,
    Uint8List publicKey,
  ) =>
      Isolate.run(
        () => _open(sealed, privateKey, publicKey),
        debugName: 'relay-open',
      );

  static Future<Uint8List> _open(
    Uint8List sealed,
    Uint8List privateKey,
    Uint8List publicKey,
  ) =>
      SealedBox.open(
        sealed,
        recipientKeyPair: SimpleKeyPairData(
          privateKey,
          publicKey: SimplePublicKey(publicKey, type: KeyPairType.x25519),
          type: KeyPairType.x25519,
        ),
        recipientPubkey: publicKey,
      );
}
