import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/util/platform_info.dart';

/// The home-screen widgets' half on the platform side
/// (docs/superpowers/specs/2026-12-13-home-widget-design.md).
///
/// Two widgets — the map and the walkie-talkie — each drawn from files the
/// app leaves for it. All calls are fire-and-forget: a widget is a picture the
/// launcher draws, and nothing in the app waits on it. Each one ends with the
/// platform asking its widgets to redraw — `AppWidgetManager` on Android,
/// `WidgetCenter.reloadAllTimelines` on iPhone.
///
/// A phone only: a computer has no home screen widget and no channel, so on
/// every other platform this does nothing rather than throw.
class HomeWidgetBridge {
  const HomeWidgetBridge();

  static const _channel = MethodChannel('cubechat/home_widget');

  bool get _available => PlatformInfo.isMobile;

  /// The map widget: its picture as PNG — null for none — and what is
  /// written on it. See [HomeWidgetMapState].
  Future<void> setMap(HomeWidgetMapState state, Uint8List? png) => _call(
        'setMap',
        <String, Object?>{'json': jsonEncode(state.toJson()), 'png': png},
      );

  /// The map widget's caption alone, its picture kept: the person is where
  /// they were, only the time of their position moved on.
  Future<void> setMapCaption(HomeWidgetMapState state) => _call(
        'setMapCaption',
        <String, Object?>{'json': jsonEncode(state.toJson())},
      );

  /// The walkie-talkie widget's list. See [HomeWidgetRadioState].
  Future<void> setRadio(HomeWidgetRadioState state) => _call(
        'setRadio',
        <String, Object?>{'json': jsonEncode(state.toJson())},
      );

  /// Everything both widgets know, gone. For a wipe.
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

/// What the map widget writes over its picture.
///
/// [at] is when the person was at that spot — the position's own time, not
/// when the picture was taken: "where was she at 14:32" is the question the
/// widget answers. [focus] is who a tap puts under the camera in the app,
/// empty for yourself. [empty] is the line shown when there is no picture.
@immutable
class HomeWidgetMapState {
  const HomeWidgetMapState({
    required this.name,
    required this.focus,
    required this.empty,
    this.at,
  });

  final String name;
  final String focus;
  final String empty;
  final DateTime? at;

  Map<String, Object?> toJson() => <String, Object?>{
        'name': name,
        'focus': focus,
        'empty': empty,
        'at': at?.millisecondsSinceEpoch ?? 0,
      };

  @override
  bool operator ==(Object other) =>
      other is HomeWidgetMapState &&
      other.name == name &&
      other.focus == focus &&
      other.empty == empty &&
      other.at == at;

  @override
  int get hashCode => Object.hash(name, focus, empty, at);
}

/// One line of the walkie-talkie widget: a radio group or a contact.
@immutable
class HomeWidgetRadioItem {
  const HomeWidgetRadioItem.group({required this.id, required this.name})
      : kind = 'group';
  const HomeWidgetRadioItem.contact({required this.id, required this.name})
      : kind = 'contact';

  /// `group` or `contact`.
  final String kind;

  /// The group's tag, or the contact's canonical id.
  final String id;
  final String name;

  Map<String, Object?> toJson() =>
      <String, Object?>{'kind': kind, 'id': id, 'name': name};

  @override
  bool operator ==(Object other) =>
      other is HomeWidgetRadioItem &&
      other.kind == kind &&
      other.id == id &&
      other.name == name;

  @override
  int get hashCode => Object.hash(kind, id, name);
}

/// The walkie-talkie widget: its title, the line for an empty list, and the
/// list — groups first, then contacts.
@immutable
class HomeWidgetRadioState {
  const HomeWidgetRadioState({
    required this.title,
    required this.empty,
    required this.items,
  });

  final String title;
  final String empty;
  final List<HomeWidgetRadioItem> items;

  Map<String, Object?> toJson() => <String, Object?>{
        'title': title,
        'empty': empty,
        'items': [for (final item in items) item.toJson()],
      };

  @override
  bool operator ==(Object other) =>
      other is HomeWidgetRadioState &&
      other.title == title &&
      other.empty == empty &&
      listEquals(other.items, items);

  @override
  int get hashCode => Object.hash(title, empty, Object.hashAll(items));
}

final homeWidgetBridgeProvider =
    Provider<HomeWidgetBridge>((ref) => const HomeWidgetBridge());
