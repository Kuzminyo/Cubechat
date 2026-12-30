import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';

import '../../../core/crypto/channel_crypto.dart';
import '../../../core/storage/hive_cipher.dart';
import '../../../core/storage/hive_init.dart';
import '../../../core/transport/inner_payload.dart';
import '../../../core/transport/ports/channel_directory.dart';
import '../models/channel.dart';

/// The set of group channels the user has joined, keyed by normalised name.
///
/// Backed by an encrypted Hive box — a channel's key is a read/write
/// credential, so it lives at rest under the same AES cipher as chat history
/// and is erased by Emergency Wipe. Joining is purely local: deriving the key
/// makes you a member the moment a matching-key message arrives; there's no
/// server or invite round-trip.
class ChannelController extends Notifier<Map<String, Channel>>
    implements ChannelDirectory {
  Box<Map<dynamic, dynamic>>? _box;
  Future<void>? _loading;

  /// Resolves when the channels on disk are in [state].
  ///
  /// Same shape as every other controller that reads a box from `build()`. It
  /// exists so startup can wait for the chat list to be true before drawing it
  /// — see `warmChatList`.
  Future<void> get loaded => _loading ?? Future<void>.value();

  @override
  Map<String, Channel> build() {
    unawaited(_loading = _loadFromDisk());
    return <String, Channel>{};
  }

  Future<void> _loadFromDisk() async {
    try {
      final box = await hiveCipherProvider
          .openEncryptedBox<Map<dynamic, dynamic>>(HiveBoxes.channels);
      _box = box;
      final loaded = <String, Channel>{};
      for (final key in box.keys) {
        final raw = box.get(key);
        if (raw == null) continue;
        try {
          final c = _decode(raw);
          loaded[c.name] = c;
        } catch (e) {
          debugPrint('skip corrupt channel "$key": $e');
        }
      }
      if (loaded.isNotEmpty) {
        state = {...loaded, ...state};
      }
    } catch (e, st) {
      debugPrint('Channels load failed: $e\n$st');
    }
  }

  /// Join (or re-key) a channel. [rawName] is normalised via
  /// [normalizeChannelName]; [password] may be empty for an open channel.
  /// Returns the joined [Channel]. Throws [ArgumentError] on an empty name.
  Future<Channel> join(String rawName, {String password = ''}) async {
    final name = normalizeChannelName(rawName);
    if (name.isEmpty) {
      throw ArgumentError('channel name is empty');
    }
    // Refuse a name we could never hand to anyone: a channel invite has to fit
    // one BLE frame, and the name is the only variable-width field in it.
    if (utf8.encode(name).length > ChannelInvite.maxNameBytes) {
      throw ArgumentError('channel name is too long');
    }
    final key = await ChannelCrypto.deriveKey(name, password);
    if (_alreadyPast(name, key) case final here?) return here;
    final tag = await ChannelCrypto.deriveTag(key);
    return _store(name, key, tag, hasPassword: password.isNotEmpty);
  }

  /// Join from an invitation: the key arrives directly, so there's no password
  /// to derive from. [Channel.hasPassword] is unknowable on this path (the key
  /// is opaque) and is recorded as false — it's cosmetic either way.
  Future<Channel> joinWithKey(String rawName, Uint8List key) async {
    final name = normalizeChannelName(rawName);
    if (name.isEmpty) {
      throw ArgumentError('channel name is empty');
    }
    if (key.length != ChannelCrypto.keyLen) {
      throw ArgumentError('channel key must be ${ChannelCrypto.keyLen} bytes');
    }
    if (_alreadyPast(name, key) case final here?) return here;
    final tag = await ChannelCrypto.deriveTag(key);
    // Invited, so somebody was here first — see [Channel.viaInvite].
    return _store(name, key, tag, hasPassword: false, viaInvite: true);
  }

  /// The room as it is, when [key] is one it has moved on from. Typing the name
  /// and password again, or scanning an old code, must not take this phone back
  /// to a key everybody else has left.
  Channel? _alreadyPast(String name, Uint8List key) {
    final here = state[name];
    if (here == null) return null;
    return here.oldKeys.any((old) => _bytesEqual(old.key, key)) ? here : null;
  }

  @override
  Iterable<Channel> get joined => state.values;

  @override
  Future<Channel?> changeKey(
    String name, {
    required Uint8List key,
    int? epoch,
    Uint8List? record,
    Set<String> owedTo = const {},
  }) async {
    final current = state[normalizeChannelName(name)];
    if (current == null) return null;
    final comments = state[communityNameFor(current.name)];
    final carriesComments = comments != null &&
        _bytesEqual(
          comments.key,
          await ChannelCrypto.deriveCommunityKey(current.key),
        );
    final next = await _moved(
      current,
      key,
      epoch: epoch,
      record: record,
      owedTo: owedTo,
    );
    if (carriesComments) {
      await _moved(comments, await ChannelCrypto.deriveCommunityKey(key));
    }
    return next;
  }

  Future<Channel> _moved(
    Channel from,
    Uint8List key, {
    int? epoch,
    Uint8List? record,
    Set<String> owedTo = const {},
  }) async {
    final tag = await ChannelCrypto.deriveTag(key);
    // Read again: something else may have changed the room during the await.
    final current = state[from.name] ?? from;
    final next = current.copyWith(
      key: key,
      tag: tag,
      keyEpoch: epoch,
      keyRecord: record,
      keyOwedTo: owedTo,
      oldKeys:
          _bytesEqual(current.key, key) ? null : _retired(current, except: key),
    );
    await _replace(next);
    return next;
  }

  /// [room]'s old keys once its present one joins them.
  static List<OldRoomKey> _retired(Channel room, {required Uint8List except}) =>
      [
        OldRoomKey(key: room.key, tag: room.tag, retiredAt: DateTime.now()),
        for (final old in room.oldKeys)
          if (!_bytesEqual(old.key, except)) old,
      ].take(OldRoomKey.kept).toList();

  @override
  Future<void> keyReached(String name, String memberId) async {
    final current = state[normalizeChannelName(name)];
    if (current == null || !current.keyOwedTo.contains(memberId)) return;
    await _replace(
      current.copyWith(keyOwedTo: {...current.keyOwedTo}..remove(memberId)),
    );
  }

  @override
  Future<void> noteInvited(String name, String memberId) async {
    final current = state[normalizeChannelName(name)];
    if (current == null || current.invited.contains(memberId)) return;
    await _replace(current.copyWith(invited: {...current.invited, memberId}));
  }

  @override
  Future<bool> followsAnotherKey(String name) async {
    final room = state[normalizeChannelName(name)];
    final parentName = channelForCommunity(name);
    final parent = parentName == null ? null : state[parentName];
    if (room == null || parent == null) return false;
    return _bytesEqual(
      room.key,
      await ChannelCrypto.deriveCommunityKey(parent.key),
    );
  }

  Future<void> _replace(Channel next) async {
    state = {...state, next.name: next};
    await _persist(next);
  }

  /// Open the discussion room attached to [channelName], joining it if this is
  /// the first time.
  ///
  /// Nothing is asked for and nothing is sent: the key falls out of the
  /// channel's own key, so every member derives the same room and a member who
  /// has never opened comments before is admitted by arithmetic. Returns null
  /// when we are not in the channel — there is nothing to derive from.
  ///
  /// [asAdmin] is the caller's standing in the *channel*. It decides whether
  /// this join may claim the discussion room's admin seat, and it is the only
  /// honest answer available: a room's first member is indistinguishable from
  /// its tenth (see [Channel.viaInvite]), so without this the seat would go to
  /// whoever tapped Comments first.
  Future<Channel?> joinCommunity(
    String channelName, {
    required bool asAdmin,
  }) async {
    final parent = byName(channelName);
    if (parent == null) return null;
    final name = communityNameFor(parent.name);
    final existing = state[name];
    if (existing != null) return existing;
    final key = await ChannelCrypto.deriveCommunityKey(parent.key);
    final tag = await ChannelCrypto.deriveTag(key);
    return _store(
      name,
      key,
      tag,
      // Cosmetic, and inherited so a locked channel's comments do not read as
      // an open room.
      hasPassword: parent.hasPassword,
      viaInvite: !asAdmin,
    );
  }

  /// The discussion room for [channelName], if it has been opened.
  Channel? communityFor(String channelName) =>
      state[communityNameFor(channelName)];

  Future<Channel> _store(
    String name,
    Uint8List key,
    Uint8List tag, {
    required bool hasPassword,
    bool viaInvite = false,
  }) async {
    final before = state[name];
    final sameKey = before != null && _bytesEqual(before.key, key);
    final channel = Channel(
      name: name,
      hasPassword: hasPassword,
      key: key,
      tag: tag,
      // Joining again with the key we have changes nothing about it. Another
      // key starts the count over: it was handed to us without its history.
      keyEpoch: sameKey ? before.keyEpoch : 0,
      keyRecord: sameKey ? before.keyRecord : null,
      keyOwedTo: sameKey ? before.keyOwedTo : const {},
      oldKeys: before == null || sameKey
          ? before?.oldKeys ?? const []
          : _retired(before, except: key),
      invited: before?.invited ?? const {},
      // Sticky: re-deriving a room you were invited to, by typing its name,
      // does not promote you to having founded it.
      viaInvite: state[name]?.viaInvite ?? viaInvite,
      // Survives a re-join: the rule belongs to the room, not to this act of
      // joining it.
      adminOnly: state[name]?.adminOnly ?? false,
      // Survives a re-join, like the posting rule above it.
      shareHistory: state[name]?.shareHistory ?? false,
      // Re-joining an existing channel keeps its original position in the
      // chat list rather than jumping it to the top.
      joinedAt: state[name]?.joinedAt ?? DateTime.now(),
    );
    state = {...state, name: channel};
    await _persist(channel);
    return channel;
  }

  /// Record the room's posting rule, as an admin sets it or as it arrives from
  /// one.
  Future<void> setAdminOnly(String name, bool value) async {
    final current = state[normalizeChannelName(name)];
    if (current == null || current.adminOnly == value) return;
    await _replace(current.copyWith(adminOnly: value));
  }

  /// Whether a new member is handed the backlog without asking.
  ///
  /// Local, and never sent: it decides what this phone does when somebody it
  /// has not seen before turns up in the roster. See [Channel.shareHistory].
  Future<void> setShareHistory(String name, bool value) async {
    final current = state[normalizeChannelName(name)];
    if (current == null || current.shareHistory == value) return;
    await _replace(current.copyWith(shareHistory: value));
  }

  /// Leave a channel — forget its key. Existing message history for the
  /// channel stays in the message store until a `/clear` or wipe.
  Future<void> leave(String name) async {
    final normalized = normalizeChannelName(name);
    if (!state.containsKey(normalized)) return;
    state = {...state}..remove(normalized);
    try {
      await _box?.delete(normalized);
    } catch (e) {
      debugPrint('Channel delete($normalized) failed: $e');
    }
  }

  /// The joined channel whose public selector matches [tag], or null if we're
  /// not a member. Linear scan — the join list is tiny. An old key is only
  /// tried once every present one has said no.
  @override
  ({Channel channel, Uint8List key, bool current})? keyForTag(Uint8List tag) {
    for (final c in state.values) {
      if (_bytesEqual(c.tag, tag)) {
        return (channel: c, key: c.key, current: true);
      }
    }
    final now = DateTime.now();
    for (final c in state.values) {
      for (final old in c.oldKeys) {
        if (_bytesEqual(old.tag, tag) && old.readableAt(now)) {
          return (channel: c, key: old.key, current: false);
        }
      }
    }
    return null;
  }

  Channel? byName(String name) => state[normalizeChannelName(name)];

  /// Forget every channel — used by Emergency Wipe.
  Future<void> clear() async {
    state = <String, Channel>{};
    try {
      await _box?.clear();
    } catch (e) {
      debugPrint('Channels box clear failed: $e');
    }
  }

  Future<void> _persist(Channel c) async {
    final box = _box;
    if (box == null) return;
    try {
      await box.put(c.name, _encode(c));
    } catch (e) {
      debugPrint('Channel persist(${c.name}) failed: $e');
    }
  }

  static Map<String, dynamic> _encode(Channel c) => {
        'name': c.name,
        'hasPassword': c.hasPassword,
        'keyHex': _hexOf(c.key),
        'tagHex': _hexOf(c.tag),
        'joinedAtIso': c.joinedAt.toIso8601String(),
        'viaInvite': c.viaInvite,
        'adminOnly': c.adminOnly,
        'shareHistory': c.shareHistory,
        if (c.keyEpoch > 0) 'keyEpoch': c.keyEpoch,
        if (c.keyRecord != null) 'keyRecordHex': _hexOf(c.keyRecord!),
        if (c.oldKeys.isNotEmpty)
          'oldKeys': [
            for (final old in c.oldKeys)
              {
                'keyHex': _hexOf(old.key),
                'tagHex': _hexOf(old.tag),
                'retiredAtMs': old.retiredAt.millisecondsSinceEpoch,
              },
          ],
        if (c.keyOwedTo.isNotEmpty) 'keyOwedTo': c.keyOwedTo.toList(),
        if (c.invited.isNotEmpty) 'invited': c.invited.toList(),
      };

  static Channel _decode(Map<dynamic, dynamic> m) => Channel(
        name: m['name'] as String,
        hasPassword: (m['hasPassword'] as bool?) ?? false,
        key: _hexDecode(m['keyHex'] as String),
        tag: _hexDecode(m['tagHex'] as String),
        joinedAt: DateTime.tryParse((m['joinedAtIso'] as String?) ?? '') ??
            DateTime.now(),
        // Absent in history written before the field existed. False is the
        // right reading of "we do not know": it lets a room joined by name
        // before this build still claim an unclaimed admin seat, which is the
        // migration those rooms need.
        viaInvite: (m['viaInvite'] as bool?) ?? false,
        adminOnly: (m['adminOnly'] as bool?) ?? false,
        shareHistory: (m['shareHistory'] as bool?) ?? false,
        keyEpoch: (m['keyEpoch'] as int?) ?? 0,
        keyRecord: switch (m['keyRecordHex']) {
          final String hex => _hexDecode(hex),
          _ => null,
        },
        oldKeys: [
          for (final old in (m['oldKeys'] as List?) ?? const <dynamic>[])
            if (old is Map)
              OldRoomKey(
                key: _hexDecode(old['keyHex'] as String),
                tag: _hexDecode(old['tagHex'] as String),
                retiredAt: DateTime.fromMillisecondsSinceEpoch(
                  old['retiredAtMs'] as int,
                ),
              ),
        ],
        keyOwedTo: _strings(m['keyOwedTo']),
        invited: _strings(m['invited']),
      );

  static Set<String> _strings(Object? raw) =>
      raw is List ? raw.whereType<String>().toSet() : const {};

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static String _hexOf(Uint8List bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static Uint8List _hexDecode(String hex) {
    if (hex.length.isOdd) return Uint8List(0);
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }
}

final channelControllerProvider =
    NotifierProvider<ChannelController, Map<String, Channel>>(
  ChannelController.new,
);
