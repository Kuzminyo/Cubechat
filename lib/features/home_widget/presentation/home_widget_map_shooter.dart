import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart' as gm;

import '../../../core/util/build_probe.dart';
import '../../../core/util/debug_log.dart';
import '../../../core/util/platform_capabilities.dart';
import '../../map/data/map_layer_controller.dart';
import '../../map/presentation/people_map_screen.dart';
import '../data/home_widget_sync.dart';

/// The map widget's camera: a small native map, out of sight under the whole
/// app, brought up only while the widget is waiting for a picture
/// ([HomeWidgetSync.shot]) and the app is in front.
///
/// It exists because the widget follows a person, not the map screen: the
/// picture has to be centred on them whether or not anyone opened the map.
/// A native map is the only thing that draws Google's map, and it only draws
/// while it is in the view tree — so it is put there for the few seconds a
/// picture takes, then taken out again. Nothing about it is visible: the app
/// is opaque over it, and it takes no touches and no accessibility focus.
///
/// Its own native capture, like the map screen's would be: the tiles it
/// fetches are the ones the map screen fetches for the same place.
class HomeWidgetMapShooter extends ConsumerStatefulWidget {
  const HomeWidgetMapShooter({super.key});

  /// The map's side in logical pixels. The snapshot is in physical ones, so
  /// on a 3× phone this is 720 — a little over the widget's 480, scaled down.
  static const double side = 240;

  /// How long the map is given to fetch and draw its tiles. google_maps_flutter
  /// says nothing when they are in, and a picture taken at once is a grey
  /// grid; on a phone with a network three seconds was ample in the map
  /// screen's own snapshots.
  static const Duration settle = Duration(seconds: 3);

  /// A map that has not come up by then is not going to: the shot is given
  /// back to be tried later.
  static const Duration giveUp = Duration(seconds: 20);

  /// Zoom for the picture: streets and their names around the person, a
  /// few hundred metres across a 2×2 widget.
  static const double zoom = 15;

  @override
  ConsumerState<HomeWidgetMapShooter> createState() =>
      _HomeWidgetMapShooterState();
}

class _HomeWidgetMapShooterState extends ConsumerState<HomeWidgetMapShooter>
    with WidgetsBindingObserver {
  late final HomeWidgetSync _sync = ref.read(homeWidgetSyncProvider);
  bool _resumed = true;

  /// Whether the build has a Maps key. Unknown until the native side says;
  /// no map is made before then, and none at all without one.
  bool _hasKey = false;
  HomeWidgetShot? _shot;
  Timer? _settle;
  Timer? _giveUp;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _resumed = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _sync.shot.addListener(_onShotChanged);
    unawaited(
      BuildProbe.hasMapsKey().then((ok) {
        if (!ok) {
          DebugLog.instance.log('WIDGET', 'no Maps key; no map pictures');
        }
        _hasKey = ok;
        _onShot();
      }),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sync.shot.removeListener(_onShotChanged);
    _settle?.cancel();
    _giveUp?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Only resumed and paused/hidden count — `inactive` is the notification
    // shade, and the map draws fine under it.
    if (state == AppLifecycleState.resumed) {
      _resumed = true;
      _onShot();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _resumed = false;
      _stop();
    }
  }

  /// A shot is asked for from provider listeners, which Riverpod may run in
  /// the middle of somebody else's build; a setState there throws, so that
  /// case waits for the frame to end.
  void _onShotChanged() {
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) => _onShot());
    } else {
      _onShot();
    }
  }

  void _onShot() {
    if (!mounted) return;
    final wanted = _resumed && _hasKey ? _sync.shot.value : null;
    if (identical(wanted, _shot)) return;
    _settle?.cancel();
    _giveUp?.cancel();
    setStateIfMounted(() => _shot = wanted);
    if (wanted == null) return;
    _giveUp = Timer(HomeWidgetMapShooter.giveUp, () {
      DebugLog.instance.log('WIDGET', 'map did not come up; later');
      _sync.shotFailed(wanted);
    });
  }

  void _stop() {
    _settle?.cancel();
    _giveUp?.cancel();
    setStateIfMounted(() => _shot = null);
  }

  void setStateIfMounted(VoidCallback change) {
    if (mounted) setState(change);
  }

  void _onMapCreated(gm.GoogleMapController map, HomeWidgetShot shot) {
    _settle?.cancel();
    _settle = Timer(HomeWidgetMapShooter.settle, () async {
      try {
        if (!identical(_shot, shot)) return;
        final png = await map.takeSnapshot();
        _giveUp?.cancel();
        if (png == null) {
          _sync.shotFailed(shot);
        } else {
          await _sync.offerShot(shot, png);
        }
      } catch (e) {
        DebugLog.instance.log('WIDGET', 'map snapshot failed: $e');
        _sync.shotFailed(shot);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final shot = _shot;
    if (shot == null || !ref.watch(platformCapabilitiesProvider).googleMaps) {
      return const SizedBox.shrink();
    }
    final layer = ref.watch(mapLayerControllerProvider);
    final target = gm.LatLng(shot.spot.latitude, shot.spot.longitude);
    return IgnorePointer(
      child: ExcludeSemantics(
        child: SizedBox(
          width: HomeWidgetMapShooter.side,
          height: HomeWidgetMapShooter.side,
          child: gm.GoogleMap(
            // A new map for every shot: a camera moved on a reused one would
            // be photographed before its new tiles were in.
            key: ValueKey(shot.serial),
            initialCameraPosition: gm.CameraPosition(
              target: target,
              zoom: HomeWidgetMapShooter.zoom,
            ),
            style: layer == MapLayer.dark ? googleDarkStyle : null,
            mapType: googleMapTypeFor(layer),
            onMapCreated: (map) => _onMapCreated(map, shot),
            myLocationEnabled: false,
            myLocationButtonEnabled: false,
            zoomControlsEnabled: false,
            mapToolbarEnabled: false,
            compassEnabled: false,
            buildingsEnabled: false,
            indoorViewEnabled: false,
            trafficEnabled: false,
            rotateGesturesEnabled: false,
            scrollGesturesEnabled: false,
            tiltGesturesEnabled: false,
            zoomGesturesEnabled: false,
          ),
        ),
      ),
    );
  }
}
