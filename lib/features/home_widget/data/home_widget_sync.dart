import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/identity/avatar_controller.dart';
import '../../../core/locale/locale_controller.dart';
import '../../../l10n/app_localizations.dart';
import '../../chats/presentation/chats_list_screen.dart';
import '../../map/data/map_presence_controller.dart';
import '../../map/data/shared_map_locations_provider.dart';
import '../../peers/data/contact_aliases_controller.dart';
import '../../peers/data/known_peers_controller.dart';
import '../../peers/data/peer_avatars_controller.dart';
import '../../profile/data/app_lock_controller.dart';
import '../../radio/data/radio_controller.dart';
import 'home_widget_bridge.dart';
import 'home_widget_follow.dart';

/// Where the person the map widget follows is, as the app knows it.
@immutable
class HomeWidgetSpot {
  const HomeWidgetSpot({
    required this.focus,
    required this.name,
    required this.latitude,
    required this.longitude,
    required this.at,
    this.photo,
  });

  /// The chat id of the friend, empty for yourself.
  final String focus;
  final String name;
  final double latitude;
  final double longitude;

  /// When they were there.
  final DateTime at;

  /// Their avatar, for the pin drawn in the middle of the picture.
  final Uint8List? photo;
}

/// A picture the map widget is waiting for: the hidden map in
/// `HomeWidgetMapShooter` puts its camera on [spot], photographs it and hands
/// the result to [HomeWidgetSync.offerShot].
@immutable
class HomeWidgetShot {
  const HomeWidgetShot(this.spot, this.serial);

  final HomeWidgetSpot spot;

  /// Distinguishes two shots of the same spot, so the shooter rebuilds its
  /// map for a retry rather than reusing a finished one.
  final int serial;
}

/// Keeps the two home-screen widgets in step with the app
/// (docs/superpowers/specs/2026-12-13-home-widget-design.md).
///
/// **The map widget** follows one person — yourself, or the friend chosen in
/// the map's friends sheet. When they move, a new picture centred on them is
/// asked for ([shot]), at most once every [snapshotEvery] unless whom the
/// widget follows changed; when only the time of their position changes, the
/// caption alone is rewritten. **No picture exists while the app lock is
/// on**: the widget is on the home screen, readable by anyone holding the
/// phone, and the picture is where somebody is. A lock the home screen walks
/// around would be decoration.
///
/// **The walkie-talkie widget** lists the radio groups and contacts, the way
/// a tap there should land: tuned in.
class HomeWidgetSync {
  HomeWidgetSync({
    required HomeWidgetBridge bridge,
    DateTime Function() clock = DateTime.now,
    Future<bool> Function()? online,
    Future<Uint8List?> Function(Uint8List png, HomeWidgetSpot spot)? compose,
  })  : _bridge = bridge,
        _clock = clock,
        _online = online ?? _hasNetwork,
        _compose = compose ?? composeForWidget;

  final HomeWidgetBridge _bridge;
  final DateTime Function() _clock;
  final Future<bool> Function() _online;
  final Future<Uint8List?> Function(Uint8List png, HomeWidgetSpot spot)
      _compose;

  /// How often the same person may be photographed for the widget.
  ///
  /// A picture is a hidden native map brought up for a few seconds, its
  /// tiles fetched, then a decode and a PNG encode — not something to do on
  /// every heartbeat. Friends' positions arrive every 45 seconds or so while
  /// they move, and two minutes loses nothing a 2×2 picture could show.
  static const Duration snapshotEvery = Duration(minutes: 2);

  /// Less than this between two positions and the old picture still shows
  /// the right place: the pin is in the middle, and at the widget's zoom
  /// 25 metres is a pixel or two.
  static const double moveMetres = 25;

  /// The picture's side: the widget is 2×2, square, and 480 is sharp on a
  /// phone's widget without being a bitmap the launcher has to think about.
  static const int size = 480;

  /// Asked for by the map widget; watched by the hidden map that takes it.
  final ValueNotifier<HomeWidgetShot?> shot = ValueNotifier(null);

  Locale _locale = const Locale('en');
  bool _locked = false;
  bool _following = false;
  String? _followFocus;
  HomeWidgetSpot? _spot;

  /// The spot in the picture now on the widget, and when it was taken.
  HomeWidgetSpot? _pictured;
  DateTime? _picturedAt;
  Timer? _later;
  int _serial = 0;
  HomeWidgetMapState? _caption;
  HomeWidgetRadioState? _radio;
  List<HomeWidgetRadioItem> _radioItems = const [];

  AppLocalizations get _t => lookupAppLocalizations(_locale);

  void setLocale(Locale locale) {
    _locale = locale;
    unawaited(_publishCaption());
    unawaited(_publishRadio());
  }

  /// The app lock went on or off. On takes the picture away at once —
  /// whatever this run remembers, since the picture on disk may be from an
  /// earlier one. Off asks for a new one.
  void setLocked(bool locked) {
    if (locked == _locked) {
      if (locked) unawaited(_clearPicture());
      return;
    }
    _locked = locked;
    if (locked) {
      _later?.cancel();
      shot.value = null;
      unawaited(_clearPicture());
    } else {
      _evaluate();
    }
  }

  /// Whom the widget follows and where they are — null when there is no
  /// position for them at all. [focus] is set even then, so a change of
  /// person with no position yet still takes the old person's picture away.
  void setSpot(String? focus, HomeWidgetSpot? spot) {
    final focusChanged = !_following || focus != _followFocus;
    _following = true;
    _followFocus = focus;
    _spot = spot;
    if (focusChanged && _pictured != null) {
      // Someone else's picture must not stand under the new name.
      unawaited(_clearPicture());
    }
    _evaluate();
  }

  void _evaluate() {
    if (_locked || !_following) return;
    final spot = _spot;
    if (spot == null) {
      shot.value = null;
      unawaited(_publishCaption());
      return;
    }
    final pictured = _pictured;
    if (pictured != null &&
        pictured.focus == spot.focus &&
        _distanceMetres(pictured, spot) < moveMetres) {
      // Same place: only the time under it may have moved on. The
      // picture's own coordinates are kept, so small steps cannot add up to
      // a walk the picture never followed.
      _pictured = HomeWidgetSpot(
        focus: pictured.focus,
        name: spot.name,
        latitude: pictured.latitude,
        longitude: pictured.longitude,
        at: spot.at,
        photo: pictured.photo,
      );
      unawaited(_publishCaption());
      return;
    }
    final last = _picturedAt;
    final samePerson = pictured != null && pictured.focus == spot.focus;
    if (samePerson && last != null) {
      final wait = snapshotEvery - _clock().difference(last);
      if (wait > Duration.zero) {
        _later?.cancel();
        // The caption is left alone: a newer time under the old picture
        // would say they are still where they no longer are.
        _later = Timer(wait, _evaluate);
        return;
      }
    }
    _later?.cancel();
    final pending = shot.value;
    if (pending != null &&
        pending.spot.focus == spot.focus &&
        _distanceMetres(pending.spot, spot) < moveMetres) {
      return;
    }
    shot.value = HomeWidgetShot(spot, ++_serial);
  }

  /// The hidden map's picture of [taken], PNG, from
  /// `GoogleMapController.takeSnapshot`.
  ///
  /// Dropped without a network: Google draws an empty grey grid then, and
  /// that would replace the last picture that showed anything.
  Future<void> offerShot(HomeWidgetShot taken, Uint8List png) async {
    if (!identical(shot.value, taken)) return;
    shot.value = null;
    if (_locked) return;
    if (!await _online()) return;
    final picture = await _compose(png, taken.spot);
    // The lock may have come on, or the person changed, while it was drawn.
    if (picture == null || _locked || taken.spot.focus != _spot?.focus) {
      return;
    }
    _pictured = taken.spot;
    _picturedAt = _clock();
    _caption = _captionFor(taken.spot);
    await _bridge.setMap(_caption!, picture);
    // A newer position may have come in while this one was photographed.
    _evaluate();
  }

  /// The hidden map could not take [failed]; tried again after
  /// [snapshotEvery], or sooner if they move.
  void shotFailed(HomeWidgetShot failed) {
    if (!identical(shot.value, failed)) return;
    shot.value = null;
    _later?.cancel();
    _later = Timer(snapshotEvery, _evaluate);
  }

  /// The walkie-talkie's groups and contacts, in the order they are listed.
  void setRadio(List<HomeWidgetRadioItem> items) {
    _radioItems = items;
    unawaited(_publishRadio());
  }

  /// After a wipe: no picture, no list, no memory of either, and the empty
  /// widgets written back in the app's language.
  Future<void> wiped() async {
    _later?.cancel();
    shot.value = null;
    _following = false;
    _followFocus = null;
    _spot = null;
    _pictured = null;
    _picturedAt = null;
    _caption = null;
    _radio = null;
    _radioItems = const [];
    await _bridge.clear();
    await _publishRadio();
  }

  HomeWidgetMapState _captionFor(HomeWidgetSpot? spot) {
    if (_locked || !_following) {
      return const HomeWidgetMapState(name: '', focus: '', empty: '');
    }
    return HomeWidgetMapState(
      name: spot?.name ?? '',
      focus: _followFocus ?? '',
      empty: _t.homeWidgetNoPosition,
      at: spot?.at,
    );
  }

  Future<void> _publishCaption() async {
    if (_locked || !_following) return;
    // With a picture on the widget, its caption is the pictured place's —
    // never a position the picture does not show.
    final caption = _captionFor(_pictured ?? _spot);
    if (_pictured == null) {
      // Nothing to keep: the name and the "no position" line, no picture.
      if (caption == _caption) return;
      _caption = caption;
      await _bridge.setMap(caption, null);
      return;
    }
    if (caption == _caption) return;
    _caption = caption;
    await _bridge.setMapCaption(caption);
  }

  Future<void> _clearPicture() async {
    _pictured = null;
    _picturedAt = null;
    _caption = _captionFor(_locked ? null : _spot);
    await _bridge.setMap(_caption!, null);
  }

  Future<void> _publishRadio() async {
    final state = HomeWidgetRadioState(
      title: _t.radioTitle,
      empty: _t.homeWidgetRadioEmpty,
      items: _radioItems,
    );
    if (state == _radio) return;
    _radio = state;
    await _bridge.setRadio(state);
  }

  static double _distanceMetres(HomeWidgetSpot a, HomeWidgetSpot b) {
    const earth = 6371000.0;
    final lat1 = a.latitude * math.pi / 180;
    final lat2 = b.latitude * math.pi / 180;
    final dLat = lat2 - lat1;
    final dLng = (b.longitude - a.longitude) * math.pi / 180;
    final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1) *
            math.cos(lat2) *
            math.sin(dLng / 2) *
            math.sin(dLng / 2);
    return 2 * earth * math.asin(math.min(1, math.sqrt(h)));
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

  /// The middle of [png], square, at [size] × [size], with the person's pin
  /// drawn in the centre — where the hidden map put its camera.
  ///
  /// The pin is drawn here rather than as a map marker: the hidden map then
  /// needs no marker icons of its own, and the pin is the same on every map
  /// layer.
  static Future<Uint8List?> composeForWidget(
    Uint8List png,
    HomeWidgetSpot spot,
  ) async {
    ui.Image? source;
    ui.Image? photo;
    ui.Image? out;
    try {
      source =
          (await (await ui.instantiateImageCodec(png)).getNextFrame()).image;
      final w = source.width.toDouble();
      final h = source.height.toDouble();
      final side = math.min(w, h);
      final from = Rect.fromCenter(
        center: Offset(w / 2, h / 2),
        width: side,
        height: side,
      );
      final full = size.toDouble();
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.drawImageRect(
        source,
        from,
        Rect.fromLTWH(0, 0, full, full),
        ui.Paint()..filterQuality = ui.FilterQuality.medium,
      );

      final centre = Offset(full / 2, full / 2);
      const radius = 46.0;
      const ring = 6.0;
      canvas.drawCircle(
        centre.translate(0, 3),
        radius + ring,
        ui.Paint()
          ..color = const Color(0x55000000)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
      );
      // The app's own pin: a green ring (the default palette's brand
      // colour) around the face.
      canvas.drawCircle(
        centre,
        radius + ring,
        ui.Paint()..color = const Color(0xFF6EE7A8),
      );
      final bytes = spot.photo;
      if (bytes != null && bytes.isNotEmpty) {
        photo = (await (await ui.instantiateImageCodec(
          bytes,
          targetWidth: (radius * 2).round(),
        ))
                .getNextFrame())
            .image;
        canvas.save();
        canvas.clipPath(
          ui.Path()..addOval(Rect.fromCircle(center: centre, radius: radius)),
        );
        final pw = photo.width.toDouble();
        final ph = photo.height.toDouble();
        final ps = math.min(pw, ph);
        canvas.drawImageRect(
          photo,
          Rect.fromCenter(
              center: Offset(pw / 2, ph / 2), width: ps, height: ps),
          Rect.fromCircle(center: centre, radius: radius),
          ui.Paint()..filterQuality = ui.FilterQuality.medium,
        );
        canvas.restore();
      } else {
        canvas.drawCircle(
          centre,
          radius,
          ui.Paint()..color = const Color(0xFF0F3D2A),
        );
        final initial = spot.name.trim().isEmpty
            ? '?'
            : String.fromCharCode(spot.name.trim().runes.first).toUpperCase();
        final builder = ui.ParagraphBuilder(
          ui.ParagraphStyle(
            textAlign: TextAlign.center,
            fontSize: 40,
            fontWeight: FontWeight.w700,
          ),
        )
          ..pushStyle(ui.TextStyle(color: const Color(0xFFFFFFFF)))
          ..addText(initial);
        final paragraph = builder.build()
          ..layout(const ui.ParagraphConstraints(width: radius * 2));
        canvas.drawParagraph(
          paragraph,
          Offset(centre.dx - radius, centre.dy - paragraph.height / 2),
        );
      }

      out = await recorder.endRecording().toImage(size, size);
      final data = await out.toByteData(format: ui.ImageByteFormat.png);
      return data?.buffer.asUint8List();
    } catch (e) {
      debugPrint('HomeWidget compose failed: $e');
      return null;
    } finally {
      source?.dispose();
      photo?.dispose();
      out?.dispose();
    }
  }
}

/// How many contacts the walkie-talkie widget lists. The list scrolls on
/// Android; past a few dozen it is an address book, not a radio.
const int _radioContactsMax = 40;

final homeWidgetSyncProvider = Provider<HomeWidgetSync>((ref) {
  final sync = HomeWidgetSync(bridge: ref.watch(homeWidgetBridgeProvider));
  ref.onDispose(() => sync.shot.dispose());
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
  ref.listen<(String?, HomeWidgetSpot?)>(
    _followedSpotProvider,
    (_, next) => sync.setSpot(next.$1, next.$2),
    fireImmediately: true,
  );
  ref.listen<List<HomeWidgetRadioItem>>(
    _radioItemsProvider,
    (_, items) => sync.setRadio(items),
    fireImmediately: true,
  );
  return sync;
});

/// Whom the map widget follows, and where they are.
final _followedSpotProvider = Provider<(String?, HomeWidgetSpot?)>((ref) {
  final focus = ref.watch(homeWidgetFollowProvider);
  final t = lookupAppLocalizations(ref.watch(localeControllerProvider));
  if (focus == null) {
    final own = ref.watch(lastLocationFixProvider);
    if (own == null) return (null, null);
    return (
      null,
      HomeWidgetSpot(
        focus: '',
        name: t.homeWidgetYou,
        latitude: own.fix.latitude,
        longitude: own.fix.longitude,
        at: own.at,
        photo: ref.watch(avatarProvider),
      ),
    );
  }
  final entry = ref.watch(sharedMapLocationsProvider)[focus];
  if (entry == null) return (focus, null);
  return (
    focus,
    HomeWidgetSpot(
      focus: focus,
      name: _nameOf(ref, focus),
      latitude: entry.location.latitude,
      longitude: entry.location.longitude,
      at: entry.sentAt,
      photo: ref.watch(peerAvatarsControllerProvider)[focus],
    ),
  );
});

/// The walkie-talkie widget's list: the groups joined, then the contacts in
/// the chat list's order.
final _radioItemsProvider = Provider<List<HomeWidgetRadioItem>>((ref) {
  final groups = ref.watch(radioControllerProvider.select((s) => s.groups));
  final chats = ref.watch(visibleChatsProvider);
  final aliases = ref.watch(contactAliasesControllerProvider);
  final items = <HomeWidgetRadioItem>[
    for (final group in groups)
      HomeWidgetRadioItem.group(id: group.tagHex, name: group.name),
  ];
  var contacts = 0;
  for (final chat in chats) {
    if (chat.isChannel || chat.peerId.startsWith('#')) {
      continue;
    }
    final alias = aliases[chat.peerId];
    final name =
        (alias != null && alias.trim().isNotEmpty) ? alias : chat.peerName;
    items.add(HomeWidgetRadioItem.contact(id: chat.peerId, name: name));
    if (++contacts >= _radioContactsMax) break;
  }
  return List.unmodifiable(items);
});

String _nameOf(Ref ref, String chatId) {
  final alias = ref.watch(contactAliasesControllerProvider)[chatId];
  if (alias != null && alias.trim().isNotEmpty) return alias;
  final announced =
      ref.watch(knownPeersControllerProvider)[chatId]?.displayName;
  if (announced != null && announced.trim().isNotEmpty) return announced;
  return chatId.length > 8 ? chatId.substring(0, 8) : chatId;
}
