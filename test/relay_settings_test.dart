import 'dart:io';

import 'package:cubechat/core/storage/hive_cipher.dart';
import 'package:cubechat/core/storage/hive_init.dart';
import 'package:cubechat/core/transport/tor/internet_road.dart';
import 'package:cubechat/features/profile/data/relay_settings_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_tor.dart';
import 'support/hive_settle.dart';

void main() {
  group('relay URL validation', () {
    test('accepts ws:// and wss:// endpoints', () {
      expect(
        RelaySettingsController.isValidRelayUrl('wss://relay.damus.io'),
        isTrue,
      );
      expect(
        RelaySettingsController.isValidRelayUrl('ws://localhost:7777'),
        isTrue,
      );
    });

    test('rejects anything that is not a WebSocket endpoint', () {
      // An https:// URL would silently never connect; a bare host has no
      // scheme to dial. Both must be caught at the input field, not at runtime.
      for (final bad in [
        'https://relay.damus.io',
        'relay.damus.io',
        'wss://',
        '',
        'not a url',
      ]) {
        expect(
          RelaySettingsController.isValidRelayUrl(bad),
          isFalse,
          reason: 'should reject "$bad"',
        );
      }
    });
  });

  group('RelaySettings', () {
    test('starts on, and a stored choice still outranks that', () {
      // Reversed in 986, deliberately and with the cost unchanged: a relay
      // learns which two keys exchanged a frame and when, which the mesh never
      // leaks. What tipped it is the other side — off, a message to somebody
      // out of Bluetooth range does not arrive at all until one of you walks
      // to the other, and silently not delivering is not a privacy property.
      expect(RelaySettings.initial.enabled, isTrue);
      expect(RelaySettings.initial.isActive, isTrue,
          reason: 'the default list is non-empty, so on means running');
    });

    test('the switch is still a switch', () {
      // The whole defence of the new default is that it is one tap away, so
      // this is the assertion that matters more than the default itself.
      const off = RelaySettings(enabled: false, urls: RelaySettings.defaultUrls);
      expect(off.isActive, isFalse);
    });

    test('enabled with no relays is still inactive', () {
      const settings = RelaySettings(enabled: true, urls: []);
      expect(settings.isActive, isFalse);
    });

    test('enabled with relays is active', () {
      const settings =
          RelaySettings(enabled: true, urls: ['wss://relay.damus.io']);
      expect(settings.isActive, isTrue);
    });
  });

  group('Tor', () {
    late Directory tempDir;
    late FakeTorEngine engine;
    final usual = InternetRoad.instance;

    /// The app started again: nothing decided until the settings are read.
    Future<ProviderContainer> launch() async {
      InternetRoad.instance = InternetRoad(engine: engine);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(relaySettingsProvider);
      await container.read(relaySettingsProvider.notifier).loaded;
      return container;
    }

    setUp(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('cubechat_tor_');
      Hive.init(tempDir.path);
      engine = FakeTorEngine(socksPort: 1);
    });

    tearDown(() async {
      InternetRoad.instance.choose(overTor: false);
      InternetRoad.instance = usual;
      await settleBackgroundStorage();
      await Hive.close();
      try {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows holds the encrypted box briefly after close.
      }
    });

    test('is off until asked for, and remembered after that', () async {
      var c = await launch();
      expect(c.read(relaySettingsProvider).overTor, isFalse);
      expect(InternetRoad.instance.overTor, isFalse);
      await c.read(relaySettingsProvider.notifier).setOverTor(true);
      expect(InternetRoad.instance.overTor, isTrue);
      InternetRoad.instance.choose(overTor: false);

      c = await launch();
      expect(c.read(relaySettingsProvider).overTor, isTrue);
      expect(InternetRoad.instance.overTor, isTrue);
    });

    test('stays on when the settings cannot be read', () async {
      final c = await launch();
      await c.read(relaySettingsProvider.notifier).setOverTor(true);
      InternetRoad.instance.choose(overTor: false);
      await settleBackgroundStorage();
      await Hive.close();
      // The name is taken by a box of another kind, so this one cannot open.
      Hive.init(Directory('${tempDir.path}/other').path);
      await Hive.openLazyBox<int>(HiveBoxes.settings);

      await launch();
      expect(InternetRoad.instance.overTor, isTrue);
    });

    test('an emergency wipe forgets it', () async {
      var c = await launch();
      await c.read(relaySettingsProvider.notifier).setOverTor(true);
      await c.read(relaySettingsProvider.notifier).reset();
      expect(InternetRoad.instance.overTor, isFalse);
      c = await launch();
      expect(c.read(relaySettingsProvider).overTor, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), isEmpty);
    });
  });

  group('a relay added to the defaults reaches a phone that already has a list',
      () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('cubechat_relays_');
      Hive.init(tempDir.path);
    });

    tearDown(() async {
      await settleBackgroundStorage();
      await Hive.close();
      try {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows holds the encrypted box briefly after close.
      }
    });

    /// What an install from before the change looks like on disk: the two
    /// relays that were stock then, and no record of the addition.
    Future<void> seedOldInstall(List<String> urls) async {
      final box = await hiveCipherProvider
          .openEncryptedBox<dynamic>(HiveBoxes.settings);
      await box.put('nostr.enabled', true);
      await box.put('nostr.relays', urls);
    }

    test('the third is folded into a saved list of two', () async {
      // The whole reason this migration exists. A stored list wins over the
      // defaults, and merely switching the fallback on writes one — so every
      // phone that has ever used the relay screen keeps its two, and changing
      // `defaultUrls` alone would have reached nobody who reported delivery
      // resting on a single road.
      await seedOldInstall(const ['wss://nos.lol', 'wss://relay.primal.net']);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(relaySettingsProvider);
      await settleBackgroundStorage();

      expect(
        container.read(relaySettingsProvider).urls,
        containsAll(RelaySettings.defaultUrls),
      );
    });

    test('it is applied once, so a deliberate removal sticks', () async {
      await seedOldInstall(const ['wss://nos.lol', 'wss://relay.primal.net']);

      var container = ProviderContainer();
      container.read(relaySettingsProvider);
      await settleBackgroundStorage();
      // Asserted before removing it: without this the test passes just as well
      // when the migration never ran, because then there is nothing to remove
      // and nothing to come back.
      expect(
        container.read(relaySettingsProvider).urls,
        contains('wss://nostr.mom'),
        reason: 'the migration has to have added it for this to mean anything',
      );
      // Somebody looks at the new relay and decides against it.
      await container
          .read(relaySettingsProvider.notifier)
          .removeRelay('wss://nostr.mom');
      await settleBackgroundStorage();
      container.dispose();

      container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(relaySettingsProvider);
      await settleBackgroundStorage();

      expect(
        container.read(relaySettingsProvider).urls,
        isNot(contains('wss://nostr.mom')),
        reason: 'a migration that runs twice is a setting that cannot be unset',
      );
    });
  });
}
