import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cubechat/core/transport/tor/tor_engine.dart';

/// One connection somebody asked the fake tor for.
typedef TorStream = ({String circuit, String host, int port});

/// A SOCKS5 proxy that wants a user name, as tor's does, and takes every name
/// it is given to [target] on this machine.
class FakeSocks {
  FakeSocks._(this._server, this.target);

  final ServerSocket _server;
  final int target;
  final List<TorStream> streams = [];

  int get port => _server.port;

  static Future<FakeSocks> start({required int target}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final socks = FakeSocks._(server, target);
    server.listen((s) => unawaited(socks._serve(s)));
    return socks;
  }

  Future<void> close() => _server.close();

  Future<void> _serve(Socket client) async {
    final got = <int>[];
    var stage = 0;
    var circuit = '';
    Socket? far;
    client.listen(
      (data) async {
        if (far != null) {
          far!.add(data);
          return;
        }
        got.addAll(data);
        if (stage == 0 && got.length >= 2 + got[1]) {
          got.removeRange(0, 2 + got[1]);
          stage = 1;
          client.add([5, 2]);
        } else if (stage == 1 && got.length >= 2 && got.length >= 3 + got[1]) {
          final n = got[1];
          circuit = utf8.decode(got.sublist(2, 2 + n));
          got.clear();
          stage = 2;
          client.add([1, 0]);
        } else if (stage == 2 && got.length >= 5 && got.length >= 7 + got[4]) {
          final n = got[4];
          streams.add(
            (
              circuit: circuit,
              host: utf8.decode(got.sublist(5, 5 + n)),
              port: got[5 + n] << 8 | got[6 + n],
            ),
          );
          got.clear();
          final socket = await Socket.connect('127.0.0.1', target);
          far = socket;
          socket.listen(
            client.add,
            onDone: client.destroy,
            onError: (_) => client.destroy(),
          );
          // In two pieces, the way a slow proxy might.
          client.add([5, 0, 0]);
          await client.flush();
          client.add([1, 0, 0, 0, 0, 0, 0]);
        }
      },
      onDone: () => far?.destroy(),
      onError: (_) => far?.destroy(),
    );
  }
}

/// A tor whose progress and port the test sets.
class FakeTorEngine extends TorEngine {
  FakeTorEngine({this.progress = 100, this.socksPort = 0});

  int progress;
  int socksPort;
  bool broken = false;
  final List<String> calls = [];

  /// What [reopen] does to it.
  void Function()? onReopen;

  @override
  bool get available => true;

  @override
  Future<void> start() async {
    calls.add('start');
    if (broken) throw StateError('no tor today');
  }

  @override
  Future<void> stop() async => calls.add('stop');

  @override
  Future<void> reopen() async {
    calls.add('reopen');
    onReopen?.call();
  }

  @override
  Future<TorStatus> status() async =>
      TorStatus(progress: progress, socksPort: socksPort);
}

/// `relay.test`, signed by itself until 2126. Made for these tests and good
/// for nothing else.
const fakeRelayHost = 'relay.test';

SecurityContext fakeRelayContext() => SecurityContext()
  ..useCertificateChainBytes(_pem(_certificate))
  ..usePrivateKeyBytes(_pem(_key));

/// This certificate and no other. By hand, because macOS refuses one that is
/// valid for a century even when told to trust it.
bool isFakeRelay(X509Certificate c) => c.pem.trim() == _certificate.trim();

Uint8List _pem(String s) => Uint8List.fromList(utf8.encode(s));

const _certificate = '''
-----BEGIN CERTIFICATE-----
MIIBdjCCAR2gAwIBAgIUA9qQOtq+1KX2oXeEBC8uAhoruDowCgYIKoZIzj0EAwIw
FTETMBEGA1UEAwwKcmVsYXkudGVzdDAgFw0yNjEyMzAxNDEyMzlaGA8yMTI2MTIw
NjE0MTIzOVowFTETMBEGA1UEAwwKcmVsYXkudGVzdDBZMBMGByqGSM49AgEGCCqG
SM49AwEHA0IABG2APRcWiHwRGrDN/rxBborhiylTjcD194fNRHfAWNZmx/gYJZFM
GlFL9pvs4Bp8AejQ4ltiu7tv2ie5PkY/W6CjSTBHMB0GA1UdDgQWBBSq5bPJ6Nb0
+1gjQ9UT2AKmGOtRLjAPBgNVHRMBAf8EBTADAQH/MBUGA1UdEQQOMAyCCnJlbGF5
LnRlc3QwCgYIKoZIzj0EAwIDRwAwRAIgPNUluZ2WJ5ctZhcexF4CdIpD7XlLXEuF
6GQ8Gbux9ZUCIGJLLbNvVm6xZlv/a6jBZX85OyM27SRoS+SL8r/5jgQo
-----END CERTIFICATE-----
''';

const _key = '''
-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg0GuchifnaHzJ2N13
rSYv5ovxgQ497HtZPDicqFqVICuhRANCAARtgD0XFoh8ERqwzf68QW6K4YspU43A
9feHzUR3wFjWZsf4GCWRTBpRS/ab7OAafAHo0OJbYru7b9onuT5GP1ug
-----END PRIVATE KEY-----
''';
