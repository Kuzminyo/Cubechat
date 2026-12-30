import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cubechat/core/transport/nostr/nostr_event.dart';
import 'package:cubechat/core/transport/nostr/nostr_signer.dart';
import 'package:cubechat/core/transport/nostr/nostr_transport.dart';
import 'package:cubechat/core/transport/nostr/websocket_relay_client.dart';
import 'package:cubechat/core/transport/tor/internet_road.dart';
import 'package:cubechat/core/transport/tor/socks5.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_tor.dart';

/// A relay behind TLS that asks every connection who it is, as ours does.
class _Relay {
  _Relay._(this._server);

  final HttpServer _server;
  int get port => _server.port;
  int connections = 0;

  /// What each connection sent, in the order they were opened.
  final List<List<List<dynamic>>> heard = [];

  static Future<_Relay> start() async {
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      fakeRelayContext(),
    );
    final relay = _Relay._(server);
    server.listen((request) async {
      if (!WebSocketTransformer.isUpgradeRequest(request)) {
        request.response.write('hello');
        await request.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(request);
      relay.connections++;
      final said = <List<dynamic>>[];
      relay.heard.add(said);
      ws.add(jsonEncode(['AUTH', 'challenge-${relay.connections}']));
      ws.listen((raw) {
        final m = jsonDecode(raw as String) as List<dynamic>;
        said.add(m);
        if (m[0] == 'EVENT' || m[0] == 'AUTH') {
          final id = (m[1] as Map<String, dynamic>)['id'];
          ws.add(jsonEncode(['OK', id, true, '']));
        }
      });
    });
    return relay;
  }

  Future<void> close() => _server.close(force: true);
}

Future<void> _until(bool Function() what) async {
  for (var i = 0; i < 200 && !what(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(what(), isTrue);
}

void main() {
  late _Relay relay;
  late FakeSocks socks;
  late FakeTorEngine engine;
  late InternetRoad road;
  final uri = Uri.parse('wss://$fakeRelayHost/geo');

  setUp(() async {
    relay = await _Relay.start();
    socks = await FakeSocks.start(target: relay.port);
    engine = FakeTorEngine(socksPort: socks.port);
    road = InternetRoad(
      engine: engine,
      acceptForTests: isFakeRelay,
      decisionTimeout: const Duration(milliseconds: 200),
      readyTimeout: const Duration(milliseconds: 300),
      pollEvery: const Duration(milliseconds: 10),
    );
  });

  tearDown(() async {
    road.choose(overTor: false);
    await socks.close();
    await relay.close();
  });

  test('a socket goes through tor, by name and by circuit', () async {
    road.choose(overTor: true);
    final a = road.open(uri, circuit: Circuit.inbox);
    final b = road.open(uri, circuit: Circuit.outbox);
    await Future.wait([a.ready, b.ready]);
    expect(socks.streams, [
      (circuit: 'inbox', host: fakeRelayHost, port: 443),
      (circuit: 'outbox', host: fakeRelayHost, port: 443),
    ]);
    expect(await a.stream.first, contains('AUTH'));
    b.sink.add(jsonEncode(['REQ', 'x']));
    await _until(() => relay.heard.any((c) => c.isNotEmpty));
    await a.sink.close();
    await b.sink.close();
  });

  test('so does a plain request', () async {
    road.choose(overTor: true);
    final client = await road.httpClient(circuit: Circuit.account);
    final response =
        await (await client.getUrl(Uri.https(fakeRelayHost, '/turn'))).close();
    expect(await utf8.decodeStream(response), 'hello');
    expect(socks.streams.single.circuit, 'account');
    client.close();
  });

  test('a certificate nobody vouches for is refused', () async {
    final strict = InternetRoad(engine: engine)..choose(overTor: true);
    addTearDown(() => strict.choose(overTor: false));
    final client = await strict.httpClient(circuit: Circuit.plain);
    await expectLater(
      client.getUrl(Uri.https(fakeRelayHost, '/')),
      throwsA(isA<HandshakeException>()),
    );
    client.close(force: true);
  });

  group('nothing goes out', () {
    // The server's real address: a direct connection would get there.
    Uri real() => Uri.parse('wss://127.0.0.1:${relay.port}/');

    test('before the choice is known', () async {
      await expectLater(
        road.httpClient(circuit: Circuit.plain),
        throwsA(isA<TorUnavailable>()),
      );
      await expectLater(
        road.open(real(), circuit: Circuit.inbox).ready,
        throwsA(anything),
      );
      expect(relay.connections, 0);
    });

    test('while tor is coming up, or cannot', () async {
      engine.progress = 45;
      road.choose(overTor: true);
      await expectLater(
        road.open(real(), circuit: Circuit.inbox).ready,
        throwsA(anything),
      );
      expect(road.state, TorState.starting);
      expect(road.progress, 45);
      engine.broken = true;
      await _until(() => road.state == TorState.failed);
      await expectLater(
        road.open(real(), circuit: Circuit.inbox).ready,
        throwsA(anything),
      );
      expect(relay.connections, 0);
      expect(socks.streams, isEmpty);
    });

    test('without encryption, where the last computer could read it', () async {
      road.choose(overTor: true);
      await expectLater(
        road.open(Uri.parse('ws://$fakeRelayHost'), circuit: 'x').ready,
        throwsA(anything),
      );
      expect(socks.streams, isEmpty);
    });
  });

  test('a port that stopped answering is opened again', () async {
    road.choose(overTor: true);
    await road.ready;
    await socks.close();
    final again = await FakeSocks.start(target: relay.port);
    addTearDown(again.close);
    engine.onReopen = () => engine.socksPort = again.port;
    await expectLater(
      road.open(uri, circuit: Circuit.inbox).ready,
      throwsA(anything),
    );
    await _until(() => road.state == TorState.ready);
    expect(engine.calls, contains('reopen'));
    final channel = road.open(uri, circuit: Circuit.inbox);
    await channel.ready;
    expect(again.streams, hasLength(1));
    await channel.sink.close();
  });

  test('so is one lost while tor was still coming up', () async {
    engine.broken = true;
    engine.onReopen = () => engine.broken = false;
    road.choose(overTor: true);
    await _until(() => road.state == TorState.ready);
    expect(engine.calls, contains('reopen'));
  });

  test('turning it on closes what was open directly', () async {
    final plain = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => plain.close(force: true));
    var closed = false;
    plain.listen((r) async {
      final ws = await WebSocketTransformer.upgrade(r);
      ws.listen((_) {}, onDone: () => closed = true);
    });
    road.choose(overTor: false);
    final channel = road.open(
      Uri.parse('ws://127.0.0.1:${plain.port}'),
      circuit: Circuit.radio,
    );
    await channel.ready;
    channel.stream.listen((_) {});
    road.choose(overTor: true);
    await _until(() => closed);
    road.choose(overTor: false);
    expect(engine.calls.last, 'stop');
  });

  test('the relay is never told whose the writing connection is', () async {
    road.choose(overTor: true);
    final me = await Secp256k1NostrSigner.deriveFromSeed(
      Uint8List(32)..fillRange(0, 32, 5),
    );
    final url = uri.toString();
    final client = WebSocketNostrRelayClient(
      relayUrls: [url],
      authSigner: me,
      connect: (u) => road.open(u, circuit: Circuit.inbox),
      outbox: (meter) => WebSocketNostrRelayClient(
        relayUrls: [url],
        linkQuality: meter,
        connect: (u) => road.open(u, circuit: Circuit.outbox),
      ),
    );
    addTearDown(client.dispose);
    final mail = client.subscribe(recipientPubkeyHex: me.npubHex).listen((_) {});
    addTearDown(mail.cancel);
    client.start();
    await _until(() => client.states[url] == RelayState.connected);

    Future<NostrEvent> to(String recipient) async {
      final stranger = await Secp256k1NostrSigner.deriveFromSeed(
        Uint8List(32)..fillRange(0, 32, 9),
      );
      return stranger.sign(
        NostrEvent(
          pubkey: stranger.npubHex,
          createdAt: 1,
          kind: 1059,
          tags: [
            [kRecipientTag, recipient],
          ],
          content: 'x',
        ),
      );
    }

    expect((await client.publish(await to('ab' * 32))).accepted, 1);
    expect((await client.publish(await to(me.npubHex))).accepted, 1);
    await _until(() => relay.heard.any((c) => c.any((m) => m[0] == 'AUTH')));

    String recipientOf(List<dynamic> m) => NostrEvent.fromJson(
          m[1] as Map<String, dynamic>,
        ).firstTagValue(kRecipientTag)!;
    List<String> written(List<List<dynamic>> c) =>
        [for (final m in c.where((m) => m[0] == 'EVENT')) recipientOf(m)];

    expect(relay.heard, hasLength(2));
    final reading =
        relay.heard.singleWhere((c) => c.any((m) => m[0] == 'AUTH'));
    final writing = relay.heard.singleWhere((c) => !identical(c, reading));
    expect(reading.any((m) => m[0] == 'REQ'), isTrue);
    expect(written(reading), [me.npubHex], reason: 'our own other devices');
    expect(written(writing), ['ab' * 32]);
    expect(writing.map((m) => m[0]).toSet(), {'EVENT'});
  });
}
