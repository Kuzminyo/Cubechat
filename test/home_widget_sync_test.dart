import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cubechat/features/home_widget/data/home_widget_bridge.dart';
import 'package:cubechat/features/home_widget/data/home_widget_sync.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records what would have reached the platform.
class _Bridge extends HomeWidgetBridge {
  final states = <HomeWidgetState>[];
  final maps = <Uint8List?>[];
  int clears = 0;

  @override
  Future<void> setState(HomeWidgetState state) async => states.add(state);

  @override
  Future<void> setMap(Uint8List? png) async => maps.add(png);

  @override
  Future<void> clear() async => clears++;
}

final _png = Uint8List.fromList([1, 2, 3]);
final _cropped = Uint8List.fromList([9, 9]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Bridge bridge;
  late DateTime now;
  late bool online;

  HomeWidgetSync build() => HomeWidgetSync(
        bridge: bridge,
        clock: () => now,
        online: () async => online,
        crop: (_) async => _cropped,
      );

  setUp(() {
    bridge = _Bridge();
    now = DateTime(2026, 12, 13, 14, 32);
    online = true;
  });

  test('the labels are written in the app language', () async {
    build().setLocale(const Locale('uk'));
    await pumpEventQueue();

    expect(bridge.states.last.radio, 'Рація');
    expect(bridge.states.last.map, 'Мапа');
    expect(bridge.states.last.qr, 'QR');
  });

  test('a picture goes through, cropped, and the next waits its turn',
      () async {
    final sync = build();
    expect(sync.wantsMapSnapshot, isTrue);
    await sync.offerMapSnapshot(_png);
    expect(bridge.maps, [_cropped]);

    // A minute later the map is not photographed again.
    now = now.add(const Duration(minutes: 1));
    expect(sync.wantsMapSnapshot, isFalse);
    await sync.offerMapSnapshot(_png);
    expect(bridge.maps, hasLength(1));

    now = now.add(HomeWidgetSync.snapshotEvery);
    expect(sync.wantsMapSnapshot, isTrue);
  });

  test('without a network the last good picture is kept', () async {
    online = false;
    final sync = build();
    await sync.offerMapSnapshot(_png);
    expect(bridge.maps, isEmpty);
  });

  test('with the app lock on there is no picture at all', () async {
    final sync = build();
    await sync.offerMapSnapshot(_png);
    expect(bridge.maps.last, isNotNull);

    sync.setLocked(true);
    await pumpEventQueue();
    // Taken away at once — and also when this run never took one, since the
    // picture on disk may be from before a restart.
    expect(bridge.maps.last, isNull);
    expect(sync.wantsMapSnapshot, isFalse);

    now = now.add(const Duration(hours: 1));
    await sync.offerMapSnapshot(_png);
    expect(bridge.maps.last, isNull);
  });

  test('a lock that comes on during the crop still wins', () async {
    late HomeWidgetSync sync;
    sync = HomeWidgetSync(
      bridge: bridge,
      clock: () => now,
      online: () async => true,
      crop: (_) async {
        sync.setLocked(true);
        return _cropped;
      },
    );
    await sync.offerMapSnapshot(_png);
    expect(bridge.maps.where((m) => m != null), isEmpty);
  });

  test('a wipe clears the widget and writes the labels back', () async {
    final sync = build()..setLocale(const Locale('ru'));
    await sync.offerMapSnapshot(_png);
    await sync.wiped();

    expect(bridge.clears, 1);
    expect(bridge.states.last.radio, 'Рация');
    // And the map may be photographed again straight away.
    expect(sync.wantsMapSnapshot, isTrue);
  });

  test('the crop is the middle of the picture at 2:1', () async {
    // A tall, phone-shaped snapshot: red above, green in the middle band,
    // blue below. The crop must be all green.
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawRect(
      const Rect.fromLTWH(0, 0, 100, 100),
      ui.Paint()..color = const Color(0xFFFF0000),
    );
    canvas.drawRect(
      const Rect.fromLTWH(0, 70, 100, 60),
      ui.Paint()..color = const Color(0xFF00FF00),
    );
    canvas.drawRect(
      const Rect.fromLTWH(0, 130, 100, 70),
      ui.Paint()..color = const Color(0xFF0000FF),
    );
    final image = await recorder.endRecording().toImage(100, 200);
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!
        .buffer
        .asUint8List();

    final out = await HomeWidgetSync.cropForWidget(png);
    expect(out, isNotNull);
    final decoded =
        (await (await ui.instantiateImageCodec(out!)).getNextFrame()).image;
    expect(decoded.width, HomeWidgetSync.width);
    expect(decoded.height, HomeWidgetSync.height);
    final pixels =
        (await decoded.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    for (final y in [2, HomeWidgetSync.height ~/ 2, HomeWidgetSync.height - 3]) {
      final i = (y * HomeWidgetSync.width + HomeWidgetSync.width ~/ 2) * 4;
      expect(
        [pixels.getUint8(i), pixels.getUint8(i + 1), pixels.getUint8(i + 2)],
        [0, 255, 0],
        reason: 'row $y',
      );
    }
  });
}
