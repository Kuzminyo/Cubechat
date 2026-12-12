import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../ble/ble_constants.dart';
import '../ble/foreign_addresses.dart';
import '../util/debug_log.dart';

/// Service discovery came back with nothing, which is a fault in the stack
/// rather than an answer about the peer.
///
/// The distinction is the whole point of this class existing. A device that
/// answers a GATT connection *always* exposes something — the successful
/// attempts in the field logs discover four services, of which two are the
/// standard GAP and GATT ones every peripheral has. An empty list therefore
/// cannot mean "this is not a cubechat node"; it means the discovery did not
/// happen. On Android it is a known race: both phones connect to each other in
/// the same instant (each one's log shows the other's central connecting a
/// millisecond before its own connect returns), the platform shares one
/// physical link per address, and the client attached to the wrong side of it
/// gets an empty service list back within ten milliseconds.
///
/// It was being reported as [StateError] alongside the genuine "answered, but
/// is not one of ours" case, and the retry loop very deliberately does not
/// retry that one — so a transient stack race became a permanent failure that
/// only a human pressing Retry could clear. Five times, in the report that
/// prompted this.
class BleDiscoveryFailed implements Exception {
  const BleDiscoveryFailed(this.deviceId);

  final String deviceId;

  @override
  String toString() =>
      'service discovery returned nothing for $deviceId — the link is up but '
      'the platform did not enumerate it';
}

/// The peer answered and enumerated, and has no cubechat service: the one
/// failure that is a verdict about the device.
///
/// Still a [StateError], because that is how `connectAsInitiatorWithRetry`
/// tells "never retry" from everything else — see `ble_discovery_failure_test`.
/// Its own type so a screen can say "this is not a cubechat device" instead of
/// "out of range", which is what the 1220 report showed for a device that was
/// right there.
class BleNotCubechat extends StateError {
  BleNotCubechat(this.deviceId)
      : super('peer does not expose the cubechat service');

  final String deviceId;
}

/// Central-side wrapper around a single [BluetoothDevice] that speaks the
/// cubechat GATT protocol.
///
/// One of these is created per outbound peer connection. It discovers our
/// service, latches the three characteristics, subscribes to inbound
/// notifications, and exposes a [Stream<Uint8List>] of received frames plus
/// a [writeOutbound] method.
class BleGattClient {
  BleGattClient(this._device);

  final BluetoothDevice _device;

  BluetoothCharacteristic? _inbound; // peripheral -> we receive notifications
  BluetoothCharacteristic? _outbound; // we write -> peripheral receives
  // ignore: unused_field — kept for peer-info reads in M5
  BluetoothCharacteristic? _peerInfo;

  StreamSubscription<List<int>>? _inboundSub;
  StreamSubscription<BluetoothConnectionState>? _connectionSub;
  StreamSubscription<int>? _mtuSub;

  /// How often a live link's signal is read — see [_lastRssi].
  static const Duration _rssiEvery = Duration(seconds: 10);
  Timer? _rssiTimer;

  /// The link's signal at the last reading, and when that was.
  ///
  /// Kept for one log line: the signal a link had just before it dropped.
  /// That is the number the TX-power walk test compares (HIGH since
  /// 2026-11-20, MEDIUM before) and nothing else in the app measures it — the
  /// scanner's RSSI is the advertisement, not the connection. A reading is
  /// the controller's own figure for the link, not a packet on the air, so
  /// one every ten seconds per link costs next to nothing. Only the reading
  /// at connect and the last one before the drop are logged; a line every
  /// ten seconds would wash the ring buffer.
  int? _lastRssi;
  DateTime? _lastRssiAt;

  /// Signal at which a link is asked onto 1M PHY.
  ///
  /// A link to a peer's long-range advertising set comes up on LE Coded,
  /// which reaches several times as far and moves data eight times slower —
  /// a photo that takes seconds on 1M would take most of a minute. Once the
  /// signal is this strong there is no reach left to buy: typical phones
  /// still receive 1M near -95 dBm, so -80 leaves about 15 dB for a body or
  /// a wall moving between the two phones.
  ///
  /// 1M only, never 2M. 2M is faster again but gives up a few dB more of
  /// sensitivity, and this change exists for range. A link already on 1M is
  /// left where it is; the request then changes nothing.
  ///
  /// The other direction is [_codedPhyRssi].
  static const int _onePhyRssi = -80;

  /// Signal at which a link is asked onto LE Coded (S=8).
  ///
  /// Until this existed (2026-11-20, the same day) the switch went one way
  /// only: two phones walking apart lost their 1M link at the edge, and the
  /// Coded one came up only after the next scan cycle had noticed the
  /// ordinary advertisement was gone, plus a connect — 15 s to a minute with
  /// no link at all. Asking for Coded while the link still works keeps it.
  /// -90 is about 5 dB above where 1M gives out on typical phones.
  ///
  /// The ten dB between this and [_onePhyRssi] is the hysteresis: a link
  /// whose signal wobbles around one threshold must not bounce between PHYs
  /// on every reading. A peer whose controller has no Coded simply answers
  /// the request with what it has and the link stays on 1M; the request is
  /// link layer only, so it costs nothing to ask and nothing changes above.
  static const int _codedPhyRssi = -90;

  /// The PHY last asked for on this link, or null before the first request.
  /// Requests go out only on a change, never on every reading.
  Phy? _phyWanted;

  final _frames = StreamController<Uint8List>.broadcast();
  final _connection = StreamController<BluetoothConnectionState>.broadcast();

  /// Per-link, so two peers pushing media at once are still counted apart.
  final _notifyMeter = TrafficMeter('BLE-CENTRAL', 'inbound notify');

  bool _running = false;
  int _negotiatedMtu = 23;

  /// True once the platform has reported a real ATT MTU for this link, as
  /// opposed to us still sitting on the 23-byte assumption.
  bool _mtuKnown = false;

  /// Serialises [writeOutbound] across all callers — concurrent writes on the
  /// same characteristic make flutter_blue_plus silently drop frames on some
  /// stacks. Image chunking + announcement broadcasts can otherwise collide
  /// mid-stream and lose data.
  Future<void> _writeChain = Future<void>.value();

  String get peerId => _device.remoteId.str;

  /// The link's real ATT MTU, read live from the platform on every access.
  ///
  /// It cannot be latched at connect time, and it cannot be taken from
  /// [BluetoothDevice.requestMtu] alone:
  ///
  ///  * `requestMtu` is Android-only. On iOS it throws, and we used to swallow
  ///    that and leave the field at the 23-byte ATT default — so every frame
  ///    an iPhone sent as central was fragmented into 13-byte slices: a 174 B
  ///    announce went out as 14 writes, and a 10 KB voice note as ~3300
  ///    instead of the 91 the same note took in the Android→iOS direction.
  ///    CoreBluetooth negotiates the MTU itself (185+ in practice); the plugin
  ///    polls for it and reports it through [BluetoothDevice.mtuNow].
  ///  * iOS reports it *after* the connect completes, so a value read once at
  ///    the end of [connect] can still be the stale 23.
  ///
  /// [mtuNow] falls back to 23 when the platform hasn't reported yet, so keep
  /// whichever value is larger: on Android the `requestMtu` result is
  /// authoritative the moment it returns.
  int get negotiatedMtu {
    final live = _device.mtuNow;
    return live > _negotiatedMtu ? live : _negotiatedMtu;
  }

  Stream<Uint8List> get inboundFrames => _frames.stream;
  Stream<BluetoothConnectionState> get connectionState => _connection.stream;
  bool get isConnected =>
      _device.isConnected;

  /// True once the link is connected *and* the outbound characteristic has
  /// been discovered — i.e. [writeOutbound] can actually send. [isConnected]
  /// alone is true in the window between the GATT connect and the end of
  /// service discovery, where a write throws "outbound characteristic not
  /// ready". Fanning out to such a link only produces a caught failure and a
  /// wasted retry, so callers that are about to write should gate on this.
  bool get isReady => _device.isConnected && _outbound != null;

  /// Connects to the device, discovers our service, finds the characteristics,
  /// and subscribes to inbound notifications. Throws if any step fails.
  Future<void> connect({Duration timeout = const Duration(seconds: 8)}) async {
    if (_running) return;
    _running = true;
    try {
      await _connect(timeout);
    } catch (_) {
      // A failed connect must not leave the client half-alive: the
      // connectionState subscription is opened before the GATT connect can
      // fail, and _running would otherwise stay latched so a later retry on
      // this object would early-return as if already connected.
      _running = false;
      await _inboundSub?.cancel();
      _inboundSub = null;
      await _connectionSub?.cancel();
      _connectionSub = null;
      await _mtuSub?.cancel();
      _mtuSub = null;
      rethrow;
    }
  }

  /// How long to let the platform settle before asking a second time.
  ///
  /// The empty answer comes back in about ten milliseconds — far too fast to be
  /// a real enumeration, which takes long enough to see in a log. Waiting a
  /// beat and asking again is what a human pressing Retry was doing, only
  /// without the human, and it costs nothing on the overwhelmingly common path
  /// where the first answer is good.
  static const Duration _rediscoverAfter = Duration(milliseconds: 350);

  /// Enumerate the peer's services, asking twice if the first answer is empty.
  Future<List<BluetoothService>> _discoverServices(DebugLog log) async {
    log.log('BLE-CENTRAL', 'discoverServices…');
    var services = await _device.discoverServices();
    log.log('BLE-CENTRAL', 'discovered ${services.length} services');
    if (services.isNotEmpty) return services;

    // Still connected? A peer that dropped the link has nothing to enumerate
    // and asking again only delays the failure the caller has to handle.
    if (!_device.isConnected) return services;

    log.log('BLE-CENTRAL', 'empty service list — settling and asking again');
    await Future<void>.delayed(_rediscoverAfter);
    if (!_device.isConnected) return const <BluetoothService>[];
    services = await _device.discoverServices();
    log.log('BLE-CENTRAL', 'second discovery: ${services.length} services');
    return services;
  }

  /// Android only: drop the platform's cached GATT table for this address and
  /// enumerate again. Empty on any other platform, or if the link went away.
  Future<List<BluetoothService>> _rediscoverPastCache(DebugLog log) async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return const <BluetoothService>[];
    }
    if (!_device.isConnected) return const <BluetoothService>[];
    try {
      await _device.clearGattCache();
    } catch (e) {
      log.log('BLE-CENTRAL', 'clearGattCache failed: $e');
      return const <BluetoothService>[];
    }
    if (!_device.isConnected) return const <BluetoothService>[];
    final services = await _device.discoverServices();
    log.log(
      'BLE-CENTRAL',
      'after clearing the GATT cache: ${services.length} services'
          '${cubechatServiceIn(services) == null ? ', still no cubechat' : ''}',
    );
    return services;
  }

  /// Our service among [services], or null.
  @visibleForTesting
  static BluetoothService? cubechatServiceIn(List<BluetoothService> services) {
    for (final s in services) {
      if (s.uuid.str128.toLowerCase() ==
          Guid(BleConstants.serviceUuid).str128.toLowerCase()) {
        return s;
      }
    }
    return null;
  }

  /// The UUIDs of [services], short form, for the log: what a device that is
  /// not ours actually is. The 1220 log said "9 services" and nothing else, so
  /// it could not tell a second address of the same phone from another phone.
  @visibleForTesting
  static String serviceList(List<BluetoothService> services) =>
      services.map((s) => s.uuid.str).join(' ');

  Future<void> _connect(Duration timeout) async {
    final log = DebugLog.instance;
    log.log('BLE-CENTRAL', 'connect → ${_device.remoteId.str}');

    _connectionSub = _device.connectionState.listen((s) {
      _connection.add(s);
      log.log('BLE-CENTRAL', 'state=$s');
      if (s == BluetoothConnectionState.disconnected) {
        _running = false;
        _stopRssiSampling();
        final at = _lastRssiAt;
        if (at != null) {
          log.log(
            'BLE-CENTRAL',
            'link lost — last link RSSI $_lastRssi dBm, '
                '${DateTime.now().difference(at).inSeconds}s before the drop',
          );
        }
      }
    });

    await _device.connect(timeout: timeout, autoConnect: false);
    log.log('BLE-CENTRAL', 'connected, requesting MTU ${BleConstants.preferredMtu}');

    // Track every MTU the platform reports for the life of the link. This is
    // the only channel that carries iOS's self-negotiated value, and it also
    // catches a late renegotiation on Android.
    _mtuSub = _device.mtu.listen((m) {
      if (m <= _negotiatedMtu) return;
      _negotiatedMtu = m;
      _mtuKnown = true;
      log.log('BLE-CENTRAL', 'MTU reported by platform = $m');
    });

    try {
      _negotiatedMtu = await _device.requestMtu(BleConstants.preferredMtu);
      _mtuKnown = true;
      log.log('BLE-CENTRAL', 'MTU negotiated = $_negotiatedMtu');
    } catch (e) {
      // Expected on iOS — CoreBluetooth owns MTU negotiation and refuses the
      // request. It reports the real value through the stream above shortly
      // after connecting, so give it a moment rather than sizing frames for
      // 23 bytes and crawling for the rest of the session.
      log.log('BLE-CENTRAL', 'requestMtu unavailable ($e) — awaiting the '
          "platform's own MTU report");
      await _awaitPlatformMtu();
    }

    final services = await _discoverServices(log);

    // Nothing at all is the stack failing, not the peer answering. See
    // [BleDiscoveryFailed] — this must stay a *different* exception from the
    // one below, because one of them is worth retrying and the other never is.
    if (services.isEmpty) {
      await disconnect();
      throw BleDiscoveryFailed(_device.remoteId.str);
    }

    var cubechatService = cubechatServiceIn(services);
    if (cubechatService == null) {
      DebugLog.instance.log(
        'BLE-CENTRAL',
        'cubechat service NOT FOUND among ${services.length} services: '
            '${serviceList(services)}',
      );
      // Android keeps the GATT table it last read for an address and can hand
      // it back from that cache instead of reading the peer again — a table
      // from before the peer's app had added its service. Clearing the cache
      // and reading once more costs one discovery (tens of milliseconds) and
      // is the only way to tell a stale table from a device that really has
      // no cubechat service; only the second answer is believed.
      final fresh = await _rediscoverPastCache(log);
      cubechatService = cubechatServiceIn(fresh);
    }
    if (cubechatService == null) {
      ForeignAddresses.instance.mark(_device.remoteId.str);
      await disconnect();
      throw BleNotCubechat(_device.remoteId.str);
    }
    DebugLog.instance.log('BLE-CENTRAL', 'cubechat service found, '
        '${cubechatService.characteristics.length} characteristics');

    for (final ch in cubechatService.characteristics) {
      final uuid = ch.uuid.str.toLowerCase();
      if (uuid == BleConstants.inboundCharUuid.toLowerCase()) {
        _inbound = ch;
      } else if (uuid == BleConstants.outboundCharUuid.toLowerCase()) {
        _outbound = ch;
      } else if (uuid == BleConstants.peerInfoCharUuid.toLowerCase()) {
        _peerInfo = ch;
      }
    }

    if (_inbound == null || _outbound == null) {
      DebugLog.instance.log('BLE-CENTRAL', 'characteristics missing: '
          'inbound=${_inbound != null} outbound=${_outbound != null}');
      await disconnect();
      throw StateError('peer is missing the cubechat characteristics');
    }

    DebugLog.instance.log('BLE-CENTRAL', 'subscribing to inbound notifications…');
    final subscribed = await _inbound!.setNotifyValue(true);
    DebugLog.instance.log('BLE-CENTRAL',
        'setNotifyValue returned $subscribed (true means CCCD write acked)');
    _inboundSub = _inbound!.onValueReceived.listen((bytes) {
      if (bytes.isEmpty) return;
      _notifyMeter.add('', bytes.length);
      _frames.add(Uint8List.fromList(bytes));
    });
    DebugLog.instance.log('BLE-CENTRAL', 'ready');
    await _sampleRssi(logIt: true);
    _rssiTimer = Timer.periodic(_rssiEvery, (_) => unawaited(_sampleRssi()));
  }

  /// Reads the live link's RSSI into [_lastRssi]. Never throws: a link that
  /// is going away fails the read, and that is not worth a line.
  Future<void> _sampleRssi({bool logIt = false}) async {
    if (!_device.isConnected) return;
    try {
      final rssi = await _device.readRssi(timeout: 3);
      _lastRssi = rssi;
      _lastRssiAt = DateTime.now();
      if (logIt) {
        DebugLog.instance.log('BLE-CENTRAL', 'link RSSI $rssi dBm at connect');
      }
      if (rssi >= _onePhyRssi && _phyWanted != Phy.le1m) {
        await _preferPhy(Phy.le1m, rssi);
      } else if (rssi <= _codedPhyRssi && _phyWanted != Phy.leCoded) {
        await _preferPhy(Phy.leCoded, rssi);
      }
    } catch (_) {
      // Leave the previous reading in place — it is still the latest we have.
    }
  }

  /// See [_onePhyRssi] and [_codedPhyRssi]. Android only: CoreBluetooth picks
  /// the PHY itself and gives an app no say.
  Future<void> _preferPhy(Phy phy, int rssi) async {
    _phyWanted = phy;
    if (defaultTargetPlatform != TargetPlatform.android) return;
    final coded = phy == Phy.leCoded;
    try {
      await _device.setPreferredPhy(
        txPhy: phy.mask,
        rxPhy: phy.mask,
        option: coded ? PhyCoding.s8 : PhyCoding.noPreferred,
      );
      DebugLog.instance.log(
        'BLE-CENTRAL',
        'asked for ${coded ? 'Coded (S8)' : '1M'} PHY at $rssi dBm',
      );
    } catch (e) {
      DebugLog.instance.log('BLE-CENTRAL', 'PHY request refused: $e');
    }
  }

  void _stopRssiSampling() {
    _rssiTimer?.cancel();
    _rssiTimer = null;
  }

  /// Waits briefly for the platform to report this link's MTU.
  ///
  /// iOS negotiates the MTU itself a moment after the connection is up, and
  /// the plugin discovers it by polling, so the value isn't there the instant
  /// [connect] returns. Blocking the handshake on it for a second or so buys
  /// correctly-sized frames from the very first write; if it never arrives we
  /// carry on at 23 and the [negotiatedMtu] getter picks the real value up as
  /// soon as it lands.
  Future<void> _awaitPlatformMtu({
    Duration timeout = const Duration(milliseconds: 1500),
  }) async {
    if (_mtuKnown) return;
    try {
      final mtu = await _device.mtu.firstWhere((m) => m > 23).timeout(timeout);
      if (mtu > _negotiatedMtu) _negotiatedMtu = mtu;
      _mtuKnown = true;
      DebugLog.instance.log('BLE-CENTRAL', 'platform reported MTU = $mtu');
    } on TimeoutException {
      DebugLog.instance.log('BLE-CENTRAL',
          'no MTU report within ${timeout.inMilliseconds}ms — sizing frames '
          'for 23 until one arrives');
    }
  }

  /// Writes one frame to the peer's outbound characteristic. Calls are
  /// serialised — concurrent writes (image chunking + periodic announcements,
  /// for instance) would otherwise race in the native BLE stack and silently
  /// drop frames on cheap Android adapters. One transient failure is
  /// retried once with a short back-off before the error propagates.
  Future<void> writeOutbound(Uint8List bytes) async {
    final ch = _outbound;
    if (ch == null) {
      throw StateError('outbound characteristic not ready');
    }
    // Chain this write behind any in-flight one; ignore any prior error so
    // a single failure doesn't poison every subsequent send on this link.
    final next = _writeChain.catchError((_) {}).then(
      (_) => _writeWithRetry(ch, bytes),
    );
    _writeChain = next;
    return next;
  }

  /// Writes a single fragment, unacknowledged when the peer allows it.
  ///
  /// This is the whole reason sending *from* the central was five times slower
  /// than sending from the peripheral. An acknowledged ATT write is a request
  /// and a response: one fragment per connection event at best, and in the
  /// field about one per 90 ms — roughly 2.6 KB/s, which is where "a photo
  /// takes over a minute from Android but three seconds from iPhone" came from.
  /// iOS was never faster; it just happened to be the peripheral, and a notify
  /// is unacknowledged, so several fit in one connection event.
  ///
  /// Write-without-response is what the outbound characteristic was declared
  /// for on both platforms (`PROPERTY_WRITE_NO_RESPONSE` /
  /// `.writeWithoutResponse`) — the client simply never asked for it. Nothing
  /// is lost by dropping the ATT ack: the link layer still retransmits until
  /// the peer's controller acknowledges at its own level, and flutter_blue_plus
  /// keeps the flow control (Android waits on `onCharacteristicWrite`, iOS on
  /// `peripheralIsReadyToSendWriteWithoutResponse`), so this does not outrun
  /// the radio. Frames are already sized to one MTU by the fragmenter, which is
  /// the one hard requirement — an unacknowledged write cannot be a long write.
  ///
  /// Falls back to the acknowledged form for a peer that doesn't offer it (an
  /// older build), and retries there once on failure.
  ///
  /// Verbose per-write logging gets buried under chunked media (an image is
  /// hundreds of writes) and washes more useful debug logs out of the in-memory
  /// ring buffer. Log only on failure — success is implied by absence of a
  /// FAILED line.
  static Future<void> _writeWithRetry(
    BluetoothCharacteristic ch,
    Uint8List bytes,
  ) async {
    final unacked = ch.properties.writeWithoutResponse;
    try {
      await ch.write(bytes, withoutResponse: unacked);
      return;
    } catch (e) {
      DebugLog.instance.log('BLE-CENTRAL',
          'write ${bytes.length}B FAILED ($e) — retrying acknowledged');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      try {
        await ch.write(bytes, withoutResponse: false);
        DebugLog.instance.log('BLE-CENTRAL',
            'write ${bytes.length}B OK (retry)');
      } catch (e2) {
        DebugLog.instance.log('BLE-CENTRAL',
            'write ${bytes.length}B FAILED again: $e2');
        rethrow;
      }
    }
  }

  Future<void> disconnect() async {
    _running = false;
    _stopRssiSampling();
    _lastRssi = null;
    _lastRssiAt = null;
    _phyWanted = null;
    await _inboundSub?.cancel();
    _inboundSub = null;
    await _connectionSub?.cancel();
    _connectionSub = null;
    await _mtuSub?.cancel();
    _mtuSub = null;
    // The platform drops its cached MTU on disconnect; drop ours too, so a
    // reconnect can't size frames for the previous link's ceiling.
    _negotiatedMtu = 23;
    _mtuKnown = false;
    try {
      await _device.disconnect();
    } catch (_) {
      // ignore — may already be disconnected.
    }
  }

  Future<void> dispose() async {
    await disconnect();
    await _frames.close();
    await _connection.close();
  }
}
