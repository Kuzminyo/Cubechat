import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ble/ble_peripheral.dart';
import '../../../core/ble/ble_permissions.dart';
import '../../../core/ble/ble_scanner.dart';
import '../../../core/crypto/identity_service.dart';
import '../../../core/identity/anon_name.dart';
import '../../../core/identity/avatar_controller.dart';
import '../../airdrop/presentation/airdrop_navigation.dart';
import '../../profile/data/privacy_settings_controller.dart';
import '../../../core/identity/nickname_controller.dart';
import '../../../core/transport/chat_session.dart';
import '../../../core/transport/chat_session_manager.dart';
import '../../../core/transport/messaging_service.dart';
import '../../../core/util/debug_log.dart';
import '../../../core/util/app_lifecycle.dart';
import '../../../core/util/platform_info.dart';
import '../../../core/transport/peer_id.dart';
import '../../radio/data/radio_reach.dart';
import '../../radio/models/radio_channel.dart';
import '../models/discovered_peer.dart';
import '../models/known_peer.dart';
import 'known_peers_controller.dart';
import 'peripheral_controller.dart';
import '../../profile/data/discovery_settings_controller.dart';

/// All the things that can be wrong with BLE on the current device.
enum PeerDiscoveryStatus {
  /// Initial state before we've checked anything.
  idle,

  /// Platform doesn't ship BLE (e.g. iOS Simulator, Windows in dev).
  unsupported,

  /// User has not yet been asked for permission.
  permissionsUnknown,

  /// User actively denied permissions.
  permissionsDenied,

  /// User permanently denied — only Settings can unstick.
  permissionsPermanentlyDenied,

  /// Bluetooth radio is off / unauthorized / unavailable.
  adapterOff,

  /// The user switched the mesh off. Distinct from [adapterOff], which is the
  /// phone's own Bluetooth being unavailable — this one is a deliberate choice
  /// and the screen says so differently.
  meshOff,

  /// Actively scanning.
  scanning,
}

@immutable
class PeerDiscoveryState {
  const PeerDiscoveryState({
    required this.status,
    required this.peers,
  });

  final PeerDiscoveryStatus status;
  final List<DiscoveredPeer> peers;

  PeerDiscoveryState copyWith({
    PeerDiscoveryStatus? status,
    List<DiscoveredPeer>? peers,
  }) {
    return PeerDiscoveryState(
      status: status ?? this.status,
      peers: peers ?? this.peers,
    );
  }

  static const initial = PeerDiscoveryState(
    status: PeerDiscoveryStatus.idle,
    peers: [],
  );
}

final blePermissionsProvider =
    Provider<BlePermissions>((_) => const BlePermissions());

final bleScannerProvider = Provider<BleScanner>((ref) {
  final scanner = BleScanner();
  ref.onDispose(() => unawaited(scanner.dispose()));
  return scanner;
});

final peerDiscoveryControllerProvider =
    NotifierProvider<PeerDiscoveryController, PeerDiscoveryState>(
  PeerDiscoveryController.new,
);

class PeerDiscoveryController extends Notifier<PeerDiscoveryState> {
  StreamSubscription<List<DiscoveredPeer>>? _peerSub;
  StreamSubscription<BluetoothAdapterState>? _adapterSub;
  bool _nicknameWatched = false;
  bool _proximityWatched = false;

  /// Tail of the serialized advertise transitions — see [_serializeAdvertise].
  Future<void>? _advertiseChain;

  @override
  PeerDiscoveryState build() {
    ref.onDispose(_disposeSubscriptions);
    return PeerDiscoveryState.initial;
  }

  /// Top-level entry point. Idempotent — safe to call from initState every time
  /// the Peers screen is built.
  Future<void> start() async {
    // Eagerly construct the messaging service so its peripheral-event
    // subscription is up before we start advertising.
    ref.read(messagingServiceProvider);

    // The radio switch, checked here because this is the one door every path
    // into scanning and advertising goes through — the Nearby screen, the
    // lifecycle policy, a retune after coming back to the foreground. Anything
    // that turned the mesh on somewhere else would quietly undo the setting.
    // Read the switch off disk before believing it. The defaults are on, and
    // this runs at launch — so without the wait, a phone that had the mesh
    // turned off started scanning anyway and only stopped if somebody went and
    // toggled it again.
    await ref.read(discoverySettingsProvider.notifier).loaded;
    if (!ref.read(discoverySettingsProvider).meshEnabled) {
      state =
          state.copyWith(status: PeerDiscoveryStatus.meshOff, peers: const []);
      return;
    }

    final scanner = ref.read(bleScannerProvider);
    // Scan hard only when it buys something: while someone is actually watching
    // the Nearby list fill in, or while we're still chasing a handover we only
    // just failed to make. Everything else runs at the idle cadence — see
    // BleConstants.
    //
    // Deliberately isWatchingNearby, not isForeground: the app being open was
    // true on every screen, so reading a conversation for ten minutes pinned the
    // Android radio at the active 71% duty cycle to keep a radar fresh that
    // nobody was looking at. Idle still surfaces a peer inside ~30 s, which is
    // the same trade the iOS cadence already makes at a third of the duty.
    //
    // Deliberately hasFreshPendingDelivery, not hasPendingDelivery: the latter
    // stays true for the buffer's full one-hour TTL, so one undeliverable
    // message used to hold the radio at the active cadence for an hour.
    scanner.shouldScanActively = () =>
        (AppLifecycle.instance.isForeground &&
            AppLifecycle.instance.isWatchingNearby) ||
        ref.read(messagingServiceProvider).hasFreshPendingDelivery;
    // The scanner outlives this controller, and the closure above holds `ref`
    // — so a scan tick arriving after disposal read from a torn-down container
    // and threw. Hand the callback back when we go.
    ref.onDispose(() => scanner.shouldScanActively = null);

    // The bump gesture needs RSSI that tracks the last second, which only the
    // proximity cadence gives — and only while someone is actually on the
    // AirDrop page trying to bump, so it doesn't run the rest of the time.
    // See BleConstants' proximity-cadence comment for why this is affordable.
    //
    // Guarded like _watchNickname below: start() is idempotent and runs on
    // every launch, PeersScreen init, manual refresh and mesh-toggle-on, so
    // without the flag each call stacked another ref.listen + onDispose pair
    // on the same provider.
    if (!_proximityWatched) {
      _proximityWatched = true;
      final advertiser = ref.read(blePeripheralProvider);
      ref.listen<bool>(airdropPageOnScreenProvider, (_, on) {
        unawaited(scanner.setProximity(on));
        _setAdvertiseFast(advertiser, on);
      });
      // Leaving with proximity still on would pin the radio to its heaviest
      // cadence for good — the page can't turn it back off once this
      // controller is gone.
      ref.onDispose(() {
        unawaited(scanner.setProximity(false));
        _setAdvertiseFast(advertiser, false);
      });
    }

    // Before every bail-out below, because a rename is not a Bluetooth event.
    // This used to be wired inside _bootPeripheral, which is reached only after
    // the four early returns that follow — so on a phone that denied the
    // Bluetooth permission, or has no BLE at all, the listener was never
    // registered and renaming yourself called announceNow() never. Those are
    // exactly the phones that live on the relay, where announceNow() is the
    // *only* thing that pushes a new name: contacts kept showing the old one
    // until one side reinstalled. Registering costs nothing when BLE is fine.
    _watchNickname();

    // Web/desktop don't have meaningful BLE peripheral support yet, and
    // central support varies. Bail with a clear status.
    if (!PlatformInfo.isMobile) {
      state = state.copyWith(status: PeerDiscoveryStatus.unsupported);
      return;
    }

    if (!await scanner.isSupported) {
      state = state.copyWith(status: PeerDiscoveryStatus.unsupported);
      return;
    }

    final perms = ref.read(blePermissionsProvider);
    final current = await perms.check();
    if (current != BlePermissionState.granted &&
        current != BlePermissionState.notApplicable) {
      state = state.copyWith(status: PeerDiscoveryStatus.permissionsUnknown);
      return;
    }

    await _wireStreams();
    final adapter = await FlutterBluePlus.adapterState.first;
    if (adapter != BluetoothAdapterState.on) {
      state = state.copyWith(status: PeerDiscoveryStatus.adapterOff);
      // Still start the scanner — it parks itself until the adapter comes up.
    } else {
      state = state.copyWith(status: PeerDiscoveryStatus.scanning);
    }

    if (!scanner.isRunning) {
      await scanner.start();
    }

    // Bring up the peripheral side too so other devices can find us.
    // Pulled into a microtask so a failure here doesn't block the scanner UI.
    unawaited(_bootPeripheral());
  }

  /// Ask the scanner to re-pick its scan cadence immediately — called when the
  /// app returns to the foreground, so discovery doesn't stay at the idle
  /// cadence for the remainder of a window the user is now watching.
  Future<void> retuneScan() => ref.read(bleScannerProvider).retune();

  Future<void> _bootPeripheral() async {
    // (The nickname watch is registered by the caller, ahead of every bail-out
    // — a start that fails, or never happens, still has to pick up a rename.)
    await _serializeAdvertise(() async {
      final peripheral = ref.read(peripheralControllerProvider.notifier);
      await peripheral.start(peerName: await _advertiseName());
    }, what: 'peripheral boot');
  }

  /// Re-advertise under the new name when the user renames themselves.
  /// The advertised name is baked into the GATT service at start(), so without
  /// this a rename only reached peers through mesh announcements — their Nearby
  /// list kept showing the old name until the app was restarted.
  void _watchNickname() {
    if (_nicknameWatched) return;
    _nicknameWatched = true;
    ref.listen<String>(nicknameControllerProvider, (prev, next) {
      if (prev == next) return;
      unawaited(_readvertise());
      // Re-advertising only fixes the name in scan results — peers we are
      // already linked to learn a rename from a mesh announcement. That used to
      // ride the 60 s heartbeat; the heartbeat is now minutes apart, so the
      // rename is pushed on the spot instead of waiting for it.
      unawaited(ref.read(messagingServiceProvider).announceNow());
    });

    // The picture needs the same push, for the same reason and one more.
    //
    // The announcement carries a digest of it, and nothing was re-announcing
    // when that digest changed — so a new picture only reached contacts on the
    // next heartbeat, and *removing* one never reached them at all: the
    // announcement that says "no picture" is the only thing that tells the
    // other side to drop what it cached, and it was never sent. A tester
    // cleared their avatar and watched it stay on the other phone.
    ref.listen<Uint8List?>(avatarProvider, (prev, next) {
      // Bytes, not identity: the controller replaces the whole image on every
      // change, and an identical picture re-picked is not worth an announce.
      if (_sameBytes(prev, next)) return;
      unawaited(ref.read(messagingServiceProvider).announceNow());
    });

    // Flipping the last-seen switch used to change what the beacon said, so it
    // had to be re-sent at once. It no longer does — the switch hides times,
    // not whether somebody is in the app — but the re-announcement is kept: it
    // costs one beacon on a deliberate settings change, and it repairs the
    // contacts still holding the "offline" this phone insisted on for as long
    // as the switch was off, without waiting out a heartbeat.
    ref.listen<PrivacySettings>(privacySettingsProvider, (prev, next) {
      if (prev?.shareLastSeen == next.shareLastSeen) return;
      unawaited(
        ref.read(messagingServiceProvider).announcePresence(online: true),
      );
    });
  }

  static bool _sameBytes(Uint8List? a, Uint8List? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<void> _readvertise() => _serializeAdvertise(() async {
        final peripheral = ref.read(peripheralControllerProvider.notifier);
        final name = await _advertiseName();
        // Advertising has to go down and back up for the name to change; the
        // native side reads it once at start.
        await peripheral.stop();
        await peripheral.start(peerName: name);
      }, what: 're-advertise after rename');

  /// The other half of the proximity cadence: the scan on *their* phone can
  /// only count the advertisements we send. Android only — see
  /// [BlePeripheral.setAdvertiseFast].
  static void _setAdvertiseFast(BlePeripheral advertiser, bool on) {
    if (!PlatformInfo.isAndroid) return;
    try {
      unawaited(advertiser.setAdvertiseFast(fast: on));
    } catch (e) {
      DebugLog.instance.log('BLE-SCAN', 'fast advertising unavailable: $e');
    }
  }

  /// Run advertise transitions one at a time.
  ///
  /// Each is a stop/start pair, and PeripheralController drops a start that
  /// arrives while another is in flight. Two renames in quick succession could
  /// therefore interleave into stop → stop → start(dropped) and leave the radio
  /// silent. Chaining them keeps the last rename the one that wins.
  Future<void> _serializeAdvertise(
    Future<void> Function() action, {
    required String what,
  }) {
    final next = (_advertiseChain ?? Future<void>.value()).then((_) async {
      try {
        await action();
      } catch (e, st) {
        debugPrint('$what failed: $e\n$st');
      }
    });
    _advertiseChain = next;
    return next;
  }

  /// Advertise the user's chosen nickname so other phones see something
  /// meaningful in their Nearby list instead of 'Android' / 'iPhone'.
  ///
  /// The advertised name is also the scanner's dedup key (it survives
  /// Android BLE MAC rotation, unlike the address). So the default name
  /// gets a short, stable per-identity suffix — otherwise two phones that
  /// never set a nickname would both advertise "Android" and the scanner
  /// would collapse them into a single Nearby entry.
  Future<String> _advertiseName() async {
    // The stored nickname loads asynchronously and the provider reads back the
    // default until it lands. Advertising is a once-per-start decision, so
    // reading it early pinned us to "Anonymous <tag>" for the whole session.
    await ref.read(nicknameControllerProvider.notifier).loaded;
    final nickname = ref.read(nicknameControllerProvider);
    if (nickname != NicknameController.defaultNickname) return nickname;
    // Default identity: advertise 'Anonymous <tag>' — anonymous by design,
    // and NOT 'Android'/'iPhone' or the OS device name. The tag matches
    // what a peer's Chats entry derives from our pubkey, so Nearby and
    // Chats agree on the label.
    const base = NicknameController.defaultNickname;
    final suffix = await _identitySuffix();
    return suffix == null ? base : '$base $suffix';
  }

  /// 4 hex chars derived from our identity pubkey — the [anonTag]. Stable
  /// across restarts and identical to what a peer computes from our pubkey
  /// hex, so the anonymous label matches between our advertisement and their
  /// Chats list.
  Future<String?> _identitySuffix() async {
    try {
      final id = await ref.read(identityProvider.future);
      final hex =
          id.publicKey.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      return anonTag(hex);
    } catch (_) {
      return null;
    }
  }

  Future<void> requestPermissions() async {
    final perms = ref.read(blePermissionsProvider);
    final result = await perms.request();
    switch (result) {
      case BlePermissionState.granted:
      case BlePermissionState.notApplicable:
        await start();
      case BlePermissionState.denied:
        state = state.copyWith(status: PeerDiscoveryStatus.permissionsDenied);
      case BlePermissionState.permanentlyDenied:
        state = state.copyWith(
          status: PeerDiscoveryStatus.permissionsPermanentlyDenied,
        );
    }
  }

  Future<void> openSettings() =>
      ref.read(blePermissionsProvider).openSettings();

  Future<void> stop() async {
    await ref.read(bleScannerProvider).stop();
    _disposeSubscriptions();
    state = state.copyWith(status: PeerDiscoveryStatus.idle, peers: const []);
  }

  /// Take the radio fully down — scanning *and* advertising.
  ///
  /// [stop] only parks the scanner, which is the right thing when the Peers
  /// screen goes away but the app is still meant to be reachable. This is the
  /// stronger version, for when the user has asked us not to run in the
  /// background at all.
  ///
  /// Only iOS needs it. On Android "keep running in the background" is a
  /// foreground service: switching it off lets the OS suspend us, and the radio
  /// stops as a consequence. iOS has no equivalent — UIBackgroundModes
  /// (bluetooth-central/peripheral) keeps the process alive indefinitely
  /// whether the user wants it or not, so the preference has to be enforced
  /// here in Dart or it means nothing at all.
  ///
  /// Advertising goes through the same chain as every other transition so a
  /// suspend can't interleave with an in-flight re-advertise and leave the
  /// radio in a state neither of them intended.
  Future<void> suspend() async {
    await ref.read(bleScannerProvider).stop();
    await _serializeAdvertise(
      () => ref.read(peripheralControllerProvider.notifier).stop(),
      what: 'suspend advertising',
    );
    _disposeSubscriptions();
    // Say *why* it stopped, not merely that it did.
    //
    // This answered `idle`, and the Nearby screen draws `idle` with the very
    // same searching radar it draws `scanning` with — so switching the mesh
    // off left the screen announcing that it was looking for people while the
    // radio was demonstrably off. The status is all that screen has to go on,
    // and it was being handed the one word that cannot tell "between scan
    // windows" from "switched off".
    final meshOff = !ref.read(discoverySettingsProvider).meshEnabled;
    state = state.copyWith(
      status: meshOff ? PeerDiscoveryStatus.meshOff : PeerDiscoveryStatus.idle,
      peers: const [],
    );
  }

  /// The scanner's last snapshot, before resolution — kept so a handshake
  /// finishing can re-resolve the list without waiting for the next scan
  /// emission, which at the idle cadence can be half a minute away.
  List<DiscoveredPeer> _lastScan = const [];

  /// [handshakeIdentities] as last applied, so a session map that changed in
  /// some other way (a touch, a status flip) does not re-resolve the list.
  Map<String, String> _lastHandshakes = const {};
  bool _sessionsWatched = false;

  /// Address → pubkey for every link whose handshake is done.
  Map<String, String> _handshakes() => handshakeIdentities(
        ref.read(chatSessionManagerProvider).values,
      );

  /// Bumped per [_publish]; a resolution that finishes after a newer one
  /// started is dropped rather than painting an older list over it.
  int _publishGeneration = 0;

  Future<void> _publish(List<DiscoveredPeer> peers) async {
    final generation = ++_publishGeneration;
    _lastScan = peers;
    _lastHandshakes = _handshakes();
    final resolved = await _resolveContacts(peers);
    if (generation != _publishGeneration) return;
    state = state.copyWith(peers: resolved);
    _maybeAutoConnect(resolved);
    _maybeRadioConnect(resolved);
  }

  Future<void> _wireStreams() async {
    final scanner = ref.read(bleScannerProvider);
    await _peerSub?.cancel();
    _peerSub = scanner.peers.listen(_publish);
    if (!_sessionsWatched) {
      _sessionsWatched = true;
      ref.listen<Map<String, ChatSession>>(chatSessionManagerProvider, (_, __) {
        if (_peerSub == null || _lastScan.isEmpty) return;
        if (mapEquals(_handshakes(), _lastHandshakes)) return;
        unawaited(_publish(_lastScan));
      });
      // The name a row shows comes from the roster, and the roster learns it
      // after the handshake, not with it: a completed handshake first files
      // the peer under the row's own label — "Anonymous" — and their signed
      // announce puts the real name back some 70 ms later (1223 log). Without
      // this the row kept the first answer until the next scan emission,
      // which at the idle cadence is whenever the user pulls to refresh.
      ref.listen<Map<String, KnownPeer>>(knownPeersControllerProvider, (_, __) {
        if (_peerSub == null || _lastScan.isEmpty) return;
        final roster = ref.read(knownPeersControllerProvider);
        if (!namesOutOfDate(state.peers, (h) => _rosterNameOf(roster, h))) {
          return;
        }
        unawaited(_publish(_lastScan));
      });
    }
    await _adapterSub?.cancel();
    _adapterSub = scanner.adapterState.listen((s) {
      if (s == BluetoothAdapterState.on) {
        if (state.status == PeerDiscoveryStatus.adapterOff ||
            state.status == PeerDiscoveryStatus.idle) {
          state = state.copyWith(status: PeerDiscoveryStatus.scanning);
        }
      } else {
        state = state.copyWith(status: PeerDiscoveryStatus.adapterOff);
      }
    });
  }

  /// Turn advertised rotating ids into the contacts behind them.
  ///
  /// This is what BLE could never tell us before: an advertisement carries a
  /// service UUID and a rotating hardware address, and a peer's identity only
  /// emerged *after* a handshake. Now a device that advertises its rotating id
  /// can be recognised by anyone holding the key it derives from — so a contact
  /// shows up under their own name, and we can address an IK opener at them
  /// instead of falling back to XX and asking them to reveal a key we already
  /// have.
  ///
  /// A stranger's id resolves to nothing and they stay anonymous, which is the
  /// half of the property that matters.
  Future<List<DiscoveredPeer>> _resolveContacts(
    List<DiscoveredPeer> scanned,
  ) async {
    final roster = ref.read(knownPeersControllerProvider);
    // First what a finished handshake already proved. A phone whose rotating
    // id we never heard (it rides in the scan response, which a scan can miss
    // for a whole window) was otherwise "Anonymous" even with a session up:
    // in the 1220 log ti.vik, a contact with 904 messages, stayed anonymous
    // after a completed XX handshake on 75:86:DC:59:37:CF.
    final peers = oneRowPerContact(
      resolveByHandshake(
        scanned,
        _lastHandshakes,
        nameOf: (hex) => _rosterNameOf(roster, hex),
      ),
    );
    if (peers.every((p) => p.rotatingId == null)) return peers;
    if (roster.isEmpty) return peers;

    final pubkeys = <Uint8List>[];
    for (final p in roster.values) {
      try {
        pubkeys.add(_hexDecode(p.pubkeyHex));
      } catch (_) {
        // malformed roster entry — skip
      }
    }

    final out = <DiscoveredPeer>[];
    for (final peer in peers) {
      final id = peer.rotatingId;
      if (id == null || peer.resolvedPubkeyHex != null) {
        out.add(peer);
        continue;
      }
      Uint8List? match;
      try {
        match = await _peerIds.lookup(
          _hexDecode(id),
          rosterToken: roster,
          pubkeys: pubkeys,
        );
      } catch (_) {
        match = null;
      }
      if (match == null) {
        DebugLog.instance.log(
          'BLE-SCAN',
          'id $id matches nobody in the roster (${roster.length} contacts) '
              '— stranger, or their epoch is out of our window',
        );
        out.add(peer);
        continue;
      }
      final hex = PeerId.hex(match);
      DebugLog.instance.log('BLE-SCAN', 'id $id resolved to $hex — IK is on');
      out.add(peer.copyWith(
        resolvedPubkeyHex: hex,
        // A recognised contact is shown under the name we already know them
        // by, not the meaningless id they broadcast.
        advertisedName: roster[hex]?.displayName,
      ));
    }
    return oneRowPerContact(out);
  }

  static String? _rosterNameOf(Map<String, KnownPeer> roster, String hex) {
    final direct = roster[hex];
    if (direct != null) return direct.displayName;
    for (final p in roster.values) {
      if (p.pubkeyHex == hex) return p.displayName;
    }
    return null;
  }

  /// The BLE address [pubkeyHex] is answering on right now, or null if we have
  /// not seen them this scan.
  ///
  /// Identity, not name. The other way of asking this — match the *advertised*
  /// name — cannot work any more: a cubechat build broadcasts a rotating id and
  /// no name at all, so every peer answers to the anonymous default. Asked with
  /// a contact's display name it matched nobody, and asked with the default it
  /// would match whichever stranger was closest.
  ///
  /// Freshest sighting wins, because an address the peer has rotated away from
  /// is still in the list until it goes stale, and connecting to it costs the
  /// full connect timeout before anything else can be tried.
  String? addressOf(String pubkeyHex) {
    DiscoveredPeer? best;
    for (final peer in state.peers) {
      if (peer.resolvedPubkeyHex != pubkeyHex) continue;
      if (best == null || peer.lastSeen.isAfter(best.lastSeen)) best = peer;
    }
    return best?.id;
  }

  /// Wait for [pubkeyHex] to be seen on an address, up to [timeout].
  ///
  /// Only a sighting from after this call counts: the list still holds the
  /// address they have just rotated away from, which is the one that failed.
  Future<String?> awaitAddressOf(
    String pubkeyHex, {
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final since = DateTime.now();
    final deadline = since.add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      for (final peer in state.peers) {
        if (peer.resolvedPubkeyHex == pubkeyHex &&
            peer.lastSeen.isAfter(since)) {
          return peer.id;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return null;
  }

  /// Reverse index over the roster, shared across scan emissions so a busy
  /// window does not re-hash every contact for every advertisement.
  final PeerIdIndex _peerIds = PeerIdIndex();

  static Uint8List _hexDecode(String hex) {
    if (hex.length.isOdd) throw const FormatException('odd-length hex');
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  // ---- opportunistic auto-connect (store-and-forward delivery) ----

  /// Per-MAC cooldown so we don't hammer the same advertiser with connect
  /// attempts every scan tick.
  final Map<String, DateTime> _autoAttempts = {};
  static const _autoCooldown = Duration(seconds: 25);
  static const _maxAutoPerTick = 2;

  /// When we're holding messages for someone who's offline, auto-connect to
  /// any peer the scanner turns up — a handshake completes the link, which
  /// flushes the store-and-forward buffer (so a message sent while the
  /// recipient's Bluetooth was off is delivered the moment they switch it
  /// back on and we see them).
  ///
  /// Bounded by [BleConstants.pendingDeliveryChase] rather than the buffer's
  /// full one-hour TTL — the same correction the scan cadence already got, and
  /// missed here. This runs on *every* scanner emission (which includes a
  /// 4 dBm RSSI wobble), and with the cooldown pruned at 25 s it re-attempted
  /// every visible peer every 25 s for a solid hour after a single
  /// undeliverable message. Nothing is lost by stopping: a session established
  /// from either side flushes the buffer, so a peer who connects to *us* still
  /// gets their frames — this only decides how hard we chase.
  void _maybeAutoConnect(List<DiscoveredPeer> peers) {
    final messaging = ref.read(messagingServiceProvider);
    if (!messaging.hasFreshPendingDelivery) return;

    final now = DateTime.now();
    _autoAttempts.removeWhere((_, t) => now.difference(t) > _autoCooldown);

    var started = 0;
    for (final peer in peers) {
      if (started >= _maxAutoPerTick) break;
      // Ask the transport, not the scan result. DiscoveredPeer.isConnected is
      // never set to true by anything — the scanner only ever copies the
      // default forward — so the guard that used to stand here was dead code,
      // and every already-linked peer was walked all the way into
      // connectAsInitiator to be turned away by its own membership check.
      if (messaging.hasLinkOrPendingTo(peer.id)) continue;
      // …and not by address alone. A contact reached on one address, or one
      // who dialled us, has no client under any of the others they advertise —
      // so every rotation of theirs looked like somebody new to call.
      final identity = peer.resolvedPubkeyHex;
      if (identity != null && messaging.hasSessionWithPubkey(identity)) {
        continue;
      }
      final last = _autoAttempts[peer.id];
      if (last != null && now.difference(last) < _autoCooldown) continue;
      _autoAttempts[peer.id] = now;
      started++;
      unawaited(() async {
        try {
          await messaging.connectAsInitiator(
            BluetoothDevice.fromId(peer.id),
            displayName: peer.advertisedName,
          );
        } catch (_) {
          // transient — the cooldown will let us retry later
        }
      }());
    }
  }

  // ---- links for the radio ----

  /// A group radio dials until this many links are up or under way, no more:
  /// two is a chain that does not break with one phone, and every link past
  /// it is a connection held open for a voice that already gets through.
  static const radioGroupLinks = 2;

  /// Opens the links the radio asked for ([RadioReach]) - nothing else did.
  /// A personal channel dials that contact and only them; a group dials the
  /// loudest cubechat phones in view up to [radioGroupLinks]. The same
  /// per-address cooldown as [_maybeAutoConnect], so a phone that will not
  /// answer is tried every 25 s, not on every scan result.
  void _maybeRadioConnect(List<DiscoveredPeer> peers) {
    final want = ref
        .read(radioReachProvider)
        .wanted(foreground: AppLifecycle.instance.isForeground);
    if (want == null || peers.isEmpty) return;
    final messaging = ref.read(messagingServiceProvider);
    final List<DiscoveredPeer> targets;
    final int room;
    switch (want) {
      case RadioContact(:final canonicalId):
        final pub =
            ref.read(knownPeersControllerProvider)[canonicalId]?.pubkeyHex ??
                canonicalId;
        if (messaging.hasSessionWithPubkey(pub)) return;
        targets = [
          for (final p in peers)
            if (p.resolvedPubkeyHex == pub) p,
        ]..sort(_louderFirst);
        room = 1;
      case RadioRoom():
        room = radioGroupLinks - messaging.linkOrPendingCount;
        if (room <= 0) return;
        final blocked = {
          for (final p in ref.read(knownPeersControllerProvider).values)
            if (p.isBlocked) p.pubkeyHex,
        };
        targets = [
          for (final p in peers)
            if (!blocked.contains(p.resolvedPubkeyHex)) p,
        ]..sort(_louderFirst);
    }

    final now = DateTime.now();
    _autoAttempts.removeWhere((_, t) => now.difference(t) > _autoCooldown);
    var started = 0;
    for (final peer in targets) {
      if (started >= room) break;
      if (messaging.hasLinkOrPendingTo(peer.id)) continue;
      final identity = peer.resolvedPubkeyHex;
      if (identity != null && messaging.hasSessionWithPubkey(identity)) {
        continue;
      }
      final last = _autoAttempts[peer.id];
      if (last != null && now.difference(last) < _autoCooldown) continue;
      _autoAttempts[peer.id] = now;
      started++;
      DebugLog.instance.log(
        'RADIO',
        'dialling ${peer.advertisedName} (${peer.rssi} dBm) for $want',
      );
      unawaited(() async {
        try {
          await messaging.connectAsInitiator(
            BluetoothDevice.fromId(peer.id),
            displayName: peer.advertisedName,
          );
        } catch (_) {
          // transient — the cooldown will let us retry later
        }
      }());
    }
  }

  static int _louderFirst(DiscoveredPeer a, DiscoveredPeer b) =>
      // An unknown reading sorts last, not first: 127 is a sentinel.
      (b.hasSignalReading ? b.rssi : -999)
          .compareTo(a.hasSignalReading ? a.rssi : -999);

  void _disposeSubscriptions() {
    _peerSub?.cancel();
    _adapterSub?.cancel();
    _peerSub = null;
    _adapterSub = null;
  }
}

/// Whether any identified row shows a name other than the one [nameOf] now
/// gives for its identity.
bool namesOutOfDate(
  List<DiscoveredPeer> shown,
  String? Function(String pubkeyHex) nameOf,
) {
  for (final peer in shown) {
    final hex = peer.resolvedPubkeyHex;
    if (hex == null) continue;
    final name = nameOf(hex);
    if (name != null && name != peer.advertisedName) return true;
  }
  return false;
}

/// Address → remote pubkey for every session whose handshake has finished.
///
/// A finished Noise handshake on an address is proof of who answers there —
/// better than a rotating id, which only says who advertised.
Map<String, String> handshakeIdentities(Iterable<ChatSession> sessions) => {
      for (final s in sessions)
        if (s.isEstablished && s.remotePubkeyHex != null)
          s.peerId: s.remotePubkeyHex!,
    };

/// Give the rows whose address a handshake has identified their identity, and
/// the name the roster knows them by when it knows one.
///
/// A row already resolved from its rotating id is left as it is: both answers
/// come from the same key, and the rotating id's is the one that survives an
/// address rotation.
List<DiscoveredPeer> resolveByHandshake(
  List<DiscoveredPeer> peers,
  Map<String, String> identityByAddress, {
  String? Function(String pubkeyHex)? nameOf,
}) {
  if (identityByAddress.isEmpty) return peers;
  return [
    for (final peer in peers)
      if (peer.resolvedPubkeyHex != null ||
          !identityByAddress.containsKey(peer.id))
        peer
      else
        peer.copyWith(
          resolvedPubkeyHex: identityByAddress[peer.id],
          advertisedName: nameOf?.call(identityByAddress[peer.id]!),
        ),
  ];
}

/// Collapse the entries that turned out to be the same person.
///
/// Android rotates its BLE address for privacy, so a phone that rotates while
/// we are watching is two advertisers to the radio — two addresses, two signal
/// strengths — and both stay listed until the old one goes stale. Once a
/// rotating id has been matched to a contact we know better than the radio
/// does: it is one person, and the row shows where they are answering now.
///
/// Only *resolved* entries collapse. Two strangers are two strangers; there is
/// nothing here to say otherwise, and merging them on a guess would hide
/// somebody.
List<DiscoveredPeer> oneRowPerContact(List<DiscoveredPeer> peers) {
  final best = <String, DiscoveredPeer>{};
  var resolved = 0;
  for (final peer in peers) {
    final id = peer.resolvedPubkeyHex;
    if (id == null) continue;
    resolved++;
    final rival = best[id];
    if (rival == null || identical(_preferred(peer, rival), peer)) {
      best[id] = peer;
    }
  }
  if (best.length == resolved) return peers; // nobody doubled up
  final shown = <String>{};
  return [
    for (final peer in peers)
      if (peer.resolvedPubkeyHex == null)
        peer
      else if (shown.add(peer.resolvedPubkeyHex!))
        best[peer.resolvedPubkeyHex]!,
  ];
}

/// Which of two sightings of one contact to keep: a live link first — that
/// address is demonstrably the one that answers — then the more recent.
DiscoveredPeer _preferred(DiscoveredPeer a, DiscoveredPeer b) {
  if (a.isConnected != b.isConnected) return a.isConnected ? a : b;
  return a.lastSeen.isAfter(b.lastSeen) ? a : b;
}
