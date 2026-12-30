import 'package:flutter/services.dart';

import '../../util/platform_info.dart';

/// How far tor has got.
class TorStatus {
  const TorStatus({required this.progress, required this.socksPort});

  /// Tor's own bootstrap percentage; at 100 it can carry something.
  final int progress;

  /// The SOCKS port on this phone's loopback, or 0 while there is none.
  final int socksPort;

  bool get ready => progress >= 100 && socksPort > 0;
}

/// The tor inside the app: `CubechatTorPlugin.kt` and `CubechatTorPlugin.swift`,
/// each around the Tor Project's own C tor. Phones only — the desktop builds
/// carry none.
class TorEngine {
  const TorEngine();

  static const MethodChannel _channel = MethodChannel('cubechat/tor');

  bool get available => PlatformInfo.isMobile;

  /// Safe to call when it is already running.
  Future<void> start() => _channel.invokeMethod<void>('start');

  /// Takes tor off the network. It stays in memory: `TorRunner.swift` says why.
  Future<void> stop() => _channel.invokeMethod<void>('stop');

  /// Gives a running tor new ports, for when the old ones stopped answering.
  Future<void> reopen() => _channel.invokeMethod<void>('reopen');

  Future<TorStatus> status() async {
    final raw = await _channel.invokeMapMethod<String, Object?>('status');
    return TorStatus(
      progress: raw?['progress'] as int? ?? 0,
      socksPort: raw?['socksPort'] as int? ?? 0,
    );
  }
}
