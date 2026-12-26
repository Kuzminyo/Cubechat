import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cubechat/core/ble/ble_peripheral.dart';
import 'package:cubechat/core/transport/envelope.dart';
import 'package:cubechat/core/transport/frame.dart';
import 'package:cubechat/core/transport/frame_fragment.dart';
import 'package:cubechat/core/transport/inner_payload.dart';
import 'package:cubechat/core/transport/mesh_routes.dart';
import 'package:cubechat/core/transport/ports/peer_extras.dart';
import 'package:cubechat/features/chat/data/messages_controller.dart';
import 'package:cubechat/features/chat/models/message.dart';
import 'package:cubechat/features/peers/data/peripheral_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/inbound_harness.dart';

/// Records what this phone notifies its subscribed centrals, whole frames.
class _Peripheral implements BlePeripheral {
  final _joiner = FrameFragmentReassembler();
  final sent = <TransportEnvelope>[];

  @override
  Stream<PeripheralEvent> events() => const Stream.empty();

  @override
  Future<void> stop() async {}

  @override
  Future<bool> notifyInbound(Uint8List bytes) async {
    final frame = Frame.decode(bytes);
    final whole = frame.type == FrameType.fragment
        ? _joiner.ingest('out', frame.payload)
        : bytes;
    if (whole != null) {
      sent.add(TransportEnvelope.decode(Frame.decode(whole).payload));
    }
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Uint8List _hash(int b) => Uint8List(8)..fillRange(0, 8, b);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MeshRoutes', () {
    test('the newest frame from somebody names the road back', () {
      final routes = MeshRoutes()
        ..learn(_hash(1), 'a')
        ..learn(_hash(1), 'b');
      expect(routes.towards(_hash(1)), 'b');
      expect(routes.towards(_hash(2)), isNull);
      routes.forget(_hash(1));
      expect(routes.towards(_hash(1)), isNull);
    });

    test('an old road is not believed', () {
      var now = DateTime(2026, 12, 26);
      final routes = MeshRoutes(now: () => now)..learn(_hash(1), 'a');
      now = now.add(const Duration(minutes: 5));
      expect(routes.towards(_hash(1)), 'a');
      now = now.add(const Duration(seconds: 1));
      expect(routes.towards(_hash(1)), isNull);
      expect(routes.size, 0);
    });

    test('invented senders cannot grow it without end', () {
      final routes = MeshRoutes(capacity: 3);
      for (var i = 1; i <= 10; i++) {
        routes.learn(_hash(i), 'a');
      }
      expect(routes.size, 3);
      expect(routes.towards(_hash(1)), isNull);
      expect(routes.towards(_hash(10)), 'a');
    });

    test('a frame that names nobody teaches nothing', () {
      final routes = MeshRoutes()..learn(Uint8List(8), 'a');
      expect(routes.size, 0);
    });
  });

  group('on the mesh', () {
    late Directory tempDir;
    late InboundHarness h;
    late _Peripheral radio;

    const near = InboundHarness.linkId;
    const far = 'link-b';
    final alice = _hash(0xa1);
    final bob = _hash(0xb0);

    setUp(() async {
      tempDir = await initTestHive('cubechat_routes_');
      radio = _Peripheral();
      h = await InboundHarness.start(
        overrides: [
          blePeripheralProvider.overrideWithValue(radio),
          connectedCentralsProvider.overrideWithValue({near, far}),
        ],
      );
    });

    tearDown(() async {
      await h.dispose();
      await closeTestHive(tempDir);
    });

    Future<void> hear(
      String link, {
      required Uint8List from,
      required Uint8List to,
      int size = 200,
      int ttl = 7,
    }) async {
      final env = TransportEnvelope(
        originPubkeyHash: from,
        destPubkeyHash: to,
        msgId: TransportEnvelope.newMsgId(initialTtl: ttl),
        ttl: ttl,
        body: Uint8List(size)..[0] = 1,
      );
      await h.service.debugReceiveFrame(
        link,
        Frame(type: FrameType.transport, payload: env.encode()).encode(),
      );
      // The fragments of a large frame are paced on the real clock.
      await Future<void>.delayed(const Duration(milliseconds: 1200));
    }

    test('a chunk for somebody unheard of is flooded, as before', () async {
      await hear(near, from: alice, to: bob, size: 3000);
      expect(radio.sent, hasLength(1));
      expect(radio.sent.single.ttl, 6);
    });

    test('a chunk is passed on when the road leads onward', () async {
      await hear(far, from: bob, to: alice);
      radio.sent.clear();
      await hear(near, from: alice, to: bob, size: 3000);
      expect(radio.sent, hasLength(1));
    });

    test('a chunk stops here when the road leads back where it came from',
        () async {
      await hear(near, from: bob, to: alice);
      radio.sent.clear();
      await hear(near, from: alice, to: bob, size: 3000);
      expect(radio.sent, isEmpty);
    });

    test('a text is flooded even then, and keeps its unlimited budget',
        () async {
      await hear(near, from: bob, to: alice);
      radio.sent.clear();
      await hear(near, from: alice, to: bob, ttl: TransportEnvelope.textTtl);
      expect(radio.sent, hasLength(1));
      expect(radio.sent.single.ttl, TransportEnvelope.textTtl - 1);
    });

    test('a text is passed on once, however often it comes round', () async {
      final env = TransportEnvelope(
        originPubkeyHash: alice,
        destPubkeyHash: bob,
        msgId:
            TransportEnvelope.newMsgId(initialTtl: TransportEnvelope.textTtl),
        ttl: TransportEnvelope.textTtl,
        body: Uint8List(200)..[0] = 1,
      );
      for (var lap = 0; lap < 5; lap++) {
        await h.service.debugReceiveFrame(
          lap.isEven ? near : far,
          Frame(
            type: FrameType.transport,
            payload: env.withTtl(env.ttl - lap * 3).encode(),
          ).encode(),
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(radio.sent, hasLength(1));
    });

    test('what we write goes out unlimited, what we signal does not',
        () async {
      await h.service.sendText(h.peer.pubHex, 'hello');
      await h.service.sendReaction(
        h.peer.pubHex,
        '00' * 16,
        '👍',
        add: true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(radio.sent, isNotEmpty);
      for (final env in radio.sent) {
        expect(env.ttl, TransportEnvelope.textTtl);
        expect(env.initialTtl, TransportEnvelope.textTtl);
      }
      radio.sent.clear();

      await h.service.requestMediaAgain(h.peer.pubHex, '11' * 16);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(radio.sent.single.ttl, TransportEnvelope.defaultTtl);
      expect(radio.sent.single.initialTtl, TransportEnvelope.defaultTtl);
    });

    test('a text whose budget a relay cut is filed without a made-up hop count',
        () async {
      // The harness always delivers with ttl 7: what is left once an older
      // build has relayed it.
      await h.direct(
        InnerPayloadType.text,
        Uint8List.fromList(utf8.encode('from afar')),
        msgId:
            TransportEnvelope.newMsgId(initialTtl: TransportEnvelope.textTtl),
      );
      final filed =
          h.container.read(messagesControllerProvider)[h.peer.pubHex]!.single;
      expect(filed.text, 'from afar');
      expect(filed.route, MessageRoute.mesh);
      expect(filed.routeHops, isNull);
    });
  });
}
