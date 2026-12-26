/// Which neighbour leads to whom, learned by listening.
///
/// The first copy of a frame to arrive came by the quickest road, so the link
/// it arrived on is the way back to whoever sent it. A photo or a file for
/// that person then goes out on that one link instead of on every link of
/// every phone in between. Nothing is announced and no byte on the wire
/// changes; a build without this simply keeps flooding.
///
/// **Only for large frames, never for a text.** A text counts as delivered the
/// moment a neighbour took it, and no acknowledgement comes back across the
/// mesh, so a road that has since closed would lose it behind a tick that says
/// "delivered". A lost chunk is noticed: the receiver asks again
/// (`_checkStalledMedia`), and that request is a flooded frame of its own,
/// which teaches every phone on the way the new road.
///
/// **An origin is not proof.** The routing id is not authenticated for a phone
/// in the middle, so somebody in range can claim another person's and draw
/// their files to themselves. They get ciphertext, and the transfer stalls;
/// the next real frame from that person puts the road right.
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

  /// Origins are free to mint, so the table is bounded; oldest goes first.
  final int capacity;

  /// People walk. Past this the road is not believed and the frame floods.
  final Duration maxAge;

  final DateTime Function() _now;

  final LinkedHashMap<String, ({String link, DateTime at})> _roads =
      LinkedHashMap();

  int get size => _roads.length;

  /// A new frame from [origin] just arrived on [link].
  void learn(Uint8List origin, String link) {
    if (origin.every((b) => b == 0)) return;
    final key = TransportEnvelope.hashHex(origin);
    _roads
      ..remove(key)
      ..[key] = (link: link, at: _now());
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
