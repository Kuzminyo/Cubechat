import 'dart:async';
import 'dart:ui' as ui;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/locale/locale_controller.dart';
import '../../../l10n/app_localizations.dart';
import '../../profile/data/app_lock_controller.dart';
import 'home_widget_bridge.dart';

/// Keeps the home-screen widget in step with the app
/// (docs/superpowers/specs/2026-12-13-home-widget-design.md).
///
/// It owns three decisions and nothing else: the labels follow the app's
/// language, the map picture follows the map screen at most once every
/// [snapshotEvery], and **no picture exists while the app lock is on** — the
/// widget is on the home screen, readable by anyone holding the phone, and
/// the dots on that map are where somebody's friends are. A lock that the
/// home screen walks around would be decoration.
class HomeWidgetSync {
  HomeWidgetSync({
    required HomeWidgetBridge bridge,
    DateTime Function() clock = DateTime.now,
    Future<bool> Function()? online,
    Future<Uint8List?> Function(Uint8List png)? crop,
  })  : _bridge = bridge,
        _clock = clock,
        _online = online ?? _hasNetwork,
        _crop = crop ?? cropForWidget;

  final HomeWidgetBridge _bridge;
  final DateTime Function() _clock;
  final Future<bool> Function() _online;
  final Future<Uint8List?> Function(Uint8List png) _crop;

  /// How often the map may be photographed for the widget.
  ///
  /// The snapshot is a native capture plus a decode, crop and PNG encode of a
  /// full-screen image — tens of milliseconds and a dozen megabytes for a
  /// moment, on the thread the map is drawn on. Every camera stop would be
  /// that cost on every pan. Friends' pins move on a minutes scale (a pin
  /// expires after six without an update), so two minutes loses nothing the
  /// picture could have shown.
  static const Duration snapshotEvery = Duration(minutes: 2);

  /// The picture's size: a 4×2 widget is twice as wide as it is tall, and
  /// 720 wide is sharp on a phone's widget without being a bitmap the
  /// launcher's process has to think about.
  static const int width = 720;
  static const int height = 360;

  Locale _locale = const Locale('en');
  bool _locked = false;
  DateTime? _lastAttempt;
  HomeWidgetState? _published;

  void setLocale(Locale locale) {
    _locale = locale;
    unawaited(_publishState());
  }

  /// The app lock went on or off. On takes the picture away at once —
  /// whatever this run remembers, since the picture on disk may be from an
  /// earlier one.
  void setLocked(bool locked) {
    _locked = locked;
    if (locked) unawaited(_bridge.setMap(null));
  }

  /// Whether the map screen should take a picture now. Asked *before* the
  /// snapshot, so a refused one costs nothing.
  bool get wantsMapSnapshot {
    if (_locked) return false;
    final last = _lastAttempt;
    return last == null || _clock().difference(last) >= snapshotEvery;
  }

  /// A picture of the map as it is on screen, PNG, from
  /// `GoogleMapController.takeSnapshot`.
  ///
  /// Dropped without a network: Google draws an empty grey grid then, and
  /// that would replace the last picture that showed anything.
  Future<void> offerMapSnapshot(Uint8List png) async {
    if (!wantsMapSnapshot) return;
    _lastAttempt = _clock();
    if (!await _online()) return;
    final cropped = await _crop(png);
    // The lock may have come on while this was being cropped.
    if (cropped == null || _locked) return;
    await _bridge.setMap(cropped);
  }

  /// After a wipe: no picture, no memory of one, and the labels written back
  /// so the widget does not fall back to English.
  Future<void> wiped() async {
    _lastAttempt = null;
    _published = null;
    await _bridge.clear();
    await _publishState();
  }

  Future<void> _publishState() async {
    final t = lookupAppLocalizations(_locale);
    final state = HomeWidgetState(
      radio: t.contactProfileRadio,
      airdrop: t.airdropTab,
      // The same two letters in every language the app speaks.
      qr: 'QR',
      map: t.navMap,
    );
    if (state == _published) return;
    _published = state;
    await _bridge.setState(state);
  }

  static Future<bool> _hasNetwork() async {
    try {
      final results = await Connectivity().checkConnectivity();
      return results.any((r) => r != ConnectivityResult.none);
    } catch (_) {
      // No answer is not proof of no network; the picture is worth trying.
      return true;
    }
  }

  /// The middle of [png] at 2:1, scaled to [width] × [height].
  ///
  /// The middle because the map's padding is symmetric on purpose (see the
  /// comment on it in `people_map_screen.dart`), so the camera target — the
  /// person last focused on — sits in the centre of the snapshot.
  static Future<Uint8List?> cropForWidget(Uint8List png) async {
    ui.Image? source;
    ui.Image? out;
    try {
      final codec = await ui.instantiateImageCodec(png);
      source = (await codec.getNextFrame()).image;
      final w = source.width.toDouble();
      final h = source.height.toDouble();
      var cropWidth = w;
      var cropHeight = w * height / width;
      if (cropHeight > h) {
        cropHeight = h;
        cropWidth = h * width / height;
      }
      final from = Rect.fromCenter(
        center: Offset(w / 2, h / 2),
        width: cropWidth,
        height: cropHeight,
      );
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawImageRect(
        source,
        from,
        Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
        ui.Paint()..filterQuality = ui.FilterQuality.medium,
      );
      out = await recorder.endRecording().toImage(width, height);
      final data = await out.toByteData(format: ui.ImageByteFormat.png);
      return data?.buffer.asUint8List();
    } catch (e) {
      debugPrint('HomeWidget crop failed: $e');
      return null;
    } finally {
      source?.dispose();
      out?.dispose();
    }
  }
}

final homeWidgetSyncProvider = Provider<HomeWidgetSync>((ref) {
  final sync = HomeWidgetSync(bridge: ref.watch(homeWidgetBridgeProvider));
  ref.listen<Locale>(
    localeControllerProvider,
    (_, locale) => sync.setLocale(locale),
    fireImmediately: true,
  );
  ref.listen<bool>(
    appLockControllerProvider.select((s) => s.enabled),
    (_, on) => sync.setLocked(on),
    fireImmediately: true,
  );
  return sync;
});
