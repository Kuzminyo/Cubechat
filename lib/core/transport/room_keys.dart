/// Changing a room's key and getting it to everybody who stays.
///
/// What travels is `room_key_change.dart`; who sends and receives frames is
/// `MessagingService`. This is the bookkeeping between them: who is to have the
/// key, who has been heard using it, and what to do with a change nobody here
/// can vouch for yet.
///
/// **Who gets left behind.** A room has no list of members, only the people
/// heard speaking in it and the people invited from this phone. Somebody who
/// joined by typing the name and never said a word is known to nobody, and
/// somebody who is no member's contact can be written to by nobody. Both lose
/// the room when its key changes and need an invitation; [change] returns how
/// many of the second kind there are, so the administrator can be told.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../models/channel.dart';
import '../models/channel_member.dart';
import '../models/known_peer.dart';
import '../util/debug_log.dart';
import 'control_delivery.dart';
import 'inner_payload.dart';
import 'peer_id.dart';
import 'ports/channel_directory.dart';
import 'ports/channel_roster.dart';
import 'room_key_change.dart';

typedef RoomSigner = ({SimpleKeyPair keyPair, Uint8List publicKey});

class RoomKeys {
  RoomKeys({
    required ChannelDirectory Function() rooms,
    required ChannelRoster Function() roster,
    required Map<String, ChannelMember> Function(String room) members,
    required Iterable<KnownPeer> Function() contacts,
    required Future<RoomSigner> Function() signer,
    required Future<ControlDelivery> Function(KnownPeer to, Uint8List body)
        send,
    required Future<void> Function(Uint8List body) sendToOwnDevices,
    DateTime Function()? now,
  })  : _rooms = rooms,
        _roster = roster,
        _members = members,
        _contacts = contacts,
        _signer = signer,
        _send = send,
        _sendToOwnDevices = sendToOwnDevices,
        _now = now ?? DateTime.now;

  final ChannelDirectory Function() _rooms;
  final ChannelRoster Function() _roster;
  final Map<String, ChannelMember> Function(String room) _members;
  final Iterable<KnownPeer> Function() _contacts;
  final Future<RoomSigner> Function() _signer;
  final Future<ControlDelivery> Function(KnownPeer to, Uint8List body) _send;
  final Future<void> Function(Uint8List body) _sendToOwnDevices;
  final DateTime Function() _now;

  /// When a member who has not been heard using the key is sent it again. None
  /// of these is measured. A relay keeps the frame for days, so once one has
  /// said yes a day is soon enough; Bluetooth says only that somebody took it.
  static const Duration _againNotSent = Duration(minutes: 5);
  static const Duration _againMaybe = Duration(hours: 1);
  static const Duration _againConfirmed = Duration(hours: 24);

  /// A member still writing under the old key gets the new one, this often.
  static const Duration _remindEvery = Duration(minutes: 10);

  /// After this the phone is taken for gone, like the old key itself.
  static const Duration _giveUpAfter = PeerId.maxMailAge;

  static const Duration _holdFor = Duration(hours: 6);
  static const int _heldCap = 24;

  final Map<String, DateTime> _nextTry = {};
  final Map<String, DateTime> _lastSent = {};
  final Map<String, ({RoomKeyChange change, String fromId, DateTime at})>
      _held = {};

  /// One change at a time: each reads the room, waits, and writes it back.
  Future<void> _tail = Future<void>.value();

  Future<T> _inTurn<T>(Future<T> Function() work) {
    final done = _tail.then((_) => work());
    _tail = done.then((_) {}, onError: (Object _) {});
    return done;
  }

  // ------------------------------------------------------------- changing

  /// Give [room] a key that nobody marked as removed will get. The caller has
  /// checked that this phone may. Returns how many members no message of ours
  /// can reach, because they are not our contacts.
  Future<int> change(String room) => _inTurn(() => _change(room));

  Future<int> _change(String room) async {
    final rooms = _rooms();
    final channel = rooms.byName(room);
    if (channel == null) return 0;
    if (await rooms.followsAnotherKey(room)) {
      // Everybody in the channel works this key out from the channel's own, so
      // a new one here would only lock them out. Removing somebody from the
      // channel is what changes both.
      DebugLog.instance.log('CHAN', '$room: key follows its channel, kept');
      return 0;
    }
    final me = await _roster().selfMemberId();
    final staying = _staying(channel)..remove(me);
    final contacts = _contactsById();
    final reach = staying.where(contacts.containsKey).toSet();
    final random = Random.secure();
    final key = Uint8List.fromList(
      List<int>.generate(RoomKeyChange.keyLen, (_) => random.nextInt(256)),
    );
    final signer = await _signer();
    final change = await RoomKeyChange.sign(
      epoch: channel.keyEpoch + 1,
      at: _now(),
      replaces: channel.tag,
      name: channel.name,
      key: key,
      removed: _removed(channel.name),
      told: reach,
      signKeyPair: signer.keyPair,
      adminEdPub: signer.publicKey,
    );
    await rooms.changeKey(
      channel.name,
      key: key,
      epoch: change.epoch,
      record: change.bytes,
      owedTo: reach,
    );
    DebugLog.instance.log(
      'CHAN',
      '${channel.name}: new key #${change.epoch} for ${reach.length} member(s), '
          '${staying.length - reach.length} not in our contacts',
    );
    unawaited(_hand(channel.name, reach, alsoOwnDevices: true));
    return staying.length - reach.length;
  }

  // ------------------------------------------------------------- receiving

  /// A signed change came from [fromId], a member's fingerprint.
  Future<void> receive(RoomKeyChange change, {required String fromId}) =>
      _inTurn(() => _receive(change, fromId));

  Future<void> _receive(RoomKeyChange change, String fromId) async {
    final rooms = _rooms();
    final roster = _roster();
    final channel = rooms.byName(change.name);
    // An invitation is what brings somebody in; this only moves those inside.
    if (channel == null) return;
    if (!change.outranks(epoch: channel.keyEpoch, key: channel.key)) return;
    if (!await change.verify()) {
      DebugLog.instance.log('CHAN', '${change.name}: key change not signed');
      return;
    }
    final me = await roster.selfMemberId();
    final signerKey = (await _signer()).publicKey;
    final fromUs = _same(change.adminEdPub, signerKey);
    if (change.removed.contains(me)) {
      DebugLog.instance.log('CHAN', '${change.name}: key change removes us');
      return;
    }
    if (!fromUs && !_mayChange(channel.name, change, fromId, me)) {
      _hold(change, fromId);
      return;
    }

    final signer = change.adminId;
    if (!fromUs && !roster.isAdmin(channel.name, signer)) {
      await roster.setAdmin(channel.name, signer, true);
    }
    // Two administrators changed the key at the same moment, or one did not
    // hear of the other's change, and ours is the one that gives way. Theirs
    // does not know whom we had removed, so that person may hold it.
    final displaced = !fromUs &&
        channel.keyRecord != null &&
        _same(
          RoomKeyChange.decode(channel.keyRecord!).adminEdPub,
          signerKey,
        ) &&
        !_same(change.replaces, channel.tag);

    final removedHere = _removed(channel.name);
    for (final id in change.removed) {
      if (removedHere.contains(id) || roster.isAdmin(channel.name, id)) {
        continue;
      }
      await roster.moderate(channel.name, memberId: id, removed: true);
    }
    if (!displaced && change.removed.length < RoomKeyChange.maxListed) {
      for (final id in removedHere.difference(change.removed)) {
        await roster.moderate(
          channel.name,
          memberId: id,
          removed: false,
          clear: true,
        );
      }
    }

    final contacts = _contactsById();
    final others = _staying(channel).where(contacts.containsKey).toSet()
      ..removeAll(change.told)
      ..removeAll([me, signer, fromId]);
    await rooms.changeKey(
      channel.name,
      key: change.key,
      epoch: change.epoch,
      record: change.bytes,
      owedTo: others,
    );
    _held.removeWhere((key, _) => key.startsWith('${channel.name}|'));
    DebugLog.instance.log(
      'CHAN',
      '${channel.name}: moved to key #${change.epoch} from $signer, '
          'handing it on to ${others.length}',
    );
    if (displaced) {
      await _change(channel.name);
      return;
    }
    unawaited(_hand(channel.name, others, alsoOwnDevices: fromId != me));
  }

  /// Whether [change] is believed. Either its author runs the room as far as
  /// this phone knows, or whoever brought it does and vouches for the author:
  /// somebody invited by a member has only that member down as running it.
  bool _mayChange(
    String room,
    RoomKeyChange change,
    String fromId,
    String me,
  ) {
    final roster = _roster();
    final signer = change.adminId;
    final removed = _removed(room);
    if (removed.contains(signer) || removed.contains(fromId)) return false;
    if (roster.isAdmin(room, signer) || roster.isAdmin(room, fromId)) {
      return true;
    }
    // Nobody is known to run the room, and this phone does not think it does:
    // the terms on which a claim to the seat is believed too.
    return signer == fromId &&
        !roster.hasConfirmedAdmin(room) &&
        !roster.holdsProvisionalSeat(room, me);
  }

  void _hold(RoomKeyChange change, String fromId) {
    DebugLog.instance.log(
      'CHAN',
      '${change.name}: key change from ${change.adminId}, not a known admin — '
          'held',
    );
    if (_held.length >= _heldCap) {
      final oldest =
          _held.entries.reduce((a, b) => a.value.at.isBefore(b.value.at) ? a : b);
      _held.remove(oldest.key);
    }
    _held['${change.name}|${change.adminId}'] =
        (change: change, fromId: fromId, at: _now());
  }

  /// The roster has changed, and may now know who runs a room.
  Future<void> replayHeld() async {
    if (_held.isEmpty) return;
    final now = _now();
    _held.removeWhere((_, h) => now.difference(h.at) > _holdFor);
    for (final entry in _held.entries.toList()) {
      final held = entry.value;
      final roster = _roster();
      if (!roster.isAdmin(held.change.name, held.change.adminId) &&
          !roster.isAdmin(held.change.name, held.fromId)) {
        continue;
      }
      _held.remove(entry.key);
      await receive(held.change, fromId: held.fromId);
    }
  }

  // ------------------------------------------------------- getting it there

  /// [memberId] was heard in [channel], under its present key or an old one.
  Future<void> heard(
    Channel channel,
    String memberId, {
    required bool current,
  }) async {
    if (current) {
      if (channel.keyOwedTo.contains(memberId)) {
        await _rooms().keyReached(channel.name, memberId);
      }
      return;
    }
    if (channel.keyRecord == null ||
        _removed(channel.name).contains(memberId)) {
      return;
    }
    final contact = _contactsById()[memberId];
    final last = _lastSent['${channel.name}|$memberId'];
    if (contact == null ||
        (last != null && _now().difference(last) < _remindEvery)) {
      return;
    }
    await _give(channel.name, memberId, contact);
  }

  /// Send the key again to members not yet heard using it. With [justMet] only
  /// to the contact whose phone has just come within reach, and at once.
  Future<void> retry({String? justMet}) async {
    for (final channel in _rooms().joined.toList()) {
      final record = channel.keyRecord;
      if (record == null || channel.keyOwedTo.isEmpty) continue;
      final now = _now();
      final tooOld = now.difference(RoomKeyChange.decode(record).signedAt) >
          _giveUpAfter;
      final staying = _staying(channel);
      final contacts = _contactsById();
      for (final id in channel.keyOwedTo.toList()) {
        if (tooOld || !staying.contains(id)) {
          await _rooms().keyReached(channel.name, id);
          continue;
        }
        final contact = contacts[id];
        if (contact == null) continue;
        final where = '${channel.name}|$id';
        if (justMet != null) {
          if (contact.pubkeyHex != justMet) continue;
          final last = _lastSent[where];
          if (last != null && now.difference(last).inSeconds < 30) continue;
        } else if (_nextTry[where]?.isAfter(now) ?? false) {
          continue;
        }
        await _give(channel.name, id, contact);
      }
    }
  }

  Future<void> _hand(
    String room,
    Set<String> ids, {
    required bool alsoOwnDevices,
  }) async {
    final record = _rooms().byName(room)?.keyRecord;
    if (record == null) return;
    if (alsoOwnDevices) {
      try {
        await _sendToOwnDevices(record);
      } catch (e) {
        DebugLog.instance.log('CHAN', '$room: key to own devices failed: $e');
      }
    }
    final contacts = _contactsById();
    for (final id in ids) {
      final contact = contacts[id];
      if (contact != null) await _give(room, id, contact);
    }
  }

  Future<void> _give(String room, String memberId, KnownPeer to) async {
    // Whatever the room's key is by now: it may have changed again meanwhile.
    final channel = _rooms().byName(room);
    final record = channel?.keyRecord;
    if (channel == null || record == null) return;
    final where = '$room|$memberId';
    _lastSent[where] = _now();
    _nextTry[where] = _now().add(_againNotSent);
    try {
      // For a build that cannot read a record. A build that can ignores it.
      await _send(to, ChannelInvite(name: room, key: channel.key).encode());
      final sent = await _send(to, record);
      _nextTry[where] = _now().add(
        sent.isNotSent
            ? _againNotSent
            : sent.certainty == DeliveryCertainty.confirmed
                ? _againConfirmed
                : _againMaybe,
      );
    } catch (e) {
      DebugLog.instance.log('CHAN', '$room: key to $memberId failed: $e');
    }
  }

  void clear() {
    _held.clear();
    _nextTry.clear();
    _lastSent.clear();
  }

  // --------------------------------------------------------------- lookups

  Set<String> _removed(String room) => {
        for (final m in _members(room).values)
          if (m.isRemoved) m.id,
      };

  Set<String> _staying(Channel channel) => {
        ..._members(channel.name).keys,
        ...channel.invited,
      }..removeAll(_removed(channel.name));

  Map<String, KnownPeer> _contactsById() => {
        for (final p in _contacts())
          if (!p.isBlocked)
            if (p.signPublicKey case final sign?) memberFingerprintOf(sign): p,
      };

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
