/// Which neighbour leads to whom, learned by listening.
///
/// The first copy of a frame to arrive came by the quickest road, so the link
/// it arrived on is the way back to whoever wrote it. The phone that sends a
/// file to that person puts the chunks on that one link instead of on every
/// link it holds. Nothing is announced and no byte on the wire changes; a build
/// without this simply keeps flooding.
///
/// **Only for the chunks of a file, and only from the phone that sends it.** A
/// lost file chunk is noticed: the receiver asks again (`_checkStalledMedia`),
/// and that request is a flooded, signed frame that brings the new road with
/// it. Nothing else is asked for again. A text, a photo or a voice note counts
/// as delivered the moment a neighbour took it, and no acknowledgement comes
/// back across the mesh, so a road that has since closed would lose it behind a
/// tick that says "delivered". The phones in between flood every private frame,
/// because they cannot tell a file from a photo. Build 1230 went by size and
/// had them all take the road (reverted 2026-12-28).
///
/// **A road is learned from proof, not from an envelope.** The routing id is a
/// plain field anybody in range can write, and an envelope does not say when it
/// was written: a phone that carried a message for forty minutes hands it over
/// as if it were new. So a road comes only from a frame this phone opened,
/// signed by the key already on file for its sender, and it is dated by the
/// time inside that signature.
library;

import 'dart:collection';
import 'dart:typed_data';

import 'envelope.dart';

class MeshRoutes {
  MeshRoutes({
    this.capacity = 512,
    this.maxAge = const Duration(minutes: 5),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// One entry per contact and hour, since routing ids rotate; oldest goes
  /// first.
  final int capacity;

  /// People walk. Past this the road is not believed and the frame floods.
  final Duration maxAge;

  final DateTime Function() _now;

  final LinkedHashMap<String, ({String link, DateTime at})> _roads =
      LinkedHashMap();

  int get size => _roads.length;

  /// A frame that [origin] provably wrote at [sentAt] just arrived on [link].
  ///
  /// Mail that was carried around teaches nothing once it is older than
  /// [maxAge], and never replaces what a newer frame has said.
  void learn(Uint8List origin, String link, {required DateTime sentAt}) {
    if (origin.every((b) => b == 0)) return;
    final now = _now();
    // The sender's clock may run ahead of ours; the road cannot.
    final at = sentAt.isAfter(now) ? now : sentAt;
    if (now.difference(at) > maxAge) return;
    final key = TransportEnvelope.hashHex(origin);
    final known = _roads[key];
    if (known != null && known.at.isAfter(at)) return;
    _roads
      ..remove(key)
      ..[key] = (link: link, at: at);
    while (_roads.length > capacity) {
      _roads.remove(_roads.keys.first);
    }
  }

  /// The link that leads to [dest], or null when no fresh road is known.
  String? towards(Uint8List dest) {
    final key = TransportEnvelope.hashHex(dest);
    final road = _roads[key];
    if (road == null) return null;
    if (_now().difference(road.at).abs() > maxAge) {
      _roads.remove(key);
      return null;
    }
    return road.link;
  }

  /// The road to [dest] turned out to be closed.
  void forget(Uint8List dest) => _roads.remove(TransportEnvelope.hashHex(dest));
}
