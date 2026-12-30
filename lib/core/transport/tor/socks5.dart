import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Tor could not carry this, and nothing else was tried.
class TorUnavailable implements Exception {
  const TorUnavailable(this.reason, {this.portGone = false});

  final String reason;

  /// Nothing answers on tor's own port: it is tor that is down, not the road
  /// beyond it.
  final bool portGone;

  @override
  String toString() => 'Tor: $reason';
}

/// A TLS connection to [host]:[port] through the SOCKS5 proxy on
/// [proxyPort] of this phone (RFC 1928, RFC 1929).
///
/// The name goes to the proxy unresolved: looking it up here would tell the
/// network's DNS server which relay this phone is about to talk to.
///
/// [circuit] is sent as the user name. Tor checks no password; it keeps
/// streams with different names on different circuits (`IsolateSOCKSAuth`, on
/// by default), which is what separates our reading from our writing.
///
/// TLS only: the last computer on a Tor circuit sees whatever is not encrypted
/// beyond it. [acceptForTests] lets a self-signed certificate through; the app
/// never sets it.
Future<SecureSocket> connectThroughSocks({
  required int proxyPort,
  required String host,
  required int port,
  required String circuit,
  bool Function(X509Certificate)? acceptForTests,
  Duration localTimeout = const Duration(seconds: 5),
}) async {
  final Socket socket;
  try {
    socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      proxyPort,
      timeout: localTimeout,
    );
  } on SocketException catch (e) {
    throw TorUnavailable('no answer on its port: ${e.message}', portGone: true);
  }
  final reader = _Reader(socket);
  try {
    final name = utf8.encode(host);
    final user = utf8.encode(circuit);
    if (name.isEmpty || name.length > 255 || user.isEmpty || user.length > 255) {
      throw const TorUnavailable('name too long');
    }
    socket.add(const [5, 1, 2]);
    final method = await reader.take(2).timeout(localTimeout);
    if (method[0] != 5 || method[1] != 2) {
      throw const TorUnavailable('the proxy takes no circuit name');
    }
    socket.add([1, user.length, ...user, 1, 0x30]);
    final auth = await reader.take(2).timeout(localTimeout);
    if (auth[1] != 0) throw const TorUnavailable('circuit name refused');

    socket.add([5, 1, 0, 3, name.length, ...name, port >> 8, port & 0xFF]);
    // No timeout of its own: building a circuit takes what it takes, and the
    // caller has a limit on the whole connection.
    final head = await reader.take(4);
    if (head[0] != 5 || head[1] != 0) {
      throw TorUnavailable('$host not reached (${_reply(head[1])})');
    }
    final addressLength = switch (head[3]) {
      1 => 4,
      4 => 16,
      3 => (await reader.take(1))[0],
      _ => throw const TorUnavailable('malformed answer'),
    };
    await reader.take(addressLength + 2);
    // Nothing of the far end can have arrived: it speaks TLS, where the
    // client goes first.
    reader.letGo();
    return await SecureSocket.secure(
      socket,
      host: host,
      onBadCertificate: acceptForTests,
    );
  } catch (_) {
    socket.destroy();
    rethrow;
  }
}

String _reply(int code) => switch (code) {
      1 => 'general failure',
      2 => 'not allowed',
      3 => 'network unreachable',
      4 => 'host unreachable',
      5 => 'connection refused',
      6 => 'timed out',
      _ => 'code $code',
    };

/// Exactly so many bytes at a time off a socket, and then the socket back.
class _Reader {
  _Reader(Socket socket) {
    _sub = socket.listen(
      (data) {
        _got.add(data);
        _serve();
      },
      onError: (Object e) => _fail(TorUnavailable('$e')),
      onDone: () => _fail(const TorUnavailable('connection closed')),
    );
  }

  late final StreamSubscription<Uint8List> _sub;
  final BytesBuilder _got = BytesBuilder();
  Completer<Uint8List>? _waiting;
  int _want = 0;
  TorUnavailable? _failed;

  Future<Uint8List> take(int n) {
    final waiting = _waiting = Completer<Uint8List>();
    _want = n;
    _serve();
    if (!waiting.isCompleted && _failed != null) _fail(_failed!);
    return waiting.future;
  }

  void _serve() {
    final waiting = _waiting;
    if (waiting == null || waiting.isCompleted || _got.length < _want) return;
    final all = _got.takeBytes();
    _got.add(Uint8List.sublistView(all, _want));
    waiting.complete(Uint8List.sublistView(all, 0, _want));
  }

  void _fail(TorUnavailable why) {
    _failed = why;
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) waiting.completeError(why);
  }

  /// [SecureSocket.secure] takes the subscription over; paused is how it
  /// wants it.
  void letGo() => _sub.pause();
}
