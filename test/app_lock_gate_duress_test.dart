import 'package:cubechat/features/profile/data/app_lock_controller.dart';
import 'package:cubechat/features/profile/presentation/app_lock_gate.dart';
import 'package:cubechat/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// A lock already reset by the wipe, which is what the gate sees for most of
/// a duress wipe: `emergencyWipe` switches the lock off long before it has
/// erased the chats. No Hive — the state is handed over.
class _ResetLock extends AppLockController {
  @override
  AppLockState build() => const AppLockState();
}

class _Wiping extends DuressWipe {
  @override
  bool build() => true;
}

Widget _app({required bool wiping}) => ProviderScope(
      overrides: [
        appLockControllerProvider.overrideWith(_ResetLock.new),
        if (wiping) duressWipeProvider.overrideWith(_Wiping.new),
      ],
      child: const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: Locale('en'),
        home: AppLockGate(child: Text('the chats')),
      ),
    );

void main() {
  testWidgets('the cover stays up while a duress wipe runs', (tester) async {
    await tester.pumpWidget(_app(wiping: true));
    await tester.pump();

    // The conversations are still in the tree (the gate never throws them
    // away) but out of sight and out of reach, behind the lock screen.
    expect(find.text('Enter your code'), findsOneWidget);
    expect(find.text('the chats').hitTestable(), findsNothing);
  });

  testWidgets('with no wipe, a reset lock covers nothing', (tester) async {
    await tester.pumpWidget(_app(wiping: false));
    await tester.pump();

    expect(find.text('Enter your code'), findsNothing);
    expect(find.text('the chats').hitTestable(), findsOneWidget);
  });
}
