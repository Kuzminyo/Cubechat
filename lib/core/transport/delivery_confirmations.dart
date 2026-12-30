/// Who has said "it arrived", and what is still waiting to hear it.
///
/// Until 2026-12-30 a text was "delivered" the moment any phone nearby took it.
/// That phone is usually not the one it was written to: a neighbour with no way
/// on to the recipient took the frame, the bubble said "delivered", and nothing
/// sent it again or tried the internet. Now the phone it was written to answers
/// with a [ReadReceipt] of status [ReceiptStatus.delivered], and only that
/// moves the bubble from "sent" to "delivered".
///
/// The byte is not new. The receipt has carried a status since it was written
/// and every build decodes 0x01 and drops it, so a phone without this is not
/// disturbed. It never answers either, which is what [confirms] is for: until a
/// contact has answered once, silence says nothing about whether a message
/// arrived, and we do not ring their phone again or flood the mesh over it.
///
/// This file is the bookkeeping of both halves and touches no radio. The roads
/// are chosen in `messaging_service.dart`.
library;

import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'inner_payload.dart';

/// One text of ours that left this phone and that nobody has confirmed.
class UnconfirmedText {
  UnconfirmedText({
    required this.canonicalId,
    required this.messageId,
    required this.wireId,
    required this.frame,
    required this.mintedAt,
    required this.firstSentAt,
    this.onRelay = false,
    this.meshRetried = false,
    Set<String>? offeredTo,
  }) : offeredTo = offeredTo ?? <String>{};

  final String canonicalId;
  final String messageId;

  /// Hex of the transport msgId, the same on both phones.
  final String wireId;

  /// The sealed frame as it went out. Signed at [mintedAt], and a receiver
  /// refuses a signature over an hour old.
  Uint8List frame;
  DateTime mintedAt;

  final DateTime firstSentAt;

  /// A relay has it and will keep it for days; publishing again adds nothing.
  bool onRelay;

  /// The one early second try through the mesh has been spent.
  bool meshRetried;

  /// Neighbours, by public key, that were given [frame]. Each keeps it for an
  /// hour and drops a second copy, so giving it again is wasted air.
  final Set<String> offeredTo;

  Map<String, Object?> toRow() => {
        'peer': canonicalId,
        'id': messageId,
        'wire': wireId,
        'frame': frame,
        'minted': mintedAt.millisecondsSinceEpoch,
        'sent': firstSentAt.millisecondsSinceEpoch,
        'relay': onRelay,
        'again': meshRetried,
      };

  /// Null for a row this build cannot read. [offeredTo] is not kept: after a
  /// restart one spare copy per neighbour is cheaper than a stale list.
  static UnconfirmedText? fromRow(Map<dynamic, dynamic> row) {
    final peer = row['peer'];
    final id = row['id'];
    final wire = row['wire'];
    final frame = row['frame'];
    final minted = row['minted'];
    final sent = row['sent'];
    if (peer is! String ||
        id is! String ||
        wire is! String ||
        frame is! List<int> ||
        minted is! int ||
        sent is! int) {
      return null;
    }
    return UnconfirmedText(
      canonicalId: peer,
      messageId: id,
      wireId: wire,
      frame: Uint8List.fromList(frame),
      mintedAt: DateTime.fromMillisecondsSinceEpoch(minted),
      firstSentAt: DateTime.fromMillisecondsSinceEpoch(sent),
      onRelay: row['relay'] == true,
      meshRetried: row['again'] == true,
    );
  }
}

class DeliveryConfirmations {
  DeliveryConfirmations({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;

  // ------------------------------- our texts -------------------------------

  /// How long an unconfirmed text is worth handing over. Past it the bubble
  /// simply stays at "sent", which is the truth.
  static const Duration keepFor = Duration(days: 7);

  /// How long it goes on being flooded into the mesh once an hour. After a day
  /// it still goes to the recipient directly, or by a relay.
  static const Duration floodFor = Duration(hours: 24);

  /// Oldest first out. A phone that is offline for days in a crowd is the case
  /// that would grow it.
  static const int capacity = 300;

  final LinkedHashMap<String, UnconfirmedText> _waiting = LinkedHashMap();

  /// Contacts whose phone has answered at least once.
  final Set<String> _confirming = <String>{};

  /// Something here changed that has to survive a restart.
  void Function()? onChanged;

  /// These left the waiting list because their recipient answered, so any other
  /// copy held for sending can go too.
  void Function(Set<String> wireIds)? onSettled;

  bool confirms(String canonicalId) => _confirming.contains(canonicalId);

  UnconfirmedText? operator [](String wireId) => _waiting[wireId];

  int get waitingCount => _waiting.length;

  /// A copy, oldest first: every caller awaits while it walks.
  List<UnconfirmedText> get waiting {
    final oldest = _now().subtract(keepFor);
    _waiting.removeWhere((_, e) => e.firstSentAt.isBefore(oldest));
    return _waiting.values.toList();
  }

  void watch(UnconfirmedText text) {
    _waiting[text.wireId] = text;
    while (_waiting.length > capacity) {
      _waiting.remove(_waiting.keys.first);
    }
    onChanged?.call();
  }

  /// Nothing more to do for [wireId]: handed over, deleted, or given up on.
  void drop(String wireId) {
    if (_waiting.remove(wireId) != null) onChanged?.call();
  }

  /// [canonicalId] says these arrived. [delivered] when it said so in as many
  /// words — a read receipt proves arrival too, but an old build sends those,
  /// so it does not prove that this phone answers.
  ///
  /// Only texts written to that contact are settled: the ids come from them.
  void arrived(
    String canonicalId,
    Set<String> wireIds, {
    required bool delivered,
  }) {
    final learned = delivered && _confirming.add(canonicalId);
    var settled = false;
    for (final id in wireIds) {
      if (_waiting[id]?.canonicalId == canonicalId) {
        _waiting.remove(id);
        settled = true;
      }
    }
    onSettled?.call(wireIds);
    if (learned || settled) onChanged?.call();
  }

  // ------------------------------ their texts ------------------------------

  /// One text can reach us by several neighbours within seconds, and each copy
  /// asks the same question. Past this, a copy means our answer was lost.
  static const Duration answerAgainAfter = Duration(seconds: 20);

  /// Answers to one text. A captured frame played back near this phone would
  /// otherwise make it speak for as long as somebody liked.
  static const int maxAnswers = 4;

  static const int _answeredCapacity = 1024;

  final LinkedHashMap<String, ({String peer, DateTime at, int times})>
      _answered = LinkedHashMap();

  final Map<String, Set<String>> _owed = {};

  /// There is an answer to send.
  void Function()? onOwed;

  bool get owesAnything => _owed.isNotEmpty;

  /// A message from [canonicalId] is on this phone, now or already.
  void owe(String canonicalId, String wireId) {
    final now = _now();
    final before = _answered.remove(wireId);
    if (before != null &&
        (before.times >= maxAnswers ||
            now.difference(before.at) < answerAgainAfter)) {
      _answered[wireId] = before;
      return;
    }
    _answered[wireId] = (
      peer: canonicalId,
      at: now,
      times: (before?.times ?? 0) + 1,
    );
    while (_answered.length > _answeredCapacity) {
      _answered.remove(_answered.keys.first);
    }
    (_owed[canonicalId] ??= <String>{}).add(wireId);
    onOwed?.call();
  }

  /// A copy of a frame dropped as a duplicate before it was opened. If it is a
  /// text already answered, its sender did not hear the answer.
  void heardAgain(String wireId) {
    final before = _answered[wireId];
    if (before != null) owe(before.peer, wireId);
  }

  /// Everything owed, and nothing is owed any more.
  Map<String, Set<String>> takeOwed() {
    final out = {for (final e in _owed.entries) e.key: {...e.value}};
    _owed.clear();
    return out;
  }

  /// No road took these; they wait for the next one.
  void giveBack(String canonicalId, Iterable<String> wireIds) =>
      (_owed[canonicalId] ??= <String>{}).addAll(wireIds);

  // ------------------------------- both ways -------------------------------

  List<Map<String, Object?>> exportWaiting() =>
      [for (final e in _waiting.values) e.toRow()];

  List<String> exportConfirming() => _confirming.toList();

  /// What a restart left. Anything sent since launch is newer and stays.
  void restore({
    required Iterable<Map<dynamic, dynamic>> waiting,
    required Iterable<String> confirming,
  }) {
    _confirming.addAll(confirming);
    final since = Map.of(_waiting);
    _waiting.clear();
    for (final row in waiting) {
      final text = UnconfirmedText.fromRow(row);
      if (text != null) _waiting[text.wireId] = text;
    }
    _waiting.addAll(since);
  }

  void clear() {
    _waiting.clear();
    _confirming.clear();
    _answered.clear();
    _owed.clear();
  }
}

/// One per app: the transport sends and retries, the chat's inbound module
/// says what arrived and what was answered.
final deliveryConfirmationsProvider = Provider<DeliveryConfirmations>(
  (ref) => DeliveryConfirmations(),
);
