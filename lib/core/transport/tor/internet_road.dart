import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../util/debug_log.dart';
import 'socks5.dart';
import 'tor_engine.dart';

enum TorState { off, starting, ready, failed }

/// Which circuit a connection goes by. Streams with different names never
/// share one, so whoever runs the far end sees them come from different places.
abstract final class Circuit {
  /// Reading our own mail. A relay asks for proof of our key there (NIP-42),
  /// so it knows whose connection this is.
  static const String inbox = 'inbox';

  /// Writing to others. Never proves a key and never subscribes: on the
  /// [inbox] connection the relay would know who sent every message in it.
  static const String outbox = 'outbox';

  /// Requests signed with the account's key: push, calls, Cube ID.
  static const String account = 'account';

  /// The area chat, which must not be tied to the account.
  static const String area = 'area';

  static const String radio = 'radio';

  /// Everything that names nobody.
  static const String plain = 'plain';
}

/// The one way out to the internet for relays and for our own servers: direct,
/// or through Tor.
///
/// **It fails closed.** With Tor chosen, a connection waits for tor or fails;
/// nothing here ever falls back to a direct one. The same while the choice has
/// not been read from storage yet.
///
/// What does not come this way, and the settings screen says so: calls (WebRTC
/// is UDP, which Tor does not carry), map tiles, and the push services of Apple
/// and Google, which are the system's own connections.
///
/// A process-wide object rather than a provider because the plain functions
/// that make the HTTP requests have no `ref`.
class InternetRoad extends ChangeNotifier {
  InternetRoad({
    TorEngine engine = const TorEngine(),
    @visibleForTesting bool Function(X509Certificate)? acceptForTests,
    Duration decisionTimeout = const Duration(seconds: 15),
    Duration readyTimeout = const Duration(seconds: 60),
    Duration pollEvery = const Duration(milliseconds: 500),
  })  : _engine = engine,
        _acceptForTests = acceptForTests,
        _decisionTimeout = decisionTimeout,
        _readyTimeout = readyTimeout,
        _pollEvery = pollEvery;

  static InternetRoad instance = InternetRoad();

  final TorEngine _engine;
  final bool Function(X509Certificate)? _acceptForTests;
  final Duration _decisionTimeout;

  /// How long one connection waits for tor to come up. A first start fetches
  /// the network's directory and takes tens of seconds; later ones have it.
  final Duration _readyTimeout;
  final Duration _pollEvery;

  bool? _overTor;
  final Completer<void> _decided = Completer<void>();

  int _port = 0;
  int _progress = 0;
  TorState _state = TorState.off;
  Completer<void> _ready = Completer<void>();
  bool _bringingUp = false;

  final Set<WebSocketChannel> _open = {};

  /// Whether this device carries a tor at all.
  bool get canUseTor => _engine.available;

  bool get overTor => _overTor ?? false;
  TorState get state => _state;
  int get progress => _progress;

  /// Completes when Tor can carry something; at once when it is not used.
  Future<void> get ready => overTor ? _ready.future : Future<void>.value();

  /// A limit meant for a direct connection, as long as Tor needs it to be:
  /// three computers in between, and possibly a circuit to build first.
  Duration patience(Duration direct) => overTor ? direct * 4 : direct;

  /// The person's choice. Everything already open the other way is closed;
  /// whoever owned it dials again and comes back the new way.
  void choose({required bool overTor}) {
    if (_overTor == overTor) return;
    final changed = _overTor != null;
    _overTor = overTor;
    if (!_decided.isCompleted) _decided.complete();
    if (changed) {
      for (final channel in _open.toList()) {
        unawaited(channel.sink.close().then<void>((_) {}, onError: (_) {}));
      }
      _open.clear();
    }
    if (overTor) {
      unawaited(_bringUp());
    } else {
      _notReady(TorState.off);
      if (changed) unawaited(_quietly(_engine.stop));
    }
  }

  // --------------------------------------------------------------- dialling

  WebSocketChannel open(Uri uri, {required String circuit}) {
    // The browser has its own socket, and no tor. A direct one is made the way
    // it always was; the third way covers Tor and "not known yet".
    final channel = kIsWeb || _overTor == false
        ? WebSocketChannel.connect(uri)
        : IOWebSocketChannel(_webSocket(uri, circuit));
    _open.add(channel);
    unawaited(
      channel.sink.done.then<void>(
        (_) => _open.remove(channel),
        onError: (Object _) => _open.remove(channel),
      ),
    );
    return channel;
  }

  Future<WebSocket> _webSocket(Uri uri, String circuit) async {
    final client = await httpClient(circuit: circuit);
    final way = _overTor;
    try {
      final socket =
          await WebSocket.connect(uri.toString(), customClient: client);
      if (_overTor != way) {
        unawaited(socket.close());
        throw const TorUnavailable('the choice changed meanwhile');
      }
      return socket;
    } finally {
      // The socket is no longer the client's once upgraded.
      client.close();
    }
  }

  /// An [HttpClient] that goes the chosen way. The caller closes it.
  /// [timeout] is what a direct connection may take.
  Future<HttpClient> httpClient({
    required String circuit,
    Duration? timeout,
  }) async {
    await _decided.future.timeout(
      _decisionTimeout,
      onTimeout: () =>
          throw const TorUnavailable('settings not read, not going direct'),
    );
    final client = HttpClient();
    if (!overTor) {
      client.connectionTimeout = timeout;
      return client;
    }
    client.connectionFactory = (uri, proxyHost, proxyPort) async {
      // The client looks at the socket a moment after it gets this; one that
      // failed at once would count as an error nobody handled.
      final dialled = _dial(uri, circuit)..ignore();
      return ConnectionTask.fromSocket(dialled, () {});
    };
    return client;
  }

  Future<SecureSocket> _dial(Uri uri, String circuit) async {
    if (uri.scheme != 'https' && uri.scheme != 'wss') {
      throw TorUnavailable('${uri.host} is not encrypted, not sent');
    }
    await ready.timeout(
      _readyTimeout,
      onTimeout: () => throw TorUnavailable('still starting ($_progress%)'),
    );
    if (!overTor) {
      throw const TorUnavailable('the choice changed meanwhile');
    }
    final port = _port;
    try {
      return await connectThroughSocks(
        proxyPort: port,
        host: uri.host,
        // `Uri` knows no default port for wss, and `WebSocket.connect` hands
        // the 0 on. Every relay in the list failed on it, 2026-12-30.
        port: uri.port == 0 ? 443 : uri.port,
        circuit: circuit,
        acceptForTests: _acceptForTests,
      );
    } on TorUnavailable catch (e) {
      if (e.portGone) _portGone(port);
      rethrow;
    }
  }

  // --------------------------------------------------------------- the engine

  /// iOS takes a suspended app's listening sockets away, so tor comes back to
  /// the foreground running and deaf. Found out here, by the first connection
  /// after it.
  void _portGone(int port) {
    if (!overTor || port != _port || _state != TorState.ready) return;
    DebugLog.instance.log('TOR', 'its port stopped answering, reopening');
    _notReady(TorState.starting);
    unawaited(_bringUp(again: true));
  }

  Future<void> _bringUp({bool again = false}) async {
    if (_bringingUp) return;
    _bringingUp = true;
    _notReady(TorState.starting);
    final took = Stopwatch()..start();
    var failures = 0;
    try {
      if (again) await _quietly(_engine.reopen);
      while (overTor) {
        try {
          await _engine.start();
          final status = await _engine.status();
          if (!overTor) break;
          failures = 0;
          if (status.ready) {
            _port = status.socksPort;
            _progress = 100;
            _state = TorState.ready;
            if (!_ready.isCompleted) _ready.complete();
            notifyListeners();
            DebugLog.instance
                .log('TOR', 'ready after ${took.elapsedMilliseconds} ms');
            return;
          }
          if (_state != TorState.starting || status.progress != _progress) {
            _state = TorState.starting;
            _progress = status.progress;
            notifyListeners();
          }
          // Quick while somebody is likely watching the percentage, then
          // rarely: with no network it can stay like this for hours.
          await Future<void>.delayed(
            took.elapsed < const Duration(minutes: 1)
                ? _pollEvery
                : _pollEvery * 10,
          );
        } catch (e) {
          failures++;
          // Once can be a moment's trouble; not worth alarming anybody.
          if (failures == 1) {
            await Future<void>.delayed(_pollEvery * 2);
            continue;
          }
          if (_state != TorState.failed) {
            DebugLog.instance.log('TOR', 'did not start: $e');
            _state = TorState.failed;
            notifyListeners();
          }
          // Suspended while it was still coming up, tor lost the port it is
          // asked on, and no connection will ever find that out for us.
          await _quietly(_engine.reopen);
          await Future<void>.delayed(_pollEvery * 20);
        }
      }
    } finally {
      _bringingUp = false;
    }
    // Turned off while it was starting.
    await _quietly(_engine.stop);
    if (overTor) unawaited(_bringUp());
  }

  void _notReady(TorState state) {
    _port = 0;
    _progress = 0;
    _state = state;
    if (_ready.isCompleted) _ready = Completer<void>();
    notifyListeners();
  }

  Future<void> _quietly(Future<void> Function() what) async {
    if (!_engine.available) return;
    try {
      await what();
    } catch (e) {
      DebugLog.instance.log('TOR', '$e');
    }
  }
}
