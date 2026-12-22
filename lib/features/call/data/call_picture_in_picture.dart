import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/util/debug_log.dart';
import '../../../core/util/platform_info.dart';

/// A button of the window, pressed.
enum CallPictureAction { mute, camera, end }

/// What the window's buttons show — "the microphone, the camera on and off,
/// like in Telegram" (2026-12-22).
///
/// Android only. An iPhone's window for a call has the system's two buttons,
/// close and back to the app, and no way to add one: `AVPictureInPictureController`
/// offers none, and touches never reach the view inside it.
@immutable
class CallPictureButtons {
  const CallPictureButtons({
    required this.muted,
    required this.cameraOn,
    required this.muteLabel,
    required this.cameraLabel,
    required this.endLabel,
  });

  final bool muted;

  /// Null when the call has no camera button — see `CallController.canVideo`.
  final bool? cameraOn;

  /// Read out by a screen reader; the window shows only the icons.
  final String muteLabel;
  final String cameraLabel;
  final String endLabel;

  @override
  bool operator ==(Object other) =>
      other is CallPictureButtons &&
      other.muted == muted &&
      other.cameraOn == cameraOn &&
      other.muteLabel == muteLabel &&
      other.cameraLabel == cameraLabel &&
      other.endLabel == endLabel;

  @override
  int get hashCode =>
      Object.hash(muted, cameraOn, muteLabel, cameraLabel, endLabel);
}

/// What a call asks of the phone's own picture-in-picture window.
///
/// "When I leave the app during a video call, their picture should stay on
/// the screen, the way Telegram's does" (2026-12-14). The phone draws that
/// window, not the app: Android shrinks the whole activity into it, and iOS
/// shows a layer the app feeds with frames. Either way the app only says
/// whether leaving it now should open one, and the shape to open it in.
@immutable
class CallPictureRequest {
  const CallPictureRequest({
    required this.live,
    this.theirTrack,
    this.ourTrack,
    this.aspect = defaultAspect,
    this.buttons,
  });

  /// No call: any window still up is closed.
  static const none = CallPictureRequest(live: false);

  /// Upright, the way a phone sends its picture, until a renderer has said.
  static const double defaultAspect = 9 / 16;

  /// A call is going on, so a window that is already up stays up — through
  /// a few seconds of their camera being off, say. When it is not, the window
  /// closes.
  final bool live;

  /// Their picture's video track, while it is arriving: leaving the app now
  /// opens the window. Null in a voice call, which never opens one.
  final String? theirTrack;

  /// Our camera's track while it is on, shown small in the window's corner.
  /// It never opens the window by itself. Only iOS draws from it: on Android
  /// the app is what the window shows, and draws it itself.
  final String? ourTrack;

  /// Their picture's width over height.
  final double aspect;

  final CallPictureButtons? buttons;

  /// Leaving the app opens the window.
  bool get armed => live && theirTrack != null;

  @override
  bool operator ==(Object other) =>
      other is CallPictureRequest &&
      other.live == live &&
      other.theirTrack == theirTrack &&
      other.ourTrack == ourTrack &&
      other.buttons == buttons &&
      (other.aspect - aspect).abs() < 0.01;

  @override
  int get hashCode => Object.hash(live, theirTrack, ourTrack, buttons);

  @override
  String toString() =>
      'CallPictureRequest(live: $live, track: $theirTrack, ours: $ourTrack, '
      'aspect: '
      '${aspect.toStringAsFixed(2)})';
}

/// The request for a call that is [active] and receiving [theirTrack] — the
/// id of their picture's video track, null while no picture arrives.
///
/// Only their picture opens the window: ours alone is a camera pointed at
/// whoever is holding the phone, which is not worth a window over their other
/// apps, and a voice call has nothing to show at all.
CallPictureRequest callPictureRequest({
  required bool active,
  required String? theirTrack,
  required double aspect,
  String? ourTrack,
  CallPictureButtons? buttons,
}) {
  if (!active) return CallPictureRequest.none;
  return CallPictureRequest(
    live: true,
    theirTrack: theirTrack,
    ourTrack: ourTrack,
    buttons: buttons,
    aspect: aspect.isFinite && aspect > 0
        ? aspect
        : CallPictureRequest.defaultAspect,
  );
}

/// The phone's picture-in-picture window for a video call.
abstract class CallPictureInPicture {
  /// Whether the app itself is drawn inside the window — Android's way, where
  /// the call screen has to give the window their picture and nothing else.
  /// On iOS the window shows a layer of its own and the app is not drawn.
  bool get drawsApp;

  /// The window is up. Its going down — opened back into the app, or closed —
  /// brings the call screen back.
  ValueListenable<bool> get open;

  /// Told when a button of the window is pressed.
  abstract ValueChanged<CallPictureAction>? onAction;

  void request(CallPictureRequest request);
}

/// For a test, a desktop and the web: there is no such window, and nothing is
/// asked.
class NoCallPictureInPicture implements CallPictureInPicture {
  NoCallPictureInPicture({this.drawsApp = false});

  @override
  final bool drawsApp;

  @override
  final ValueNotifier<bool> open = ValueNotifier(false);

  @override
  ValueChanged<CallPictureAction>? onAction;

  /// Every change asked for, for a test to read.
  final requests = <CallPictureRequest>[];

  @override
  void request(CallPictureRequest request) {
    if (requests.isEmpty || requests.last != request) requests.add(request);
  }
}

/// `cubechat/call_pip`: `MainActivity.kt` on Android,
/// `CubechatCallPictureInPicture.swift` on iOS.
///
/// Dart to there: `update` with `live`, `track`, `ours`, `aspect` and what the
/// buttons show. There to Dart: `open` with whether the window is up, and from
/// Android `action` with the button pressed.
class PlatformCallPictureInPicture implements CallPictureInPicture {
  PlatformCallPictureInPicture({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('cubechat/call_pip') {
    _channel.setMethodCallHandler(_fromPlatform);
  }

  final MethodChannel _channel;

  @override
  bool get drawsApp => PlatformInfo.isAndroid;

  @override
  final ValueNotifier<bool> open = ValueNotifier(false);

  @override
  ValueChanged<CallPictureAction>? onAction;

  CallPictureRequest? _sent;

  /// One at a time and in order, so a quick arm-and-disarm never lands the
  /// other way round.
  Future<void> _work = Future<void>.value();

  @override
  void request(CallPictureRequest request) {
    if (request == _sent) return;
    _sent = request;
    _work = _work.then((_) => _send(request));
  }

  Future<void> _send(CallPictureRequest request) async {
    final buttons = request.buttons;
    try {
      await _channel.invokeMethod<void>('update', <String, Object?>{
        'live': request.live,
        'track': request.theirTrack,
        'ours': request.ourTrack,
        'aspect': request.aspect,
        if (buttons != null) ...{
          'muted': buttons.muted,
          'camera': buttons.cameraOn,
          'labels': <String, String>{
            CallPictureAction.mute.name: buttons.muteLabel,
            CallPictureAction.camera.name: buttons.cameraLabel,
            CallPictureAction.end.name: buttons.endLabel,
          },
        },
      });
    } catch (e) {
      // A phone without the feature, or with it turned off for the app in
      // its settings: the call goes on without a window.
      DebugLog.instance.log('CALL', 'picture-in-picture not available: $e');
    }
  }

  Future<void> _fromPlatform(MethodCall call) async {
    if (call.method == 'open') {
      final now = call.arguments == true;
      if (now != open.value) {
        DebugLog.instance.log(
          'CALL',
          now ? 'picture-in-picture opened' : 'picture-in-picture closed',
        );
      }
      open.value = now;
    } else if (call.method == 'action') {
      final action = CallPictureAction.values.asNameMap()[call.arguments];
      if (action == null) return;
      DebugLog.instance.log('CALL', '${action.name} pressed in the window');
      onAction?.call(action);
    }
  }
}

final callPictureInPictureProvider = Provider<CallPictureInPicture>(
  (ref) => PlatformInfo.isMobile
      ? PlatformCallPictureInPicture()
      : NoCallPictureInPicture(),
);
