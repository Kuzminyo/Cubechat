import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:meta/meta.dart';

/// The 8-byte routing identifier a frame carries for its origin and its
/// destination — and, since it rotates, the reason a passive listener can no
/// longer stitch a device's traffic into one thread.
///
/// ## What was wrong
///
/// The id used to be `BLAKE2s(x25519_pubkey)[0:8]`, computed once and never
/// changed. Every frame a phone ever sent carried the same eight bytes, so
/// anyone recording the air could group a week of traffic by device without
/// breaking a single cipher, and could tell "this is the same person as
/// yesterday" across BLE address rotations that exist precisely to prevent
/// that.
///
/// ## What it is now
///
/// ```
///   id(pubkey, epoch) = BLAKE2s("cubechat/peer-id/v1" ‖ pubkey ‖ epoch_be64)[0:8]
///   epoch             = unix_millis ~/ rotationPeriod
/// ```
///
/// The id is still deterministic — anyone who holds the peer's public key can
/// recompute it, which is what lets a recipient recognise mail addressed to
/// them and a sender address mail to a contact, with no negotiation and no
/// state. But it is only stable for one [rotationPeriod], and an observer who
/// does *not* hold the key sees an unrelated eight bytes each period.
///
/// ## The honest limit
///
/// This is worth exactly as much as the secrecy of the public key it is derived
/// from. A cleartext announcement carrying a static pubkey hands every listener
/// the ability to recompute these ids forever, which is why rotation only means
/// something alongside the private-announcement mode — see
/// `MessagingService._broadcastAnnouncement`. Rotation alone would defend only
/// against a listener who records frames but never parses an announcement.
class PeerId {
  PeerId._();

  /// Length of the routing id, in bytes. Unchanged from the fixed-hash scheme,
  /// so the envelope header keeps its layout.
  static const int len = 8;

  /// How long one id stays valid.
  ///
  /// An hour is chosen against the two windows that bracket it: the
  /// store-and-forward hold and the replay window are both an hour, so a frame
  /// held for its entire life crosses at most one boundary — which
  /// [activeEpochs] already tolerates. Shortening this would start dropping
  /// held mail; lengthening it buys an observer a longer thread to pull on.
  static const Duration rotationPeriod = Duration(hours: 1);

  static const String _domain = 'cubechat/peer-id/v1';

  static final _blake2s = Blake2s();

  /// Which epoch a wall-clock instant falls in.
  static int epochAt(DateTime t) =>
      t.millisecondsSinceEpoch ~/ rotationPeriod.inMilliseconds;

  /// The epochs a receiver must be willing to recognise right now: the current
  /// one, the previous one, and the next.
  ///
  /// The neighbours are not paranoia. A frame minted just before a boundary and
  /// delivered just after — the ordinary case for anything held in
  /// store-and-forward, or sat in a relay's backlog — arrives bearing the
  /// previous epoch's id. And phones are not NTP-synced, so a peer whose clock
  /// runs a few minutes fast addresses us in the next epoch before we have
  /// entered it. Refusing either would look exactly like a lost message.
  static List<int> activeEpochs(DateTime now) {
    final e = epochAt(now);
    return [e - 1, e, e + 1];
  }

  /// How old relay mail may be and still be looked at: the fourteen days our
  /// relay keeps a frame, and a day for its clean-up to come round and for two
  /// clocks to disagree.
  static const Duration maxMailAge = Duration(days: 15);

  /// The epochs a frame that arrived at [now] may have been minted in.
  ///
  /// [activeEpochs] for anything off a radio: a frame is in the air seconds
  /// after it is written, or held for an hour at most. A relay is different —
  /// ours keeps a frame for fourteen days — and it also says when the frame was
  /// published, which is [sentAt]. So mail that waited is matched against the
  /// hours around its own sending as well.
  ///
  /// Until 2026-12-16 only the live hours counted, and a message to a phone
  /// that had been off for two hours was fetched, taken for somebody else's and
  /// never shown, after the sender had read "delivered".
  ///
  /// [sentAt] is the claim of whoever published the event, who need not be the
  /// sender. Naming another hour only picks which of the peer's own ids the
  /// frame is compared with, and the signature covers the id itself. One in the
  /// future adds nothing, and one older than [maxMailAge] is not believed: no
  /// relay of ours still holds such a frame, so it is a kept copy published
  /// again.
  static List<int> epochsFor(DateTime now, {DateTime? sentAt}) {
    final live = activeEpochs(now);
    if (sentAt == null ||
        !sentAt.isBefore(now) ||
        now.difference(sentAt) > maxMailAge) {
      return live;
    }
    return [
      ...live,
      for (final e in activeEpochs(sentAt))
        if (!live.contains(e)) e,
    ];
  }

  /// The routing id for [pubkey] during [epoch].
  static Future<Uint8List> derive(Uint8List pubkey, int epoch) async {
    final domain = utf8.encode(_domain);
    final input = Uint8List(domain.length + pubkey.length + 8);
    var c = 0;
    input.setRange(c, c += domain.length, domain);
    input.setRange(c, c += pubkey.length, pubkey);
    // Big-endian epoch, so the encoding is unambiguous across platforms and
    // the low bits — the ones that actually change — land at the end.
    final view = ByteData.sublistView(input, c, c + 8);
    view.setUint64(0, epoch, Endian.big);
    final digest = await _blake2s.hash(input);
    return Uint8List.fromList(digest.bytes.sublist(0, len));
  }

  /// Every id [pubkey] may legitimately be wearing right now.
  static Future<List<Uint8List>> deriveActive(
    Uint8List pubkey,
    DateTime now,
  ) async {
    final out = <Uint8List>[];
    for (final epoch in activeEpochs(now)) {
      out.add(await derive(pubkey, epoch));
    }
    return out;
  }

  /// The pre-rotation identifier: `BLAKE2s(pubkey)[0:8]`, fixed for the life of
  /// the identity.
  ///
  /// Kept only so a build that already rotates can still *receive* from one
  /// that doesn't, which is what makes a staggered rollout survivable — during
  /// the changeover the two halves of a conversation are running different
  /// code. Nothing mints these any more.
  static Future<Uint8List> legacy(Uint8List pubkey) async {
    final digest = await _blake2s.hash(pubkey);
    return Uint8List.fromList(digest.bytes.sublist(0, len));
  }

  /// Lowercase hex, the form the lookup tables are keyed on.
  static String hex(Uint8List id) =>
      id.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// Reverse lookup from a routing id back to the peer wearing it.
///
/// With a fixed id this was a linear scan that hashed every roster entry on
/// every inbound frame; with rotation the same scan would cost four hashes per
/// peer per frame, and inbound frames arrive dozens per second during a media
/// transfer. So the mapping is built once and reused.
///
/// One table per epoch, so a relay backlog from last night and the frame that
/// just arrived do not take turns throwing each other's table away, and the
/// turn of the hour costs one new table instead of three.
///
/// The roster lives in a Riverpod notifier that replaces its map on every
/// change, so an identity comparison is an exact "has anything about the peers
/// changed" test — no version counters to keep in sync.
class PeerIdIndex {
  /// Keyed by epoch; [_legacyKey] holds the fixed pre-rotation ids. Futures, so
  /// frames arriving together wait for one build rather than reading a half of
  /// it. Replaced whole, never cleared in place: a lookup still waiting on the
  /// old roster's tables must not write into the new one's.
  Map<int, Future<Map<String, Uint8List>>> _tables = {};
  Object? _rosterToken;

  static const int _legacyKey = -1;

  /// Tables kept at once: the live hours, the legacy ids, and a few hours of a
  /// backlog being read through. A hundred contacts make a table of a hundred
  /// entries, so this bounds memory rather than saving it.
  @visibleForTesting
  static const int maxTables = 12;

  @visibleForTesting
  int get debugTableCount => _tables.length;

  /// The peer pubkey behind [id], or null when no known peer answers to it.
  ///
  /// [rosterToken] is any object whose identity changes when the roster does —
  /// in practice the roster map itself. [sentAt] is when a relay says the frame
  /// was published — see [PeerId.epochsFor].
  Future<Uint8List?> lookup(
    Uint8List id, {
    required Object rosterToken,
    required Iterable<Uint8List> pubkeys,
    DateTime? clock,
    DateTime? sentAt,
  }) async {
    if (!identical(rosterToken, _rosterToken)) {
      _tables = {};
      _rosterToken = rosterToken;
    }
    final tables = _tables;
    final hex = PeerId.hex(id);
    final epochs = PeerId.epochsFor(clock ?? DateTime.now(), sentAt: sentAt);
    Uint8List? match;
    // Legacy too, so a peer still running the fixed-hash build resolves.
    for (final key in [...epochs, _legacyKey]) {
      final table = await (tables[key] ??= _build(pubkeys, key));
      match = table[hex];
      if (match != null) break;
    }
    // Insertion order is age, and dropping one costs only building it again.
    // One lookup needs seven at most, so there is always another to drop.
    while (tables.length > maxTables) {
      tables.remove(
        tables.keys.firstWhere((k) => k != _legacyKey && !epochs.contains(k)),
      );
    }
    return match;
  }

  static Future<Map<String, Uint8List>> _build(
    Iterable<Uint8List> pubkeys,
    int key,
  ) async {
    final table = <String, Uint8List>{};
    for (final pub in pubkeys) {
      final id = key == _legacyKey
          ? await PeerId.legacy(pub)
          : await PeerId.derive(pub, key);
      table[PeerId.hex(id)] = pub;
    }
    return table;
  }

  /// Forget everything — used by the wipe path, and by tests.
  void clear() {
    _tables = {};
    _rosterToken = null;
  }
}
