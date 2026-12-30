import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/channel.dart';

/// The rooms this phone is in, with their keys — what the transport needs to
/// open a room frame and to send one. Exactly the members it calls;
/// `ChannelController` implements it.
abstract interface class ChannelDirectory {
  /// The room called [name] (normalised), or null if we are not in it.
  Channel? byName(String name);

  /// The room whose 8-byte frame tag is [tag] and the key that opens the frame,
  /// or null — the lookup every room frame on the air costs. [current] is false
  /// for a key the room has since changed.
  ({Channel channel, Uint8List key, bool current})? keyForTag(Uint8List tag);

  /// Every room this phone is in.
  Iterable<Channel> get joined;

  /// Moves [name] to [key]. What was the key stays readable for a while; a
  /// comments room, whose key follows from this one, moves with it.
  Future<Channel?> changeKey(
    String name, {
    required Uint8List key,
    int? epoch,
    Uint8List? record,
    Set<String> owedTo,
  });

  /// [memberId] has been heard using the room's present key.
  Future<void> keyReached(String name, String memberId);

  /// This phone handed the room's key to [memberId].
  Future<void> noteInvited(String name, String memberId);

  /// Whether [name] is the comments room of a channel we are in, with the key
  /// that follows from that channel's.
  Future<bool> followsAnotherKey(String name);

  /// Joins [rawName] under a key handed to us (an invite), not a password.
  Future<Channel> joinWithKey(String rawName, Uint8List key);

  /// Joins the community room of [channelName], if it has one.
  Future<Channel?> joinCommunity(String channelName, {required bool asAdmin});

  Future<void> leave(String name);

  Future<void> setAdminOnly(String name, bool value);
}

/// Bound in `lib/app/bindings.dart`; see [ChannelDirectory].
final channelDirectoryProvider = Provider<ChannelDirectory>(
  (ref) => throw UnimplementedError(
    'channelDirectoryProvider is bound in lib/app/bindings.dart; build the '
    'ProviderContainer with appBindings',
  ),
);
