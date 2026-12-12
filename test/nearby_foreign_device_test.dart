import 'dart:async';

import 'package:cubechat/app/bindings.dart';
import 'package:cubechat/core/ble/ble_constants.dart';
import 'package:cubechat/core/ble/ble_scanner.dart';
import 'package:cubechat/core/ble/foreign_addresses.dart';
import 'package:cubechat/core/transport/ble_gatt_client.dart';
import 'package:cubechat/core/transport/messaging_service.dart';
import 'package:cubechat/features/peers/data/peer_discovery_controller.dart';
import 'package:cubechat/features/peers/data/peripheral_controller.dart';
import 'package:cubechat/features/peers/models/discovered_peer.dart';
import 'package:cubechat/features/peers/models/known_peer.dart';
import 'package:cubechat/features/peers/presentation/peers_screen.dart';
import 'package:cubechat/l10n/app_localizations.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

// The 1220 report: two "Anonymous" rows on Nearby with one other cubechat
// phone in the room. 75:86:DC:59:37:CF was ti.vik (handshake done, still shown
// as Anonymous); 7E:49:D0:D8:7B:7B advertised the cubechat UUID and had no
// cubechat service in its GATT table — every tap a red toast, and a Retry on
// that toast crashed with "Cannot use ref after the widget was disposed".

const _real = '75:86:DC:59:37:CF';
const _foreign = '7E:49:D0:D8:7B:7B';
const _tiVik =
    '697caf726ef2d4de6409e598d17f05fa302bdc14f56ae36d109911efa8dea316';

final _uuid = Guid(BleConstants.serviceUuid);

/// What both addresses sent in the log: the UUID, no name, no service data.
ScanResult _uuidOnly(String mac, {int rssi = -70}) => ScanResult(
      device: BluetoothDevice(remoteId: DeviceIdentifier(mac)),
      advertisementData: AdvertisementData(
        advName: '',
        txPowerLevel: null,
        appearance: null,
        connectable: true,
        manufacturerData: const {},
        serviceData: const {},
        serviceUuids: [_uuid],
      ),
      rssi: rssi,
      timeStamp: DateTime.now(),
    );

DiscoveredPeer _row(String mac, {String? resolved, DateTime? seen}) =>
    DiscoveredPeer(
      id: mac,
      advertisedName: 'Anonymous',
      rssi: -70,
      lastSeen: seen ?? DateTime(2026, 12, 12, 13, 54),
      resolvedPubkeyHex: resolved,
    );

void main() {
  group('ForeignAddresses', () {
    test('holds a verdict for its window, then lets the address be probed '
        'again', () {
      var now = DateTime(2026, 12, 12, 13, 55);
      final foreign = ForeignAddresses(now: () => now);
      expect(foreign.isForeign(_foreign), isFalse);

      foreign.mark(_foreign);
      expect(foreign.isForeign(_foreign), isTrue);
      expect(foreign.isForeign(_foreign.toLowerCase()), isTrue);
      expect(foreign.isForeign(_real), isFalse);

      now = now.add(ForeignAddresses.holdFor);
      expect(foreign.isForeign(_foreign), isFalse);
    });

    test('never grows past its cap', () {
      final foreign = ForeignAddresses();
      for (var i = 0; i < ForeignAddresses.maxHeld + 10; i++) {
        foreign.mark('00:00:00:00:${(i ~/ 256).toRadixString(16)}:'
            '${(i % 256).toRadixString(16)}');
      }
      expect(foreign.isForeign('00:00:00:00:0:0'), isFalse);
      expect(foreign.isForeign('00:00:00:00:1:9'), isTrue);
    });
  });

  group('BleScanner', () {
    test('drops an address the moment a connect finds no cubechat service, '
        'and does not list it again', () {
      fakeAsync((async) {
        final foreign = ForeignAddresses();
        final scanner = BleScanner(isIOS: false, foreign: foreign);
        final snapshots = <List<DiscoveredPeer>>[];
        scanner.peers.listen(snapshots.add);

        scanner.debugOnResults([_uuidOnly(_real), _uuidOnly(_foreign)]);
        async.flushMicrotasks();
        expect(snapshots.last.map((p) => p.id), unorderedEquals([_real, _foreign]));

        foreign.mark(_foreign);
        async.flushMicrotasks();
        expect(snapshots.last.map((p) => p.id), [_real]);

        // It keeps advertising — it is still in the room.
        scanner.debugOnResults([_uuidOnly(_foreign, rssi: -40)]);
        async.flushMicrotasks();
        expect(snapshots.last.map((p) => p.id), [_real]);
      });
    });
  });

  test('an unidentified advertiser is logged with its raw manufacturer data',
      () {
    final lines = <String>[];
    final print = debugPrint;
    debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
    addTearDown(() => debugPrint = print);
    fakeAsync((async) {
      final scanner = BleScanner(isIOS: false, foreign: ForeignAddresses());
      scanner.debugOnResults([
        ScanResult(
          device: BluetoothDevice(remoteId: const DeviceIdentifier(_foreign)),
          advertisementData: AdvertisementData(
            advName: '',
            txPowerLevel: null,
            appearance: null,
            connectable: true,
            manufacturerData: const {
              0x004C: [0x10, 0x05, 0x01, 0x18],
            },
            serviceData: const {},
            serviceUuids: const [],
          ),
          rssi: -98,
          timeStamp: DateTime.now(),
        ),
      ]);
      async.flushMicrotasks();
      final line =
          lines.firstWhere((l) => l.contains('no rotating id from $_foreign'));
      expect(line, contains('msd 004c:10050118'));
    });
  });

  group('one row per real peer', () {
    test('a finished handshake names the row, even with no rotating id heard',
        () {
      final out = resolveByHandshake(
        [_row(_real), _row(_foreign)],
        {_real: _tiVik},
        nameOf: (hex) => hex == _tiVik ? 'ti.vik' : null,
      );
      expect(out.first.resolvedPubkeyHex, _tiVik);
      expect(out.first.advertisedName, 'ti.vik');
      // Nothing proved anything about the other address.
      expect(out.last.resolvedPubkeyHex, isNull);
      expect(out.last.advertisedName, 'Anonymous');
    });

    test('a stranger the handshake met keeps the name it advertised', () {
      final out = resolveByHandshake(
        [_row(_real)],
        {_real: _tiVik},
        nameOf: (_) => null,
      );
      expect(out.single.resolvedPubkeyHex, _tiVik);
      expect(out.single.advertisedName, 'Anonymous');
    });

    test('the handshake address and a rotating-id sighting of the same person '
        'collapse into one row', () {
      final rotated = _row(
        'AA:AA:AA:AA:AA:AA',
        resolved: _tiVik,
        seen: DateTime(2026, 12, 12, 13, 55),
      );
      final rows = oneRowPerContact(
        resolveByHandshake([_row(_real), rotated], {_real: _tiVik}),
      );
      expect(rows, hasLength(1));
      expect(rows.single.resolvedPubkeyHex, _tiVik);
    });

    test('the announce putting the real name back makes the row out of date',
        () {
      // The 1223 report: the handshake filed ti.vik as "Anonymous", the row
      // took that, and the announce's "ti.vik" 70 ms later never reached it.
      final shown = resolveByHandshake(
        [_row(_real), _row(_foreign)],
        {_real: _tiVik},
        nameOf: (_) => 'Anonymous',
      );
      expect(shown.first.advertisedName, 'Anonymous');
      expect(namesOutOfDate(shown, (_) => 'Anonymous'), isFalse);
      expect(namesOutOfDate(shown, (_) => 'ti.vik'), isTrue);
      // Nobody we know: nothing to update.
      expect(namesOutOfDate(shown, (_) => null), isFalse);
    });

    test('a row already resolved from its rotating id is left alone', () {
      final rotated = _row(_real, resolved: 'ff' * 32);
      final out = resolveByHandshake([rotated], {_real: _tiVik});
      expect(identical(out.single, rotated), isTrue);
    });
  });

  test('a handshake does not rename a contact to the row label', () {
    final roster = {
      _tiVik: KnownPeer(
        pubkeyHex: _tiVik,
        displayName: 'ti.vik',
        lastSeen: DateTime(2026, 12, 7),
      ),
    };
    // Empty is the roster's "keep what you have".
    expect(handshakeRosterName(roster, _tiVik, 'Anonymous'), '');
    // Somebody new is filed under what the row said until they announce.
    expect(handshakeRosterName(roster, 'ab' * 32, 'Anonymous'), 'Anonymous');
  });

  test('BleNotCubechat stays a StateError, so the retry loop gives up on it',
      () {
    final e = BleNotCubechat(_foreign);
    expect(e, isA<StateError>());
    expect(e.deviceId, _foreign);
    expect(e.message, contains('does not expose the cubechat service'));
  });

  group('tapping a Nearby row', () {
    testWidgets('Retry after the row has gone does not touch its dead ref',
        (tester) async {
      final messaging = _Messaging();
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (_, __) => const Scaffold(body: PeersScreen()),
          ),
          GoRoute(
            path: '/chat/:id',
            builder: (_, __) => const Scaffold(body: Text('chat')),
          ),
        ],
      );
      addTearDown(router.dispose);
      final container = ProviderContainer(
        overrides: [
          ...appBindings,
          peerDiscoveryControllerProvider.overrideWith(_OneRow.new),
          peripheralControllerProvider.overrideWith(_NotBroadcasting.new),
          messagingServiceProvider.overrideWithValue(messaging),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            routerConfig: router,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('ru'),
          ),
        ),
      );
      // Fixed pumps, not pumpAndSettle: the screen keeps a decorative
      // animation running while it is up.
      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await settle();
      final t = await AppLocalizations.delegate.load(const Locale('ru'));

      await tester.tap(find.text('Anonymous'));
      await settle();
      expect(find.text('chat'), findsOneWidget);
      expect(messaging.attempts, 1);

      messaging.fail(StateError('timeout'));
      await settle();
      expect(find.text(t.bleConnectFailed), findsOneWidget);

      // The field order: the toast is up, then the row leaves the list — the
      // scan re-sorted, or the device went stale — and then Retry is pressed.
      (container.read(peerDiscoveryControllerProvider.notifier) as _OneRow)
          .clear();
      await settle();

      await tester.tap(find.text(t.bleRetry));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(messaging.attempts, 2);

      // And with the row gone, a failure is still reported rather than
      // swallowed by a dead context.
      messaging.fail(BleNotCubechat(_foreign));
      await settle();
      expect(find.text(t.bleNotCubechat), findsOneWidget);
      // Nothing to retry on a device that is not cubechat.
      expect(find.text(t.bleRetry), findsNothing);
    });
  });
}

class _OneRow extends PeerDiscoveryController {
  @override
  PeerDiscoveryState build() => PeerDiscoveryState(
        status: PeerDiscoveryStatus.idle,
        peers: [_row(_foreign)],
      );

  void clear() => state = state.copyWith(peers: const []);

  @override
  Future<void> start() async {}

  @override
  Future<void> retuneScan() async {}
}

class _NotBroadcasting extends PeripheralController {
  @override
  PeripheralState build() => PeripheralState.initial;
}

class _Messaging extends Fake implements MessagingService {
  var attempts = 0;
  Completer<void>? _pending;

  void fail(Object error) => _pending!.completeError(error);

  @override
  bool hasSessionWithPubkey(String pubkeyHex) => false;

  @override
  Future<void> connectAsInitiatorWithRetry({
    required String deviceId,
    required String displayName,
    Future<String?> Function()? refreshId,
    int attempts = 4,
  }) {
    this.attempts++;
    _pending = Completer<void>();
    return _pending!.future;
  }
}
