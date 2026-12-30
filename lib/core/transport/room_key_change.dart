/// A room's new key, signed by the administrator who changed it.
///
/// Until 2026-12-30 putting somebody out of a room was a request to everybody
/// else not to listen to them. The key stayed, so the person removed went on
/// reading. Now the administrator makes a new key and hands it to each of the
/// others on their own, under their own key; the one who was removed is the one
/// who does not get it.
///
/// **Who hands it on.** An administrator knows a member's 16-hex fingerprint
/// from the room, but can only write to somebody who is also a contact. So the
/// record carries the administrator's signature, and any member who gets it
/// passes it to members the administrator could not reach ([told] says who has
/// been seen to already). The signature is what makes that safe: a member
/// cannot make a key up, only carry this one.
///
/// **On the wire** it rides in `InnerPayloadType.channelInvite`, one to one,
/// told apart by its first byte: an invitation starts with the `#` of the
/// room's name. An older build reads this as an invitation with a name that is
/// too long and drops it, so whoever sends a record sends an ordinary
/// invitation with the same key before it: to an older build that *is* a new
/// key for a room it is already in.
///
/// ```
///   [0x02]
///   [epoch    : 4 BE]   1 for the first change, one more each time
///   [signedAt : 8 BE]   unix ms
///   [replaces : 8]      public tag of the key it was changed from
///   [nameLen  : 1][name : UTF-8, with the leading '#']
///   [key      : 32]
///   [n : 1][removed : n × 8]   everybody who is out of the room
///   [m : 1][told    : m × 8]   everybody the administrator sent it to
///   [admin    : 32]     Ed25519 public key
///   [sig      : 64]     over the domain and everything above
/// ```
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

import '../models/channel_member.dart';

@immutable
class RoomKeyChange {
  const RoomKeyChange._({
    required this.epoch,
    required this.signedAtMs,
    required this.replaces,
    required this.name,
    required this.key,
    required this.removed,
    required this.told,
    required this.adminEdPub,
    required this.bytes,
  });

  static const int marker = 0x02;
  static const int keyLen = 32;
  static const int tagLen = 8;

  /// Members named in either list, at most. More are left out: somebody not
  /// named in [told] is at worst sent the key twice.
  static const int maxListed = 64;

  /// The bound of `ChannelInvite.maxNameBytes`, which every room's name meets.
  static const int maxNameBytes = 19;

  static const String _domain = 'cubechat-room-key-v1';
  static final Ed25519 _ed = Ed25519();

  final int epoch;
  final int signedAtMs;
  final Uint8List replaces;
  final String name;
  final Uint8List key;

  /// Roster fingerprints, see [memberFingerprintOf].
  final Set<String> removed;
  final Set<String> told;

  final Uint8List adminEdPub;

  /// The record as it travels. Kept, because members hand on exactly this.
  final Uint8List bytes;

  String get adminId => memberFingerprintOf(adminEdPub);

  DateTime get signedAt => DateTime.fromMillisecondsSinceEpoch(signedAtMs);

  /// Whether a `channelInvite` body is one of these and not an invitation.
  static bool isOne(Uint8List body) => body.isNotEmpty && body[0] == marker;

  static Future<RoomKeyChange> sign({
    required int epoch,
    required DateTime at,
    required Uint8List replaces,
    required String name,
    required Uint8List key,
    required Iterable<String> removed,
    required Iterable<String> told,
    required SimpleKeyPair signKeyPair,
    required Uint8List adminEdPub,
  }) async {
    final nameBytes = utf8.encode(name);
    if (nameBytes.isEmpty || nameBytes.length > maxNameBytes) {
      throw const FormatException('room name does not fit a key change');
    }
    if (epoch < 1 || epoch > 0xffffffff) {
      throw const FormatException('room key epoch out of range');
    }
    if (key.length != keyLen ||
        replaces.length != tagLen ||
        adminEdPub.length != 32) {
      throw const FormatException('room key change has a field of wrong size');
    }
    final out = BytesBuilder()
      ..addByte(marker)
      ..add(_be(epoch, 4))
      ..add(_be(at.millisecondsSinceEpoch, 8))
      ..add(replaces)
      ..addByte(nameBytes.length)
      ..add(nameBytes)
      ..add(key);
    for (final list in [removed, told]) {
      final ids = list.take(maxListed).toList();
      out.addByte(ids.length);
      for (final id in ids) {
        out.add(_idBytes(id));
      }
    }
    out.add(adminEdPub);
    final body = out.toBytes();
    final sig = await _ed.sign(_signedOver(body), keyPair: signKeyPair);
    return decode(Uint8List.fromList([...body, ...sig.bytes]));
  }

  /// Reads the layout only. The signature is [verify]'s to check.
  static RoomKeyChange decode(Uint8List bytes) {
    var at = 0;
    Uint8List take(int n) {
      if (at + n > bytes.length) {
        throw const FormatException('room key change truncated');
      }
      final part = Uint8List.fromList(bytes.sublist(at, at + n));
      at += n;
      return part;
    }

    if (take(1)[0] != marker) {
      throw const FormatException('not a room key change');
    }
    final epoch = _int(take(4));
    if (epoch < 1) throw const FormatException('room key epoch out of range');
    final signedAtMs = _int(take(8));
    // Past what a DateTime holds, and the constructor throws an ArgumentError.
    if (signedAtMs < 0 || signedAtMs > 8640000000000000) {
      throw const FormatException('room key change has no plausible time');
    }
    final replaces = take(tagLen);
    final nameLen = take(1)[0];
    if (nameLen == 0 || nameLen > maxNameBytes) {
      throw const FormatException('room name out of range');
    }
    final name = utf8.decode(take(nameLen));
    if (!name.startsWith('#')) {
      throw const FormatException('room name out of range');
    }
    final key = take(keyLen);
    Set<String> ids() {
      final n = take(1)[0];
      if (n > maxListed) {
        throw const FormatException('room key change names too many');
      }
      return {for (var i = 0; i < n; i++) _hex(take(8))};
    }

    final removed = ids();
    final told = ids();
    final admin = take(32);
    take(64);
    if (at != bytes.length) {
      throw const FormatException('room key change has trailing bytes');
    }
    return RoomKeyChange._(
      epoch: epoch,
      signedAtMs: signedAtMs,
      replaces: replaces,
      name: name,
      key: key,
      removed: removed,
      told: told,
      adminEdPub: admin,
      bytes: Uint8List.fromList(bytes),
    );
  }

  Future<bool> verify() {
    final split = bytes.length - 64;
    return _ed.verify(
      _signedOver(Uint8List.sublistView(bytes, 0, split)),
      signature: Signature(
        bytes.sublist(split),
        publicKey: SimplePublicKey(adminEdPub, type: KeyPairType.ed25519),
      ),
    );
  }

  /// Which of two changes made at the same time every phone settles on. They
  /// cannot ask each other, so it is decided by something both can see.
  bool outranks({required int epoch, required Uint8List key}) {
    if (this.epoch != epoch) return this.epoch > epoch;
    for (var i = 0; i < keyLen; i++) {
      if (this.key[i] != key[i]) return this.key[i] > key[i];
    }
    return false;
  }

  static List<int> _signedOver(Uint8List body) =>
      [...utf8.encode(_domain), 0, ...body];

  static List<int> _be(int value, int width) =>
      [for (var i = width - 1; i >= 0; i--) (value >> (8 * i)) & 0xff];

  static int _int(Uint8List be) => be.fold(0, (v, b) => (v << 8) | b);

  static final RegExp _id = RegExp(r'^[0-9a-f]{16}$');

  static List<int> _idBytes(String id) {
    if (!_id.hasMatch(id)) {
      throw const FormatException('invalid member fingerprint');
    }
    return [
      for (var i = 0; i < 16; i += 2)
        int.parse(id.substring(i, i + 2), radix: 16),
    ];
  }

  static String _hex(Uint8List b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
}
