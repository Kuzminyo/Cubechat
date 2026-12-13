import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/util/platform_info.dart';

/// The home-screen widget's half on the platform side
/// (docs/superpowers/specs/2026-12-13-home-widget-design.md).
///
/// Three calls, all fire-and-forget: the widget is a picture the launcher
/// draws, and nothing in the app waits on it. Each one ends with the platform
/// asking its widgets to redraw — `AppWidgetManager` on Android,
/// `WidgetCenter.reloadAllTimelines` on iPhone.
///
/// A phone only: a computer has no home screen widget and no channel, so on
/// every other platform this does nothing rather than throw.
class HomeWidgetBridge {
  const HomeWidgetBridge();

  static const _channel = MethodChannel('cubechat/home_widget');

  bool get _available => PlatformInfo.isMobile;

  /// The labels and the caption, as JSON the platform reads with no Flutter
  /// running. See [HomeWidgetState].
  Future<void> setState(HomeWidgetState state) => _call(
        'setState',
        <String, Object?>{'json': jsonEncode(state.toJson())},
      );

  /// The map picture, as PNG — or null to take it away.
  Future<void> setMap(Uint8List? png) =>
      _call('setMap', <String, Object?>{'png': png});

  /// Everything the widget knows, gone. For a wipe.
  Future<void> clear() => _call('clear', null);

  Future<void> _call(String method, Object? arguments) async {
    if (!_available) return;
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // A build whose native half predates the widget. Nothing to draw on.
    } catch (e) {
      debugPrint('HomeWidget $method failed: $e');
    }
  }
}

/// What the widget draws besides the map: its four labels in the app's own
/// language.
///
/// Not the time the map was taken: the platform reads that from the picture
/// file's own modification time and formats it with the phone's clock
/// settings. Kept here it would be lost at every restart, since the app does
/// not remember when it last photographed the map.
@immutable
class HomeWidgetState {
  const HomeWidgetState({
    required this.radio,
    required this.airdrop,
    required this.qr,
    required this.map,
  });

  final String radio;
  final String airdrop;
  final String qr;
  final String map;

  Map<String, Object?> toJson() => <String, Object?>{
        'radio': radio,
        'airdrop': airdrop,
        'qr': qr,
        'map': map,
      };

  @override
  bool operator ==(Object other) =>
      other is HomeWidgetState &&
      other.radio == radio &&
      other.airdrop == airdrop &&
      other.qr == qr &&
      other.map == map;

  @override
  int get hashCode => Object.hash(radio, airdrop, qr, map);
}

final homeWidgetBridgeProvider =
    Provider<HomeWidgetBridge>((ref) => const HomeWidgetBridge());
