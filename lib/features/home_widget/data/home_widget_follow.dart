import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';

import '../../../core/storage/hive_cipher.dart';
import '../../../core/storage/hive_init.dart';

/// Whom the map widget follows: null for yourself, else a map friend's chat
/// id. Chosen in the map's friends sheet; kept across restarts in the
/// encrypted settings box, like the map layer — it says who this phone
/// watches, which is not something to leave in a plain file.
class HomeWidgetFollowController extends Notifier<String?> {
  static const _key = 'home_widget.map.follow';

  Box<dynamic>? _box;
  Future<void>? _loading;
  bool _changed = false;

  @override
  String? build() {
    unawaited(_loading = _load());
    return null;
  }

  Future<void> _load() async {
    try {
      final box = await hiveCipherProvider
          .openEncryptedBox<dynamic>(HiveBoxes.settings);
      _box = box;
      if (_changed) return;
      final saved = box.get(_key) as String?;
      if (saved != null && saved.isNotEmpty) state = saved;
    } catch (e) {
      debugPrint('HomeWidgetFollow load failed: $e');
    }
  }

  /// Follow [chatId], or yourself with null.
  Future<void> follow(String? chatId) async {
    final next = (chatId == null || chatId.isEmpty) ? null : chatId;
    if (next == state) return;
    _changed = true;
    state = next;
    try {
      await _loading;
      await _box?.put(_key, next ?? '');
    } catch (e) {
      debugPrint('HomeWidgetFollow persist failed: $e');
    }
  }
}

final homeWidgetFollowProvider =
    NotifierProvider<HomeWidgetFollowController, String?>(
  HomeWidgetFollowController.new,
);
