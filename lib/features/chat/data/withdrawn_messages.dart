import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import '../../../core/storage/hive_cipher.dart';
import '../../../core/storage/hive_init.dart';
import '../../../core/transport/peer_id.dart';
import '../models/message.dart';

/// Messages that must not come back, by transport id.
///
/// The store recognises a second copy of a message by the first one still
/// being there. Deleting it took that defence away, and since 2026-12-16 a
/// frame up to two weeks old is recognised as ours again — so anybody who had
/// kept the encrypted frame, a relay or a listener, could publish it a second
/// time and put a deleted message back into the chat (found 2026-12-22).
///
/// It also answers the order a relay hands mail over in, which is newest
/// first: a "delete for everyone" arrives *before* the text it is about, finds
/// nothing, and the text then lands and stays.
///
/// Two kinds of entry, and the difference is who may make them:
///
///  * an id this phone deleted itself, or removed at its author's request —
///    refused in every chat;
///  * an id an author withdrew before it was here — refused only in that chat
///    and only from that author, so nobody can keep somebody else's message
///    out by naming its id first.
///
/// Kept a little longer than a frame can still be recognised
/// ([PeerId.maxMailAge]); past that there is nothing to remember it for.
class WithdrawnMessages {
  static const Duration keepFor = Duration(days: 17);

  /// Bounds what a contact can make this phone remember by withdrawing
  /// messages that never existed. Ours are not capped: there are as many as
  /// were really deleted in [keepFor].
  static const int maxAwaited = 2000;

  /// A NUL, for the reason `MessageStore` uses one: a room's name is whatever
  /// somebody typed. Built rather than written, so the byte is not in the file.
  static final String _sep = String.fromCharCode(0);

  final Map<String, int> _at = <String, int>{};
  Box<dynamic>? _box;

  @visibleForTesting
  int get length => _at.length;

  Future<void> load() async {
    final box = await hiveCipherProvider
        .openEncryptedBox<dynamic>(HiveBoxes.withdrawnMessages);
    // Anything noted while the box was opening.
    final early = Map<String, int>.of(_at);
    final cutoff = DateTime.now().subtract(keepFor).millisecondsSinceEpoch;
    final old = <dynamic>[];
    for (final dynamic key in box.keys) {
      final dynamic at = box.get(key);
      if (key is! String || at is! int || at < cutoff) {
        old.add(key);
      } else {
        _at.putIfAbsent(key, () => at);
      }
    }
    _box = box;
    if (early.isNotEmpty) await box.putAll(early);
    if (old.isNotEmpty) await box.deleteAll(old);
  }

  static String _awaitedKey(String chatId, String author, String wireId) =>
      '$chatId$_sep$author$_sep$wireId';

  /// Who a message is from, as an entry names them: ourselves, a room's
  /// author, or — in a chat with one person — simply the other side.
  static String _authorOf({required bool mine, required String? authorId}) =>
      mine ? 'me' : (authorId ?? '');

  bool refuses(String chatId, Message message) {
    final wireId = message.wireId;
    if (wireId == null || _at.isEmpty) return false;
    return _at.containsKey(wireId) ||
        _at.containsKey(
          _awaitedKey(
            chatId,
            _authorOf(mine: message.isMine, authorId: message.authorId),
            wireId,
          ),
        );
  }

  /// [messages] are gone from this phone. Those too old to be delivered again
  /// are left out.
  void noteGone(Iterable<Message> messages) {
    final now = DateTime.now();
    _put(<String, int>{
      for (final m in messages)
        if (m.wireId case final wireId?)
          if (now.difference(m.sentAt) < keepFor)
            wireId: now.millisecondsSinceEpoch,
    });
  }

  /// Its author took [wireId] back and it is not here yet.
  void noteAwaited(
    String chatId,
    String wireId, {
    required bool mine,
    required String? authorId,
  }) {
    // A second copy of a delete that has already done its work.
    if (_at.containsKey(wireId)) return;
    final key = _awaitedKey(
      chatId,
      _authorOf(mine: mine, authorId: authorId),
      wireId,
    );
    if (_at.containsKey(key)) return;
    final awaited = [
      for (final k in _at.keys)
        if (k.contains(_sep)) k,
    ];
    if (awaited.length >= maxAwaited) {
      // Insertion order is age.
      _at.remove(awaited.first);
      _quietly((box) => box.delete(awaited.first));
    }
    _put({key: DateTime.now().millisecondsSinceEpoch});
  }

  /// An undone delete: the message is wanted again.
  void forget(String? wireId) {
    if (wireId == null || _at.remove(wireId) == null) return;
    _quietly((box) => box.delete(wireId));
  }

  Future<void> clear() async {
    _at.clear();
    try {
      await _box?.clear();
    } catch (e) {
      // Part of the Emergency Wipe, which must reach its next step.
      debugPrint('withdrawn messages clear failed: $e');
    }
  }

  void _put(Map<String, int> entries) {
    if (entries.isEmpty) return;
    _at.addAll(entries);
    _quietly((box) => box.putAll(entries));
  }

  void _quietly(Future<void> Function(Box<dynamic> box) write) {
    final box = _box;
    if (box == null) return;
    unawaited(
      write(box).catchError((Object e) {
        debugPrint('withdrawn messages write failed: $e');
      }),
    );
  }
}
