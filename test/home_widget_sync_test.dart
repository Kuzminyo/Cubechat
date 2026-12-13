import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cubechat/features/home_widget/data/home_widget_bridge.dart';
import 'package:cubechat/features/home_widget/data/home_widget_sync.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records what would have reached the platform.
class _Bridge extends HomeWidgetBridge {
  final maps = <(HomeWidgetMapState, Uint8List?)>[];
  final captions = <HomeWidgetMapState>[];
  final radios = <HomeWidgetRadioState>[];
  int clears = 0;

  @override
  Future<void> setMap(HomeWidgetMapState state, Uint8List? png) async =>
      maps.add((state, png));

  @override
  Future<void> setMapCaption(HomeWidgetMapState state) async =>
      captions.add(state);

  @override
  Future<void> setRadio(HomeWidgetRadioState state) async => radios.add(state);

  @override
  Future<void> clear() async => clears++;
}

final _png = Uint8List.fromList([1, 2, 3]);
final _picture = Uint8List.fromList([9, 9]);

HomeWidgetSpot _spot({
  String focus = '',
  String name = 'Anna',
  double lat = 48.5,
  double lng = 35.9,
  DateTime? at,
}) =>
    HomeWidgetSpot(
      focus: focus,
      name: name,
      latitude: lat,
      longitude: lng,
      at: at ?? DateTime(2026, 12, 13, 14, 32),
    );

/// About 111 metres of latitude per 0.001°.
const _farther = 0.001;
const _nearer = 0.0001;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Bridge bridge;
  late DateTime now;
  late bool online;

  HomeWidgetSync build() => HomeWidgetSync(
        bridge: bridge,
        clock: () => now,
        online: () async => online,
        compose: (_, __) async => _picture,
      );

  setUp(() {
    bridge = _Bridge();
    now = DateTime(2026, 12, 13, 14, 32);
    online = true;
  });

  test('a position asks for a picture, and the picture reaches the widget',
      () async {
    final sync = build()..setSpot('friend', _spot(focus: 'friend'));
    final shot = sync.shot.value;
    expect(shot, isNotNull);
    expect(shot!.spot.focus, 'friend');

    await sync.offerShot(shot, _png);
    expect(sync.shot.value, isNull);
    final (state, png) = bridge.maps.last;
    expect(png, _picture);
    expect(state.name, 'Anna');
    expect(state.focus, 'friend');
    expect(state.at, DateTime(2026, 12, 13, 14, 32));
  });

  test('a small move or a newer time rewrites only the caption', () async {
    final sync = build()..setSpot(null, _spot());
    await sync.offerShot(sync.shot.value!, _png);
    final pictures = bridge.maps.length;

    sync.setSpot(
      null,
      _spot(lat: 48.5 + _nearer, at: DateTime(2026, 12, 13, 14, 40)),
    );
    await pumpEventQueue();
    expect(sync.shot.value, isNull);
    expect(bridge.maps, hasLength(pictures));
    expect(bridge.captions.last.at, DateTime(2026, 12, 13, 14, 40));
  });

  test('a real move waits its two minutes, then is photographed', () {
    fakeAsync((async) {
      final sync = build()..setSpot(null, _spot());
      sync.offerShot(sync.shot.value!, _png);
      async.flushMicrotasks();

      now = now.add(const Duration(seconds: 30));
      sync.setSpot(null, _spot(lat: 48.5 + _farther));
      expect(sync.shot.value, isNull);

      now = now.add(HomeWidgetSync.snapshotEvery);
      async.elapse(HomeWidgetSync.snapshotEvery);
      expect(sync.shot.value, isNotNull);
      expect(sync.shot.value!.spot.latitude, 48.5 + _farther);
    });
  });

  test('a move still waiting for its picture leaves the old caption alone',
      () async {
    final sync = build()..setSpot(null, _spot());
    await sync.offerShot(sync.shot.value!, _png);
    final captions = bridge.captions.length;

    now = now.add(const Duration(seconds: 30));
    sync.setSpot(
      null,
      _spot(lat: 48.5 + _farther, at: DateTime(2026, 12, 13, 14, 33)),
    );
    await pumpEventQueue();
    // A newer time under the old picture would say she is still there.
    expect(bridge.captions, hasLength(captions));
    expect(bridge.maps.last.$1.at, DateTime(2026, 12, 13, 14, 32));
  });

  test('following somebody else takes the old picture away at once',
      () async {
    final sync = build()..setSpot(null, _spot(name: 'You'));
    await sync.offerShot(sync.shot.value!, _png);

    sync.setSpot('bob', _spot(focus: 'bob', name: 'Bob'));
    await pumpEventQueue();
    final (state, png) = bridge.maps.last;
    expect(png, isNull);
    // And a picture of Bob is asked for straight away, not in two minutes.
    expect(sync.shot.value?.spot.focus, 'bob');
    expect(state.focus, 'bob');
  });

  test('a friend with no position: no picture, the "no position" line',
      () async {
    final sync = build()..setLocale(const Locale('ru'));
    sync.setSpot('bob', null);
    await pumpEventQueue();
    expect(sync.shot.value, isNull);
    final (state, png) = bridge.maps.last;
    expect(png, isNull);
    expect(state.empty, 'Пока нет координат');
  });

  test('without a network the last good picture is kept', () async {
    final sync = build()..setSpot(null, _spot());
    online = false;
    await sync.offerShot(sync.shot.value!, _png);
    expect(bridge.maps.where((m) => m.$2 != null), isEmpty);
  });

  test('with the app lock on there is no picture at all', () async {
    final sync = build()..setSpot(null, _spot());
    await sync.offerShot(sync.shot.value!, _png);
    expect(bridge.maps.last.$2, isNotNull);

    sync.setLocked(true);
    await pumpEventQueue();
    final (state, png) = bridge.maps.last;
    expect(png, isNull);
    // Not even whose picture it would be.
    expect(state.name, isEmpty);
    expect(sync.shot.value, isNull);

    sync.setSpot(null, _spot(lat: 49));
    expect(sync.shot.value, isNull);

    // Off again: a picture is asked for.
    sync.setLocked(false);
    expect(sync.shot.value, isNotNull);
  });

  test('a lock that comes on while the picture is drawn still wins',
      () async {
    late HomeWidgetSync sync;
    sync = HomeWidgetSync(
      bridge: bridge,
      clock: () => now,
      online: () async => true,
      compose: (_, __) async {
        sync.setLocked(true);
        return _picture;
      },
    )..setSpot(null, _spot());
    await sync.offerShot(sync.shot.value!, _png);
    expect(bridge.maps.where((m) => m.$2 != null), isEmpty);
  });

  test('a failed shot is tried again later', () {
    fakeAsync((async) {
      final sync = build()..setSpot(null, _spot());
      sync.shotFailed(sync.shot.value!);
      expect(sync.shot.value, isNull);
      now = now.add(HomeWidgetSync.snapshotEvery);
      async.elapse(HomeWidgetSync.snapshotEvery);
      expect(sync.shot.value, isNotNull);
    });
  });

  test('the walkie-talkie list goes out with its words in the app language',
      () async {
    final sync = build()..setLocale(const Locale('uk'));
    sync.setRadio(const [
      HomeWidgetRadioItem.group(id: 'ab12', name: '#patrol'),
      HomeWidgetRadioItem.contact(id: 'c1', name: 'Anna'),
    ]);
    await pumpEventQueue();
    final state = bridge.radios.last;
    expect(state.title, 'Рація');
    expect(state.items.map((i) => i.kind), ['group', 'contact']);
    expect(state.toJson()['items'], [
      {'kind': 'group', 'id': 'ab12', 'name': '#patrol'},
      {'kind': 'contact', 'id': 'c1', 'name': 'Anna'},
    ]);
  });

  test('a wipe clears both widgets and forgets everything', () async {
    final sync = build()
      ..setLocale(const Locale('ru'))
      ..setRadio(const [HomeWidgetRadioItem.contact(id: 'c1', name: 'Anna')])
      ..setSpot(null, _spot());
    await sync.offerShot(sync.shot.value!, _png);
    await sync.wiped();

    expect(bridge.clears, 1);
    expect(sync.shot.value, isNull);
    expect(bridge.radios.last.items, isEmpty);
    expect(bridge.radios.last.title, 'Рация');
  });

  test('the picture is the middle, square, with the pin in the centre',
      () async {
    // A tall, phone-shaped snapshot: red above, blue in the middle band,
    // red below. The corners of the result must be blue, the centre the pin.
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawRect(
      const Rect.fromLTWH(0, 0, 100, 200),
      ui.Paint()..color = const Color(0xFFFF0000),
    );
    canvas.drawRect(
      const Rect.fromLTWH(0, 50, 100, 100),
      ui.Paint()..color = const Color(0xFF0000FF),
    );
    final image = await recorder.endRecording().toImage(100, 200);
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!
        .buffer
        .asUint8List();

    final out = await HomeWidgetSync.composeForWidget(png, _spot());
    expect(out, isNotNull);
    final decoded =
        (await (await ui.instantiateImageCodec(out!)).getNextFrame()).image;
    expect(decoded.width, HomeWidgetSync.size);
    expect(decoded.height, HomeWidgetSync.size);
    final pixels =
        (await decoded.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    List<int> at(int x, int y) {
      final i = (y * HomeWidgetSync.size + x) * 4;
      return [pixels.getUint8(i), pixels.getUint8(i + 1), pixels.getUint8(i + 2)];
    }

    const edge = HomeWidgetSync.size - 3;
    for (final corner in [(2, 2), (edge, 2), (2, edge), (edge, edge)]) {
      expect(at(corner.$1, corner.$2), [0, 0, 255], reason: '$corner');
    }
    // The ring around the pin is the app's green, not the map.
    final ring = at(HomeWidgetSync.size ~/ 2, HomeWidgetSync.size ~/ 2 - 49);
    expect(ring, [0x6E, 0xE7, 0xA8]);
  });
}
