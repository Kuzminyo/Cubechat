import 'dart:async';

/// BLE addresses that advertised the cubechat service UUID, were connected
/// to, and turned out to have no cubechat service in their GATT table.
///
/// The scanner lists a device on its advertisement alone, and the
/// advertisement cannot say what the GATT table holds. The 1220 log that
/// prompted this had `7E:49:D0:D8:7B:7B` listed as a second "Anonymous" beside
/// the one real peer in the room: every connect to it found 9 services and not
/// ours, and it stayed on the Nearby list for the whole run — tapped four
/// times, each a red toast. A verdict that needs a connection to reach is
/// remembered here, so the scanner can drop the row and not bring it back.
///
/// Held for [holdFor], not for ever: an Android phone moves to a new private
/// address about every 15 minutes, so the verdict is about one address and
/// is worth nothing past that, while a device with a fixed address is simply
/// probed again once — one connect, a few seconds of radio, every 15 minutes.
///
/// A singleton because the two halves that need it, `BleGattClient` (who
/// learns the verdict) and `BleScanner` (who lists devices), are built in
/// different places and neither owns the other.
class ForeignAddresses {
  ForeignAddresses({DateTime Function()? now}) : _clock = now ?? DateTime.now;

  static final ForeignAddresses instance = ForeignAddresses();

  static const Duration holdFor = Duration(minutes: 15);

  /// A room full of gadgets is a few dozen; this only stops a pathological
  /// environment from growing the map without bound.
  static const int maxHeld = 256;

  final DateTime Function() _clock;
  final _marked = <String, DateTime>{};
  final _changes = StreamController<String>.broadcast(sync: true);

  /// Each address as it is marked.
  Stream<String> get marked => _changes.stream;

  void mark(String address) {
    final key = address.toUpperCase();
    _prune();
    if (_marked.length >= maxHeld) _marked.remove(_marked.keys.first);
    _marked[key] = _clock();
    _changes.add(key);
  }

  bool isForeign(String address) {
    final at = _marked[address.toUpperCase()];
    if (at == null) return false;
    if (_clock().difference(at) < holdFor) return true;
    _marked.remove(address.toUpperCase());
    return false;
  }

  void _prune() {
    final now = _clock();
    _marked.removeWhere((_, at) => now.difference(at) >= holdFor);
  }

  /// Tests only.
  void debugClear() => _marked.clear();
}
