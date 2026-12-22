import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart'
    show MediaStream, RTCVideoRenderer, RTCVideoView, RTCVideoViewObjectFit;
import 'package:wakelock_plus/wakelock_plus.dart';
import '../../../app/app_shell.dart';
import '../../../core/theme/colors.dart';
import '../../../core/util/debug_log.dart';
import '../../../core/util/motion.dart';
import '../../../core/util/platform_info.dart';
import '../../../core/widgets/bar_glass.dart';
import '../../../l10n/app_localizations.dart';
import '../../peers/presentation/widgets/peer_avatar.dart';
import '../data/call_controller.dart';
import '../data/call_media.dart';
import '../data/call_picture_in_picture.dart';
import '../data/call_screen_access.dart';
import '../domain/call_state_machine.dart';

/// Asks the phone not to dim or lock while a call fills the screen. A provider
/// so a test can see the request without a platform underneath it.
///
/// Only the idle timer: Android's near-ear sensor ([NearEar]) still blanks the
/// screen against a cheek. A refusal costs a dimmed screen and nothing else,
/// so it is logged and the call goes on.
final keepScreenOnProvider = Provider<Future<void> Function(bool on)>(
  (ref) => (on) async {
    try {
      await WakelockPlus.toggle(enable: on);
    } catch (e) {
      DebugLog.instance.log('CALL', 'could not hold the screen on: $e');
    }
  },
);

/// Says that a chat was opened from outside the app's own screens — a tapped
/// notification — so a call covering it has to step aside.
class ChatOpenedSignal extends ChangeNotifier {
  void fire() => notifyListeners();
}

final chatOpenedSignalProvider =
    Provider<ChatOpenedSignal>((ref) => ChatOpenedSignal());

/// The call, drawn over whatever the router is showing.
///
/// Kept inside the app lock: incoming calls never bypass the lock screen.
///
/// **This lives above the router, and that constrains everything under it.**
/// It is mounted in `MaterialApp.router`'s `builder` so a call survives
/// navigation, which means there is no Router, no Navigator and no Overlay
/// above anything it draws. A widget that looks one of those up throws while
/// building, and a release build paints that as an empty rectangle — here the
/// size of the screen. That shipped once: `BackButtonListener` asks for the
/// Router, and tapping Call on a real phone turned the screen white and left it
/// there. So back is taken from the router's own dispatcher, handed in from
/// app.dart, and the controls carry no tooltips (a tooltip needs an Overlay).
/// `test/call_screen_mount_test.dart` mounts this exactly as the app does; it
/// is the check that anything added here can actually be built.
///
/// **A call can be put away, the way Telegram puts one away.** The screen
/// folds into [CallIsland] — a capsule under the status bar with the name, the
/// time, mute and end — and the app underneath is usable again: chats open,
/// messages send, and a tap on the island brings the call back. The rest of the
/// app is told the island is there by a taller top inset, so every header moves
/// down under it instead of hiding behind it. A video call leaves its picture
/// too, in a small window over the app that can be dragged to any corner.
class CallHost extends ConsumerStatefulWidget {
  const CallHost({
    super.key,
    required this.child,
    required this.backButtonDispatcher,
    this.onAppLeft,
  });
  final Widget child;

  /// The app went away into the phone's small window. On Android that is the
  /// activity itself, still visible, so the system never says `paused` — and
  /// the app lock, which starts from `paused`, did not hear that anybody had
  /// left: whoever picked the phone up opened the window back into every chat
  /// with no code asked (found 2026-12-22). This is what tells it.
  final VoidCallback? onAppLeft;

  /// The router's root dispatcher. While a call is on screen a child of it
  /// takes priority, so the back key answers the call screen instead of
  /// popping the page hidden underneath it.
  final BackButtonDispatcher backButtonDispatcher;

  @override
  ConsumerState<CallHost> createState() => _CallHostState();
}

class _CallHostState extends ConsumerState<CallHost>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  ChildBackButtonDispatcher? _back;

  /// **The call screen rises from the bottom and goes back down.** It used to
  /// appear and vanish in a single frame - dialling, answering, putting the
  /// call away and closing it all cut straight to the next picture. "It
  /// should come up smoothly from the bottom and close downwards" was the ask.
  ///
  /// 0 is below the screen, 1 is in place. A slide rather than a fade: moving
  /// a finished layer is the cheap animation (see `BranchContainer`), and it
  /// is also the gesture a sheet makes.
  late final AnimationController _sheet;

  late final Animation<Offset> _slide;

  /// Made in [initState], not lazily: a `late final` first touched in
  /// [dispose] builds a ticker there, and a ticker asks the tree for
  /// `TickerMode` - which an unmounting element may no longer do.
  void _makeSheet() {
    _sheet = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 340),
      reverseDuration: const Duration(milliseconds: 260),
    )..addStatusListener(_onSheetStatus);
    _slide = Tween<Offset>(
      begin: const Offset(0, 1),
      end: Offset.zero,
    ).animate(
      CurvedAnimation(
        parent: _sheet,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      ),
    );
  }

  void _onSheetStatus(AnimationStatus status) {
    // Gone for good only once it is out of sight; fully risen is when the app
    // underneath stops being drawn (see [build]). With Reduce Motion the jump
    // happens inside build, where a setState is not allowed, so there it
    // waits for the frame to finish.
    if (!mounted) return;
    if (status != AnimationStatus.dismissed &&
        status != AnimationStatus.completed) {
      return;
    }
    void settle() {
      if (!mounted) return;
      setState(() {
        if (_sheet.isDismissed) _leaving = null;
      });
    }

    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => settle());
    } else {
      settle();
    }
  }

  /// The screen as it last looked, drawn while it slides away. The same
  /// widget instance, so nothing under it rebuilds on the way down - a call
  /// that has just been dismissed has no name left to show, and the screen
  /// would otherwise empty itself mid-slide.
  Widget? _leaving;
  bool _expandedBefore = false;

  /// Put away into the island. Reset for every new call, so a call that was
  /// minimised does not make the next one start out of sight.
  bool _minimized = false;

  /// Width over height of the picture in the window a put-away video call
  /// leaves over the app; upright until its renderer knows.
  double _awayAspect = 9 / 16;

  void _noteAwayAspect(double aspect) {
    if (mounted && (aspect - _awayAspect).abs() > 0.01) {
      setState(() => _awayAspect = aspect);
    }
  }

  String? _shownPeer;
  CallPhase? _shownPhase;

  /// The phone's own picture-in-picture window, which leaving the app during
  /// a video call opens over the home screen — see [CallPictureInPicture].
  /// Read once: [dispose] closes it, and may no longer ask `ref`.
  late final CallPictureInPicture _pip =
      ref.read(callPictureInPictureProvider);

  /// Their picture's width over height, from whichever renderer is drawing
  /// it, for the shape the window opens in.
  double _theirAspect = CallPictureRequest.defaultAspect;

  void _noteTheirAspect(double aspect) => _theirAspect = aspect;

  bool _inWindow = false;

  /// The window went down — opened back into the app, or closed. Either way
  /// the call comes back full screen, the way Telegram's does: whoever left
  /// the app with a video call going returns to the call.
  ///
  /// Unless they came back for a chat: see [_putAwayForChat].
  void _onWindow() {
    final open = _pip.open.value;
    if (!mounted || open == _inWindow) return;
    if (open && _pip.drawsApp) widget.onAppLeft?.call();
    setState(() {
      _inWindow = open;
      if (open) return;
      if (!_chatAsked) _minimized = false;
      _chatAsked = false;
    });
  }

  /// A chat was opened from a notification while the window was up, so its
  /// going down must not bring the call back over that chat.
  bool _chatAsked = false;

  /// A notification was tapped: the person wants that chat, and the call goes
  /// into the island. The tap and the window going down come in either order.
  void _putAwayForChat() {
    if (!mounted || !CallIsland.canMinimize(ref.read(callControllerProvider))) {
      return;
    }
    setState(() {
      _minimized = true;
      _chatAsked = _inWindow;
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _makeSheet();
    _pip.open.addListener(_onWindow);
    _pip.onAction = _onWindowButton;
    _chatOpened.addListener(_putAwayForChat);
  }

  late final ChatOpenedSignal _chatOpened = ref.read(chatOpenedSignalProvider);

  /// The window's own buttons do what the call screen's do.
  void _onWindowButton(CallPictureAction action) {
    if (!mounted) return;
    final call = ref.read(callControllerProvider);
    if (!call.active) return;
    switch (action) {
      case CallPictureAction.mute:
        unawaited(call.toggleMute());
      case CallPictureAction.camera:
        unawaited(call.toggleCamera());
      case CallPictureAction.end:
        call.hangUp();
    }
  }

  // Here rather than in the controller, which is plain Dart with no binding in
  // its tests. This widget lives as long as the app does, above the router.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    ref.read(callControllerProvider).noteLifecycle(state);
    // Back from the system settings the Profile switch sent somebody to: the
    // only way that answer changes is out there, so it is read again here.
    if (state == AppLifecycleState.resumed) {
      unawaited(ref.read(callScreenAccessProvider.notifier).refresh());
      // Asked again: the system can drop the request while another app has
      // the screen, and nothing tells us it did.
      if (_screenHeld) unawaited(_setScreenOn(true));
    }
  }

  /// A call is filling the screen, so the phone has been asked to stay awake.
  bool _screenHeld = false;

  /// Read once, on first use: [dispose] has to be able to call it, and a
  /// widget that is going away may no longer ask `ref` for anything.
  late final Future<void> Function(bool) _setScreenOn =
      ref.read(keepScreenOnProvider);

  void _holdScreen(bool hold) {
    if (hold == _screenHeld) return;
    _screenHeld = hold;
    unawaited(_setScreenOn(hold));
  }

  Future<bool> _onBack() async {
    final call = ref.read(callControllerProvider);
    if (!call.active) {
      call.dismiss();
    } else if (CallIsland.canMinimize(call)) {
      // Back puts a live call away, as it does in Telegram. Hanging up stays a
      // button: back is a gesture people make without looking.
      setState(() => _minimized = true);
    }
    return true;
  }

  void _holdBack(bool showing) {
    if (showing && _back == null) {
      _back = widget.backButtonDispatcher.createChildBackButtonDispatcher()
        ..addCallback(_onBack)
        ..takePriority();
    } else if (!showing && _back != null) {
      // Removing its last callback makes a child dispatcher step back from
      // its parent on its own, so the router has back again.
      _back!.removeCallback(_onBack);
      _back = null;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pip.open.removeListener(_onWindow);
    _pip.onAction = null;
    _chatOpened.removeListener(_putAwayForChat);
    _pip.request(CallPictureRequest.none);
    _holdBack(false);
    _holdScreen(false);
    _sheet.dispose();
    super.dispose();
  }

  /// Start the slide the call's state asks for, from wherever it is now, so
  /// putting a call away mid-rise turns round instead of jumping.
  void _moveSheet(bool expanded) {
    if (expanded == _expandedBefore) return;
    _expandedBefore = expanded;
    final reduced = AppMotion.reduced(context);
    if (expanded) {
      if (reduced) {
        _sheet.value = 1;
      } else {
        unawaited(_sheet.forward());
      }
    } else {
      if (reduced) {
        _sheet.value = 0;
      } else {
        unawaited(_sheet.reverse());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final call = ref.watch(callControllerProvider);
    if (_shownPeer != call.peerId) {
      _shownPeer = call.peerId;
      _minimized = false;
      _chatAsked = false;
    }
    // A call that starts ringing here always comes up full screen: the answer
    // button is not something to find inside a capsule.
    if (_shownPhase != call.phase) {
      if (call.phase == CallPhase.incoming) _minimized = false;
      _shownPhase = call.phase;
    }
    // A call that ends while put away has nothing left to show. Its outcome is
    // already in the chat, so it is dismissed rather than unfolding a "call
    // ended" screen over whatever the person was reading.
    if (_minimized && !call.active && call.peerId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final latest = ref.read(callControllerProvider);
        if (!latest.active) latest.dismiss();
      });
    }

    // Asked on every build and sent only when it changes: whether leaving the
    // app now should open the phone's window over the home screen.
    final theirs = call.active ? call.remoteVideo : null;
    final ours = call.active && call.cameraOn ? call.localVideo : null;
    final t = AppLocalizations.of(context);
    _pip.request(
      callPictureRequest(
        active: call.active,
        theirTrack: theirs?.getVideoTracks().firstOrNull?.id,
        ourTrack: ours?.getVideoTracks().firstOrNull?.id,
        aspect: _theirAspect,
        buttons: CallPictureButtons(
          muted: call.micMuted,
          cameraOn: call.canVideo ? call.cameraOn : null,
          muteLabel: t.callMicrophone,
          cameraLabel: t.callCamera,
          endLabel: t.callEnd,
        ),
      ),
    );
    // Android draws the app itself in that window, a few centimetres across:
    // their picture fills it, ours sits in the corner, and nothing else is
    // drawn — no island, no name. Its buttons are the system's. Everything underneath stays mounted, offstage, so the
    // call screen and the app are as they were when the window opens back.
    final windowed = _pip.drawsApp && _inWindow && call.peerId != null;

    final showing = call.peerId != null;
    final island = showing && _minimized && call.active;
    final pictureAway = island
        ? call.remoteVideo ?? (call.cameraOn ? call.localVideo : null)
        : null;
    final expanded = showing && !island && !(_minimized && !call.active);
    _holdBack(expanded);
    _moveSheet(expanded);
    // Full screen and still live ("so the screen does not go out", 2026-11-09).
    // Folded into the island the person is reading chats, and the phone should
    // sleep as it always does; a call that is over has nothing to watch.
    _holdScreen(expanded && call.active);
    if (expanded) {
      _leaving = CallScreen(
        call: call,
        onMinimize: CallIsland.canMinimize(call)
            ? () => setState(() => _minimized = true)
            : null,
        onTheirAspect: _noteTheirAspect,
      );
    }
    final screen = _leaving;
    final onScreen = screen != null &&
        (expanded || _sheet.status != AnimationStatus.dismissed);

    final media = MediaQuery.of(context);
    // The call fills the screen and has finished rising: the app under it is
    // not seen at all, and stops being drawn. While a picture comes in, every
    // frame of it composited the whole chat list underneath as well — the
    // full-screen gradients and glass that are most of what the GPU spends
    // its time on (perf-triage). Offstage keeps every page's state, and
    // TickerMode stops anything down there animating for nobody. Drawn again
    // the moment the call starts to fold away, so the slide shows it.
    final covered = (expanded && _sheet.isCompleted) || windowed;
    return Stack(children: [
      // Every screen under the island reads its top inset from here, so the
      // headers step down by the island's height instead of sitting under it.
      MediaQuery(
        data: island
            ? media.copyWith(
                padding: media.padding.copyWith(
                  top: media.padding.top + CallIsland.reservedHeight,
                ),
                viewPadding: media.viewPadding.copyWith(
                  top: media.viewPadding.top + CallIsland.reservedHeight,
                ),
              )
            : media,
        child: Offstage(
          offstage: covered,
          child: TickerMode(
            enabled: !covered,
            child: ExcludeFocus(excluding: expanded, child: widget.child),
          ),
        ),
      ),
      if (island && !windowed)
        Positioned(
          top: media.padding.top + 4,
          left: 10,
          right: 10,
          child: CallIsland(
            call: call,
            onExpand: () => setState(() => _minimized = false),
          ),
        ),
      // A video call put away keeps its picture in a window over the app, the
      // way Telegram's does ("when it is minimised, like in Telegram",
      // 2026-12-14): theirs, or ours while theirs is not coming. Dragged to
      // any corner, a tap brings the call back. The island above it keeps
      // mute and the red button, so the window carries none.
      if (island && pictureAway != null)
        Positioned.fill(
          child: Offstage(
            offstage: windowed,
            child: _FloatingPicture(
              margins: EdgeInsets.fromLTRB(
                12,
                media.padding.top + CallIsland.reservedHeight + 8,
                12,
                AppShell.barTop(context) + 8,
              ),
              size: smallPictureSize(_awayAspect),
              duration: AppMotion.entrance,
              corner: Alignment.topRight,
              onTap: () => setState(() => _minimized = false),
              child: Semantics(
                button: true,
                label: call.name,
                excludeSemantics: true,
                child: _PictureFrame(
                  child: _VideoSurface(
                    stream: pictureAway,
                    mirror: identical(pictureAway, call.localVideo) &&
                        !PlatformInfo.isMobile &&
                        call.frontCamera,
                    onAspect: (aspect) {
                      _noteAwayAspect(aspect);
                      if (identical(pictureAway, theirs)) {
                        _noteTheirAspect(aspect);
                      }
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      if (onScreen)
        Positioned.fill(
          // On its way down it no longer takes touches: the app underneath is
          // already the one being used.
          child: Offstage(
            offstage: windowed,
            child: IgnorePointer(
              ignoring: !expanded,
              child: SlideTransition(
                position: _slide,
                child: RepaintBoundary(child: screen),
              ),
            ),
          ),
        ),
      if (windowed)
        Positioned.fill(
          child: _WindowPicture(call: call, onAspect: _noteTheirAspect),
        ),
    ]);
  }
}

/// The call, folded into a capsule at the top of the app.
///
/// Telegram's shape for the same thing: who, how long, and the two controls a
/// call is most often reached for without going back into it — the microphone
/// and the red button. Everything else is a tap away on the full screen.
class CallIsland extends StatelessWidget {
  const CallIsland({super.key, required this.call, required this.onExpand});

  final CallController call;
  final VoidCallback onExpand;

  static const double height = 52;

  /// What the island takes from the top of the app, its margins included.
  static const double reservedHeight = height + 8;

  /// Any live call can be put away except one still ringing here, whose answer
  /// button has to stay in reach.
  static bool canMinimize(CallController call) =>
      call.active && call.phase != CallPhase.incoming;

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context);
    final talking = call.phase == CallPhase.talking;
    final status = talking
        ? callClock(call.elapsed)
        : call.preparing
            ? t.callPreparing
            : switch (call.phase) {
                CallPhase.dialing => t.callDialing,
                CallPhase.ringing => t.callRinging,
                CallPhase.connecting => t.callConnecting,
                _ => '',
              };
    // The nav bar's own pane of glass. It was a green gradient with a wide
    // soft shadow of its own, which painted a dark band round the capsule -
    // reported as "there is a background, a shadow or a border behind it, and
    // there should not be; make it like the bar's island". [BarGlass] is that
    // island, with its tight shadows and hairline, so the two cannot drift.
    return Semantics(
      container: true,
      button: true,
      label: '${call.name}, $status',
      child: BarGlass(
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onExpand,
            customBorder: const StadiumBorder(),
            child: SizedBox(
              height: height,
              child: Row(
                children: [
                  const SizedBox(width: 6),
                  PeerAvatar(
                    peerId: call.peerId ?? '',
                    label: call.name,
                    size: 40,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          call.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppColors.textOnGlass,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          status,
                          maxLines: 1,
                          style: TextStyle(
                            color: AppColors.brandPrimary,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (talking)
                    _IslandButton(
                      icon: call.micMuted
                          ? Icons.mic_off_rounded
                          : Icons.mic_rounded,
                      label: t.callMicrophone,
                      background: call.micMuted
                          ? AppColors.textOnGlass
                          : AppColors.glass(0.14),
                      foreground: call.micMuted
                          ? AppColors.bgDeep
                          : AppColors.textOnGlass,
                      onTap: () => unawaited(call.toggleMute()),
                    ),
                  const SizedBox(width: 6),
                  _IslandButton(
                    icon: Icons.call_end_rounded,
                    label: t.callEnd,
                    background: AppColors.danger,
                    foreground: Colors.white,
                    onTap: () => call.hangUp(),
                  ),
                  const SizedBox(width: 6),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _IslandButton extends StatelessWidget {
  const _IslandButton({
    required this.icon,
    required this.label,
    required this.background,
    required this.foreground,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color background;
  final Color foreground;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        child: Material(
          color: background,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: SizedBox(
              width: 40,
              height: 40,
              child: Icon(icon, size: 22, color: foreground),
            ),
          ),
        ),
      );
}

/// `3:07`, `12:45`, `1:02:09` — the way a call's length is read aloud.
String callClock(Duration elapsed) {
  final hours = elapsed.inHours;
  final minutes = elapsed.inMinutes.remainder(60);
  final seconds = elapsed.inSeconds.remainder(60).toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:$seconds';
  }
  return '$minutes:$seconds';
}

/// How big the small picture is for a video of this width-to-height.
///
/// Shaped like the video, so all of it shows. It was a fixed 104 × 144, and a
/// phone's upright 9:16 picture filled that by losing its top and bottom —
/// asked for against Telegram's, "so it takes in more of the video"
/// (screenshots, 2026-11-09). A computer's camera is wide, so it gets a wide
/// frame rather than a slice out of its middle.
@visibleForTesting
Size smallPictureSize(double aspect) {
  if (aspect >= 1) {
    const width = 176.0;
    return Size(width, (width / aspect).clamp(90.0, 140.0));
  }
  const width = 104.0;
  return Size(width, (width / aspect).clamp(140.0, 200.0));
}

/// Where a picture let go of comes to rest: the corner of [travel] — the
/// rectangle its top-left corner may sit in — that it was thrown towards.
///
/// Telegram's rule ("drag it round the screen like in Telegram", 2026-12-14):
/// it goes where it was flung, not only where the finger lifted, so a flick
/// across the screen lands on the far side. [velocity] is in points a second;
/// it carries the picture on for [_flingCarry] before the nearest corner is
/// taken.
@visibleForTesting
Alignment restingCorner({
  required Rect travel,
  required Offset origin,
  required Offset velocity,
}) {
  final landed = origin + velocity * _flingCarry;
  return Alignment(
    landed.dx < travel.center.dx ? -1 : 1,
    landed.dy < travel.center.dy ? -1 : 1,
  );
}

/// How far a flick carries a picture, in seconds of its speed at release.
const double _flingCarry = 0.15;

/// The top-left of a picture resting in [corner] of [travel].
Offset _cornerOrigin(Alignment corner, Rect travel) => Offset(
      travel.left + (corner.x + 1) / 2 * travel.width,
      travel.top + (corner.y + 1) / 2 * travel.height,
    );

/// A picture over the call or over the app, that a finger can pick up, carry
/// anywhere and let go of — and that then flies to the nearest corner.
///
/// Fills its [Stack] slot but takes touches only on the picture: the rest of
/// it is a [Stack] with nothing else in it, which no hit lands on, so what is
/// underneath keeps working.
///
/// [margins] is how far from each edge it rests; a change to them — the
/// buttons sailing away, say — moves it over [duration] to the same corner of
/// the new room. Wherever it is dragged, it may cross them while held.
class _FloatingPicture extends StatefulWidget {
  const _FloatingPicture({
    required this.margins,
    required this.size,
    required this.duration,
    required this.onTap,
    required this.child,
    this.corner = Alignment.bottomRight,
  });

  final EdgeInsets margins;
  final Size size;
  final Duration duration;
  final VoidCallback onTap;
  final Widget child;

  /// Where it starts.
  final Alignment corner;

  @override
  State<_FloatingPicture> createState() => _FloatingPictureState();
}

class _FloatingPictureState extends State<_FloatingPicture> {
  late Alignment _corner = widget.corner;

  /// Its top-left while a finger holds it; null at rest.
  Offset? _held;

  /// Flying to a corner after a release, with its own curve and duration.
  bool _flying = false;

  Rect _travel = Rect.zero;
  Size _area = Size.zero;

  void _pick(DragStartDetails _) =>
      setState(() => _held = _cornerOrigin(_corner, _travel));

  void _carry(DragUpdateDetails details) {
    final held = _held;
    if (held == null) return;
    final next = held + details.delta;
    setState(() {
      _held = Offset(
        next.dx.clamp(0, math.max(0, _area.width - widget.size.width)),
        next.dy.clamp(0, math.max(0, _area.height - widget.size.height)),
      );
    });
  }

  void _drop(DragEndDetails details) {
    final held = _held;
    if (held == null) return;
    setState(() {
      _corner = restingCorner(
        travel: _travel,
        origin: held,
        velocity: details.velocity.pixelsPerSecond,
      );
      _held = null;
      _flying = true;
    });
  }

  void _cancel() {
    if (_held == null) return;
    setState(() {
      _held = null;
      _flying = true;
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) {
          final m = widget.margins;
          final size = widget.size;
          _area = box.biggest;
          _travel = Rect.fromLTRB(
            m.left,
            m.top,
            math.max(m.left, _area.width - m.right - size.width),
            math.max(m.top, _area.height - m.bottom - size.height),
          );
          final origin = _held ?? _cornerOrigin(_corner, _travel);
          return Stack(
            children: [
              AnimatedPositioned(
                // Glued to the finger while held; a short overshoot into the
                // corner after, the way Telegram's lands.
                duration: _held != null
                    ? Duration.zero
                    : AppMotion.duration(
                        context,
                        _flying ? AppMotion.entrance : widget.duration,
                      ),
                curve: _flying ? AppMotion.pop : AppMotion.curve,
                onEnd: () => _flying = false,
                left: origin.dx,
                top: origin.dy,
                width: size.width,
                height: size.height,
                child: GestureDetector(
                  onTap: widget.onTap,
                  onPanStart: _pick,
                  onPanUpdate: _carry,
                  onPanEnd: _drop,
                  onPanCancel: _cancel,
                  child: AnimatedScale(
                    // Lifted a little while held, so it reads as picked up.
                    scale: _held != null && !AppMotion.reduced(context)
                        ? 1.05
                        : 1,
                    duration: AppMotion.feedback,
                    curve: AppMotion.curve,
                    child: widget.child,
                  ),
                ),
              ),
            ],
          );
        },
      );
}

/// All that Android's picture-in-picture window shows of a call: their
/// picture, edge to edge, ours small in the corner while our camera is on
/// ("and my own small one, like in Telegram", 2026-12-22), and nothing to
/// press — a touch in the window never reaches the app, and its buttons are
/// the system's ([CallPictureButtons]). Their face while their picture is not
/// coming, so a camera turned off for a moment leaves somebody in the window
/// rather than a black square.
class _WindowPicture extends StatefulWidget {
  const _WindowPicture({required this.call, required this.onAspect});

  final CallController call;
  final ValueChanged<double> onAspect;

  @override
  State<_WindowPicture> createState() => _WindowPictureState();
}

class _WindowPictureState extends State<_WindowPicture> {
  double _ourAspect = CallPictureRequest.defaultAspect;

  void _noteOurAspect(double aspect) {
    if (mounted && (aspect - _ourAspect).abs() > 0.01) {
      setState(() => _ourAspect = aspect);
    }
  }

  @override
  Widget build(BuildContext context) {
    final call = widget.call;
    final theirs = call.active ? call.remoteVideo : null;
    final ours = call.active && call.cameraOn ? call.localVideo : null;
    return IgnorePointer(
      child: ColoredBox(
        color: Colors.black,
        child: LayoutBuilder(
          builder: (context, room) {
            final size = windowSelfSize(room.biggest, _ourAspect);
            final gap = room.biggest.shortestSide * 0.05;
            return Stack(
              fit: StackFit.expand,
              children: [
                if (theirs != null)
                  _VideoSurface(stream: theirs, onAspect: widget.onAspect)
                else
                  Center(
                    child: PeerAvatar(
                      peerId: call.peerId ?? '',
                      label: call.name,
                      size: 64,
                    ),
                  ),
                if (ours != null)
                  Positioned(
                    right: gap,
                    bottom: gap,
                    width: size.width,
                    height: size.height,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(size.width * 0.15),
                      // Not mirrored here: a phone's front lens leaves its
                      // frames mirrored already (see mirrorHere).
                      child: _VideoSurface(
                        stream: ours,
                        onAspect: _noteOurAspect,
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// How big our own picture is inside the phone's [window], for a camera of
/// this width-to-height: a share of the window, since the person can pull it
/// to any size, and never more than a third of it either way.
/// `CallWindowView` in CubechatCallPictureInPicture.swift does the same.
@visibleForTesting
Size windowSelfSize(Size window, double aspect) {
  final most = window / 3;
  final width = math.min(most.width, most.height * aspect);
  return Size(width, width / aspect);
}

/// The rounded, hairlined frame both floating pictures share, fading in as it
/// appears. It goes at once: fading it out would keep a renderer on a stream
/// the camera has already let go of, for the sake of 200 ms.
class _PictureFrame extends StatelessWidget {
  const _PictureFrame({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: 1),
        duration: AppMotion.duration(context, AppMotion.control),
        builder: (_, opacity, child) => Opacity(opacity: opacity, child: child),
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: AppColors.glass(0.22)),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(18),
            child: ColoredBox(color: Colors.black, child: child),
          ),
        ),
      );
}

/// How far above the bottom of the screen the small picture sits: just over
/// the buttons and any pills on them, and down in the corner once a tap has
/// sent those away, the way Telegram's does.
@visibleForTesting
double smallPictureBottom({
  required double inset,
  required double rowHeight,
  required int notices,
  required bool controlsHidden,
}) {
  if (controlsHidden) return inset + 16;
  // The screen's 32 under the row, the 12 between row and pills, 34 a pill.
  return inset + 32 + rowHeight + 12 + notices * 34;
}

class CallScreen extends ConsumerStatefulWidget {
  const CallScreen({
    super.key,
    required this.call,
    this.onMinimize,
    this.onTheirAspect,
  });

  /// Folds the screen into [CallIsland]. Null while that is not allowed — a
  /// call still ringing here, or one already over.
  final VoidCallback? onMinimize;
  final CallController call;

  /// Told their picture's width over height, big or small, for the shape of
  /// the phone's picture-in-picture window.
  final ValueChanged<double>? onTheirAspect;

  @override
  ConsumerState<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends ConsumerState<CallScreen> {
  /// The list of places the sound can go, open over the controls.
  bool _routesOpen = false;

  /// Their picture fills the screen, so the words on it are white over a
  /// shade rather than the theme's text colour over the theme's background.
  bool _overVideo = false;

  /// Our camera big and theirs small, after a tap on the small picture.
  bool _swapped = false;

  /// The buttons have floated off the bottom, after a tap on the screen — "tap
  /// and the buttons sail down, like in Telegram" (2026-11-09).
  bool _controlsHidden = false;

  /// Whether a tap may do that at all; see where it is set in [build].
  bool _canHideControls = false;

  /// Width over height of the small picture, once its renderer knows. Upright
  /// until then: that is what a phone sends.
  double _smallAspect = 9 / 16;

  void _noteSmallAspect(double aspect) {
    if (mounted && (aspect - _smallAspect).abs() > 0.01) {
      setState(() => _smallAspect = aspect);
    }
  }

  CallController get call => widget.call;

  /// The whole screen is the switch. Wrapped round the finished screen: a
  /// detector inside the [Stack] would sit under the scroll view, which takes
  /// every hit. The buttons and the small picture are deeper and win their own
  /// taps, so only the empty parts of the screen reach this.
  Widget _tapTogglesControls(Widget screen) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: _canHideControls
            ? () => setState(() => _controlsHidden = !_controlsHidden)
            : null,
        child: screen,
      );

  Future<void> _onSpeaker() async {
    await call.refreshAudioRoutes();
    if (!mounted) return;
    // Two places to choose between is a switch; three or more is a list.
    if (call.hasHeadsetRoute) {
      setState(() => _routesOpen = true);
    } else {
      await call.toggleSpeaker();
    }
  }

  /// The route the sound is on, as far as this screen can tell: chosen by
  /// name, or the speaker switch.
  CallAudioRouteKind get _route =>
      call.audioRoute ??
      (call.speakerOn
          ? CallAudioRouteKind.speaker
          : call.hasHeadsetRoute
              ? call.audioRoutes
                  .firstWhere(
                    (r) =>
                        r.kind == CallAudioRouteKind.bluetooth ||
                        r.kind == CallAudioRouteKind.wired,
                  )
                  .kind
              : CallAudioRouteKind.earpiece);

  static IconData routeIcon(CallAudioRouteKind kind) => switch (kind) {
        CallAudioRouteKind.earpiece => Icons.phone_in_talk_rounded,
        CallAudioRouteKind.speaker => Icons.volume_up_rounded,
        CallAudioRouteKind.bluetooth => Icons.bluetooth_audio_rounded,
        CallAudioRouteKind.wired => Icons.headphones_rounded,
      };

  static String routeLabel(AppLocalizations t, CallAudioRoute route) =>
      switch (route.kind) {
        CallAudioRouteKind.earpiece => t.callRoutePhone,
        CallAudioRouteKind.speaker => t.callSpeaker,
        // The device's own name when it has one: "AirPods Pro" says which
        // headset, where "Bluetooth" does not.
        CallAudioRouteKind.bluetooth =>
          route.label.isEmpty ? t.callRouteBluetooth : route.label,
        CallAudioRouteKind.wired => t.callRouteHeadphones,
      };

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context);
    final talking = call.phase == CallPhase.talking;
    final incoming = call.phase == CallPhase.incoming && !call.preparing;
    // Their picture while it arrives; their face and name the way a voice
    // call shows them while it does not — camera off, app in the background,
    // or a build without video on their end.
    final remote = call.active ? call.remoteVideo : null;
    final local = call.active && call.cameraOn ? call.localVideo : null;
    // The big picture is theirs. With none arriving it is our own, the way
    // a video call shows you yourself while it rings, and the small one then
    // has nothing to show. A tap on the small one swaps the two.
    final swap = _swapped && remote != null && local != null;
    final big = swap ? local : (remote ?? local);
    final small = swap ? remote : (remote != null ? local : null);
    // On a phone the front lens's frames already leave mirrored — the
    // vendored flutter_webrtc flips them at the source, so the other side
    // sees the face its sender sees — and the preview draws them as they
    // are. Mirroring here instead went by [CallController.frontCamera],
    // which turns over when the flip *finishes*, while the renderer still
    // held the old lens's last frame: the rear picture showed mirrored for
    // about a second on every flip back (screen recording, 2026-12-11).
    // A computer's webcam is not flipped at the source, so it is here.
    final mirrorHere = !PlatformInfo.isMobile && call.frontCamera;
    final mirrorBig = identical(big, local) && mirrorHere;
    final mirrorSmall = identical(small, local) && mirrorHere;
    final status = call.preparing
        ? t.callPreparing
        : switch (call.phase) {
            CallPhase.incoming =>
              call.video ? t.callIncomingVideo : t.previewCallIncoming,
            CallPhase.dialing => t.callDialing,
            CallPhase.ringing => t.callRinging,
            CallPhase.connecting => t.callConnecting,
            CallPhase.talking => callClock(call.elapsed),
            _ => switch (call.error) {
                'microphone' => PlatformInfo.isWindows
                    ? t.callMicrophoneWindows
                    : t.callMicrophoneRequired,
                'elsewhere' => t.callElsewhere,
                'turn' => t.callRelayUnavailable,
                'busy' => t.callBusy,
                'noAnswer' => t.callNoAnswer,
                'unavailable' || 'media' || 'failed' => t.callFailed,
                'declined' => t.callDeclined,
                _ => t.callEnded,
              },
          };
    if (_routesOpen && !call.canUseSpeaker) _routesOpen = false;

    final route = _route;
    final routeName = switch (route) {
      CallAudioRouteKind.earpiece => t.callRoutePhone,
      CallAudioRouteKind.speaker => t.callSpeaker,
      CallAudioRouteKind.bluetooth => t.callRouteBluetooth,
      CallAudioRouteKind.wired => t.callRouteHeadphones,
    };

    // One row, spread across the width. The controls used to be a centred
    // `Wrap` of fixed 90-point cells, so two buttons huddled in the middle and
    // four wrapped onto a second line on a narrow phone. Asked for as "align
    // the icons across the width": every button gets an equal share of it.
    //
    // The microphone is there for the whole of a live call, the ringing
    // included: the person being called can answer already muted.
    //
    // Answer before Decline. They were the other way round, and "swap answer
    // and decline" was asked for - which also leaves the red button at the
    // right-hand end in every state of the call, ringing or talking.
    //
    // Left to right (asked for with screenshots, 2026-11-03): where the sound
    // goes, the camera, the microphone, then the red button. With our camera
    // on, the first place is flipping it, and the sound moves to the corner
    // of the header — a face on screen is a phone held away from the ear.
    final flipFirst = local != null && !incoming;
    final controls = <Widget>[
      if (flipFirst)
        _control(
          Icons.cameraswitch_rounded,
          t.callFlipCamera,
          () => unawaited(call.switchCamera()),
          selected: true,
        )
      // From the moment this phone dials, not only once the other side
      // answers: the ringing can go on the loudspeaker too.
      else if (call.canUseSpeaker)
        _control(
          routeIcon(route),
          call.hasHeadsetRoute ? routeName : t.callSpeaker,
          () => unawaited(_onSpeaker()),
          selected: route != CallAudioRouteKind.earpiece,
        ),
      // While a video call rings, so the person called can answer with the
      // camera already off; once any call is answered, so a voice call can
      // become a video one. Lit white while it is *off*, like the muted
      // microphone beside it: white is the state somebody has to notice.
      if (call.canVideo)
        _control(
          call.cameraOn ? Icons.videocam_rounded : Icons.videocam_off_rounded,
          t.callCamera,
          () => unawaited(call.toggleCamera()),
          selected: !call.cameraOn,
        ),
      if (call.active)
        _control(
          call.micMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
          t.callMicrophone,
          () => unawaited(call.toggleMute()),
          selected: call.micMuted,
        ),
      if (incoming)
        _control(
          call.video && call.cameraOn
              ? Icons.videocam_rounded
              : Icons.call_rounded,
          t.callAnswer,
          () => unawaited(call.answer()),
          tone: AppColors.brandPrimary,
        ),
      if (call.active)
        _control(
          Icons.call_end_rounded,
          incoming ? t.callDecline : t.callEnd,
          incoming ? () => call.decline() : () => call.hangUp(),
          tone: AppColors.danger,
        )
      else
        _control(Icons.close_rounded, t.callClose, call.dismiss),
    ];

    _overVideo = big != null;
    // What the person on the other end has to be told about, in pills over
    // the buttons. Their microphone is not here: nothing on the wire says it.
    final micNotice = call.active && call.micMuted;
    // Only when there is a picture to miss: ours is on, or theirs came and
    // went. Two cameras off in a call placed as video said nothing useful.
    final cameraNotice = talking &&
        remote == null &&
        (call.cameraOn || call.theirPictureSeen);
    // Said to the one whose picture stopped, because only that side knows
    // why: the other sees a camera gone quiet, as it would for any pause.
    final pictureNotice = talking && call.cameraOn && call.pictureHeld;
    final cornerSpeaker = flipFirst && call.canUseSpeaker;
    // Only during the conversation. Ringing, the answer button must not be one
    // stray tap from invisible; over, neither must Close — and leaving
    // [talking] brings the buttons back by itself. Never for a screen reader
    // either: buttons that have left the screen are buttons it cannot reach.
    _canHideControls =
        talking && !(MediaQuery.maybeAccessibleNavigationOf(context) ?? false);
    if (!_canHideControls) _controlsHidden = false;
    final statusKey = call.preparing ? 'preparing' : call.phase.name;
    final smallSize = smallPictureSize(_smallAspect);
    final smallBottom = smallPictureBottom(
      inset: MediaQuery.paddingOf(context).bottom,
      // The disc, the gap and one line of label — see [_ControlButton].
      rowHeight: 72 + MediaQuery.textScalerOf(context).scale(20),
      notices: (micNotice ? 1 : 0) + (cameraNotice ? 1 : 0),
      controlsHidden: _controlsHidden,
    );
    // From the first moment: `preparing` comes before any of the phases, and
    // a ring that started only after it would look like a late hiccup.
    final pulsing = call.preparing ||
        call.phase == CallPhase.dialing ||
        call.phase == CallPhase.ringing ||
        call.phase == CallPhase.incoming;
    final screen = Material(
      color: AppColors.bgDeep,
      child: Stack(
        children: [
          if (big != null) ...[
            Positioned.fill(
              child: _VideoSurface(
                stream: big,
                mirror: mirrorBig,
                onAspect: identical(big, remote) ? widget.onTheirAspect : null,
              ),
            ),
            // Only at the top, for the name on a white wall behind somebody.
            // There was a matching one under the buttons, and it read as a
            // backing plate ("просто сделай кнопки", 2026-11-09); their labels
            // carry their own shadow now.
            const Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: 150,
              child: _Shade(fromTop: true),
            ),
          ],
          SafeArea(
            child: LayoutBuilder(
              builder: (context, bounds) => SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: bounds.maxHeight),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 32),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        // Up and away with the buttons (Telegram's, in the
                        // screenshot of 2026-11-09): nothing left over the
                        // picture but the picture.
                        _ControlsDrawer(
                          hidden: _controlsHidden,
                          away: _ControlsDrawer.up,
                          child: SizedBox(
                          height: 48,
                          child: Row(
                            children: [
                              if (widget.onMinimize != null)
                                Semantics(
                                  button: true,
                                  label: t.callMinimize,
                                  excludeSemantics: true,
                                  child: IconButton(
                                    onPressed: widget.onMinimize,
                                    icon: Icon(
                                      Icons.keyboard_arrow_down_rounded,
                                      size: 30,
                                      color: _overVideo
                                          ? Colors.white
                                          : AppColors.textPrimary,
                                    ),
                                  ),
                                )
                              else
                                const SizedBox(width: 48),
                              Expanded(
                                child: big != null
                                    // The face takes the middle, so who and
                                    // how long move up here.
                                    ? Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          Text(
                                            call.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 17,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                          Text(
                                            status,
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 13,
                                              fontFeatures: [
                                                FontFeature.tabularFigures(),
                                              ],
                                            ),
                                          ),
                                        ],
                                      )
                                    : Text(
                                        call.video || call.cameraOn
                                            ? t.callVideo
                                            : t.callVoice,
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          color: AppColors.textPrimary,
                                          fontSize: 16,
                                        ),
                                      ),
                              ),
                              if (cornerSpeaker)
                                Semantics(
                                  button: true,
                                  label: call.hasHeadsetRoute
                                      ? routeName
                                      : t.callSpeaker,
                                  excludeSemantics: true,
                                  child: IconButton(
                                    onPressed: () => unawaited(_onSpeaker()),
                                    icon: Icon(
                                      routeIcon(route),
                                      size: 26,
                                      color: _overVideo
                                          ? Colors.white
                                          : AppColors.textPrimary,
                                    ),
                                  ),
                                )
                              else
                                const SizedBox(width: 48),
                            ],
                          ),
                        ),
                        ),
                        if (big == null)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: 36,
                            horizontal: 12,
                          ),
                          child: Column(children: [
                            // Their picture when they have shared one, the same
                            // face the chat list shows; initials otherwise.
                            _PulsingAvatar(
                              pulsing: pulsing,
                              size: 120,
                              child: PeerAvatar(
                                peerId: call.peerId ?? '',
                                label: call.name,
                                size: 120,
                              ),
                            ),
                            const SizedBox(height: 24),
                            Text(
                              call.name,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: AppColors.textPrimary,
                                fontSize: 28,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 12),
                            Semantics(
                              liveRegion: !talking,
                              // Keyed by the state, not the words: the clock
                              // changes its text every second and must not
                              // cross-fade with itself.
                              child: AnimatedSwitcher(
                                duration: AppMotion.duration(
                                  context,
                                  AppMotion.control,
                                ),
                                child: Text(
                                  status,
                                  key: ValueKey(statusKey),
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: AppColors.textPrimary,
                                    fontSize: 16,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ]),
                        ),
                        _ControlsDrawer(
                          hidden: _controlsHidden,
                          child: Column(
                            children: [
                              // No height of its own, the pills standing up
                              // out of it: this column shares the screen with
                              // the centred face by `spaceBetween`, so a pill
                              // that took room made the face jump every time
                              // the microphone was muted.
                              SizedBox(
                                height: 0,
                                width: double.infinity,
                                child: OverflowBox(
                                  alignment: Alignment.bottomCenter,
                                  minHeight: 0,
                                  maxHeight: double.infinity,
                                  child: Padding(
                                    padding: const EdgeInsets.only(bottom: 12),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        _NoticeSlot(
                                          visible: micNotice,
                                          icon: Icons.mic_off_rounded,
                                          text: t.callYourMicOff,
                                        ),
                                        _NoticeSlot(
                                          visible: cameraNotice,
                                          icon: Icons.videocam_off_rounded,
                                          text: t.callTheirCameraOff(call.name),
                                        ),
                                        _NoticeSlot(
                                          visible: pictureNotice,
                                          icon: Icons
                                              .signal_cellular_alt_1_bar_rounded,
                                          text: t.callPicturePaused,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              Row(
                                children: [
                                  for (final control in controls)
                                    Expanded(child: control),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          // The second picture, small, starting in the bottom corner over the
          // buttons — where Telegram keeps it (screenshots, 2026-11-09) — and
          // carried to any corner by a finger (2026-12-14). The bottom ones
          // follow the buttons down when they go, the top ones the header up.
          // A front camera is mirrored, the way a face is used to seeing
          // itself — on a phone by the frames themselves (see mirrorHere). A
          // tap swaps it with the big one.
          if (small != null)
            Positioned.fill(
              child: _FloatingPicture(
                margins: EdgeInsets.fromLTRB(
                  16,
                  MediaQuery.paddingOf(context).top +
                      (_controlsHidden ? 16 : 8 + 48 + 8),
                  16,
                  smallBottom,
                ),
                size: smallSize,
                duration:
                    _controlsHidden ? AppMotion.expand : AppMotion.entrance,
                onTap: () => setState(() => _swapped = !_swapped),
                child: _PictureFrame(
                  child: _VideoSurface(
                    stream: small,
                    mirror: mirrorSmall,
                    onAspect: (aspect) {
                      _noteSmallAspect(aspect);
                      if (identical(small, remote)) {
                        widget.onTheirAspect?.call(aspect);
                      }
                    },
                  ),
                ),
              ),
            ),
          if (_routesOpen)
            Positioned.fill(
              child: _RoutePicker(
                routes: call.audioRoutes,
                current: route,
                label: (r) => routeLabel(t, r),
                icon: routeIcon,
                title: t.callAudioOutput,
                onPick: (r) {
                  setState(() => _routesOpen = false);
                  unawaited(call.selectAudioRoute(r));
                },
                onClose: () => setState(() => _routesOpen = false),
              ),
            ),
        ],
      ),
    );
    return _tapTogglesControls(screen);
  }

  Widget _control(
    IconData icon,
    String label,
    VoidCallback action, {
    bool selected = false,
    Color? tone,
  }) =>
      _ControlButton(
        icon: icon,
        label: label,
        onPressed: action,
        selected: selected,
        tone: tone,
        overVideo: _overVideo,
      );
}

/// The buttons and the pills over them, which a tap on the screen sends down
/// off the bottom and a second tap brings back.
///
/// A translation, so the face in the middle does not move: this column keeps
/// its room in the layout the whole time. Opacity goes with it, because with
/// Reduce Motion on the fade is all that is left of the gesture.
class _ControlsDrawer extends StatelessWidget {
  const _ControlsDrawer({
    required this.hidden,
    required this.child,
    this.away = _down,
  });

  final bool hidden;
  final Widget child;

  /// Where it goes, in its own heights. The default is the buttons': past the
  /// bottom inset and the padding under the row, and far enough that two pills
  /// standing on it go too.
  final double away;

  static const double _down = 2.6;

  /// The header's: up past the status bar, a 48-point row going further in
  /// its own heights than the taller row of buttons does.
  static const double up = -3;

  @override
  Widget build(BuildContext context) {
    final curve = hidden ? Curves.easeInCubic : Curves.easeOutCubic;
    final duration = hidden ? AppMotion.expand : AppMotion.entrance;
    return IgnorePointer(
      ignoring: hidden,
      child: AnimatedSlide(
        offset: hidden && !AppMotion.reduced(context)
            ? Offset(0, away)
            : Offset.zero,
        duration: duration,
        curve: curve,
        child: AnimatedOpacity(
          opacity: hidden ? 0 : 1,
          duration: duration,
          curve: curve,
          child: child,
        ),
      ),
    );
  }
}

/// A soft ring breathing out from behind the face while the call rings.
///
/// Stops the moment nobody is waiting any more: a call is the hottest thing
/// this app does, so nothing here runs during the conversation, and the ticker
/// goes away with the screen when the call is folded into the island. Inside
/// a [RepaintBoundary] so a frame of it repaints the ring and not the screen.
/// It takes no room — the ring grows past the avatar's own box — so the name
/// under it stays where it is.
class _PulsingAvatar extends StatefulWidget {
  const _PulsingAvatar({
    required this.pulsing,
    required this.size,
    required this.child,
  });

  final bool pulsing;
  final double size;
  final Widget child;

  @override
  State<_PulsingAvatar> createState() => _PulsingAvatarState();
}

class _PulsingAvatarState extends State<_PulsingAvatar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );

  void _follow() {
    final run = widget.pulsing && !AppMotion.reduced(context);
    if (run && !_pulse.isAnimating) {
      unawaited(_pulse.repeat());
    } else if (!run && _pulse.isAnimating) {
      _pulse.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _follow();
  }

  @override
  void didUpdateWidget(_PulsingAvatar old) {
    super.didUpdateWidget(old);
    _follow();
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  Widget _disc(double alpha) => SizedBox.expand(
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: AppColors.textPrimary.withValues(alpha: alpha),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final grown = CurvedAnimation(parent: _pulse, curve: Curves.easeOutCubic);
    // With Reduce Motion the ring holds still rather than disappearing, the
    // way the online dot holds a lit frame: it still says "this is ringing".
    final Widget ring = AppMotion.reduced(context)
        ? Transform.scale(
            key: const ValueKey('still'),
            scale: 1.14,
            child: _disc(0.14),
          )
        : FadeTransition(
            key: const ValueKey('pulse'),
            opacity: Tween<double>(begin: 0.28, end: 0).animate(grown),
            child: ScaleTransition(
              scale: Tween<double>(begin: 1, end: 1.45).animate(grown),
              child: _disc(1),
            ),
          );
    return SizedBox.square(
      dimension: widget.size,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          Positioned.fill(
            child: RepaintBoundary(
              // Answering fades the ring out where it stands, instead of
              // cutting it off mid-breath.
              child: AnimatedSwitcher(
                duration: AppMotion.duration(context, AppMotion.control),
                child: widget.pulsing
                    ? ring
                    : const SizedBox.shrink(key: ValueKey('none')),
              ),
            ),
          ),
          widget.child,
        ],
      ),
    );
  }
}

/// One round button of the call and the word under it.
///
/// Dips while a finger is on it and eases between its lit and unlit colours,
/// so a mute that took is something you see happen.
class _ControlButton extends StatefulWidget {
  const _ControlButton({
    required this.icon,
    required this.label,
    required this.onPressed,
    required this.selected,
    required this.tone,
    required this.overVideo,
  });

  final IconData icon;
  final String label;
  final VoidCallback onPressed;
  final bool selected;
  final Color? tone;
  final bool overVideo;

  @override
  State<_ControlButton> createState() => _ControlButtonState();
}

class _ControlButtonState extends State<_ControlButton> {
  bool _down = false;

  void _press(bool down) {
    if (_down != down) setState(() => _down = down);
  }

  // No tooltip: a tooltip needs an Overlay, and there is none above this
  // screen (see [CallHost]). The label is drawn under the button, and the
  // Semantics wrapper gives a screen reader the same word the tooltip did.
  @override
  Widget build(BuildContext context) {
    final tone = widget.tone;
    // White when lit, a frosted white when not (asked for with screenshots,
    // 2026-11-03): the same over the dark field and over a picture.
    final background = tone ??
        (widget.selected ? Colors.white : Colors.white.withValues(alpha: 0.22));
    final foreground = tone != null
        ? Colors.white
        : widget.selected
            ? AppColors.bgDeep
            : Colors.white;
    final change = AppMotion.duration(context, AppMotion.control);
    return Column(
      children: [
        Semantics(
          button: true,
          label: widget.label,
          excludeSemantics: true,
          // A Listener and not the button's own callbacks: it sees the finger
          // land and lift without taking part in deciding whether it tapped.
          child: Listener(
            onPointerDown: (_) => _press(true),
            onPointerUp: (_) => _press(false),
            onPointerCancel: (_) => _press(false),
            child: AnimatedScale(
              scale: _down && !AppMotion.reduced(context) ? 0.9 : 1,
              duration: AppMotion.feedback,
              curve: AppMotion.curve,
              child: TweenAnimationBuilder<Color?>(
                tween: ColorTween(end: background),
                duration: change,
                builder: (_, fill, __) => TweenAnimationBuilder<Color?>(
                  tween: ColorTween(end: foreground),
                  duration: change,
                  builder: (_, ink, __) => IconButton.filledTonal(
                    onPressed: widget.onPressed,
                    isSelected: widget.selected,
                    style: IconButton.styleFrom(
                      minimumSize: const Size(64, 64),
                      backgroundColor: fill,
                      foregroundColor: ink,
                    ),
                    // Coloured here: a selected filled-tonal button repaints
                    // its icon in its own scheme colour, which is white on
                    // the white disc.
                    icon: AnimatedSwitcher(
                      duration: change,
                      child: Icon(
                        widget.icon,
                        key: ValueKey(widget.icon),
                        size: 28,
                        color: ink,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        // Shrunk to its cell rather than cut: five controls leave about 72
        // points each on a 360 phone, and "Lautsprecher" or "Altoparlante"
        // ended in an ellipsis that hid which button it was.
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            widget.label,
            maxLines: 1,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: widget.overVideo ? Colors.white : AppColors.textPrimary,
              shadows: widget.overVideo
                  ? const [Shadow(color: Color(0xB3000000), blurRadius: 6)]
                  : null,
            ),
          ),
        ),
      ],
    );
  }
}

/// One picture of a video call — theirs filling the screen, or ours in the
/// corner. Owns its renderer: made when the picture appears, let go when it
/// does, so a call with the camera off holds no texture at all.
class _VideoSurface extends StatefulWidget {
  const _VideoSurface({
    required this.stream,
    this.mirror = false,
    this.onAspect,
  });

  final MediaStream stream;
  final bool mirror;

  /// Told the picture's width over height when it starts and whenever it
  /// turns or changes size — not per frame.
  final ValueChanged<double>? onAspect;

  @override
  State<_VideoSurface> createState() => _VideoSurfaceState();
}

class _VideoSurfaceState extends State<_VideoSurface> {
  final _renderer = RTCVideoRenderer();
  bool _ready = false;
  bool _gone = false;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    await _renderer.initialize();
    // Gone while the texture was being made: nobody else will free it.
    if (_gone) {
      await _renderer.dispose();
      return;
    }
    _renderer.addListener(_reportAspect);
    _renderer.srcObject = widget.stream;
    setState(() => _ready = true);
  }

  void _reportAspect() {
    final video = _renderer.value;
    if (video.width > 0 && video.height > 0) {
      widget.onAspect?.call(video.aspectRatio);
    }
  }

  @override
  void didUpdateWidget(_VideoSurface old) {
    super.didUpdateWidget(old);
    if (_ready && old.stream != widget.stream) {
      _renderer.srcObject = widget.stream;
    }
  }

  @override
  void dispose() {
    _gone = true;
    if (_ready) {
      _renderer.removeListener(_reportAspect);
      unawaited(_renderer.dispose());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _ready
      ? RTCVideoView(
          _renderer,
          mirror: widget.mirror,
          objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
        )
      : const SizedBox.expand();
}

/// One thing the other side should know — "your microphone is off" — in a
/// small pill centred over the buttons. It rises from below as it appears and
/// sinks back down as it goes ("appear from the bottom and leave downwards",
/// asked for 2026-11-03), taking its row with it so the pills above close the
/// gap.
class _NoticeSlot extends StatelessWidget {
  const _NoticeSlot({
    required this.visible,
    required this.icon,
    required this.text,
  });

  final bool visible;
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
        duration: AppMotion.duration(context, AppMotion.entrance),
        reverseDuration: AppMotion.duration(context, AppMotion.control),
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeInCubic,
        transitionBuilder: (child, animation) => SizeTransition(
          sizeFactor: animation,
          axisAlignment: 1,
          child: FadeTransition(
            opacity: animation,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, 0.8),
                end: Offset.zero,
              ).animate(animation),
              child: child,
            ),
          ),
        ),
        child: visible
            ? Padding(
                key: const ValueKey(true),
                padding: const EdgeInsets.only(top: 6),
                // Centred over the buttons. SizeTransition aligns its child
                // to the start edge (AlignmentDirectional(-1, …)), which put
                // the pill hard left (screenshot, 2026-12-11).
                child: Center(child: _Notice(icon: icon, text: text)),
              )
            : const SizedBox(key: ValueKey(false), width: double.infinity),
      );
}

class _Notice extends StatelessWidget {
  const _Notice({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Container(
        // Low on purpose ("not so tall", 2026-11-09): two of these stack, and
        // at 15-point text with 8 above and below they were a wall over the
        // buttons.
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          // A frosted white, like the unlit buttons under it: a dark pill
          // vanished into the call's dark field.
          color: Colors.white.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: Colors.white),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ),
          ],
        ),
      );
}

/// A short fade to black at the top of the picture.
class _Shade extends StatelessWidget {
  const _Shade({required this.fromTop});

  final bool fromTop;

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: fromTop ? Alignment.topCenter : Alignment.bottomCenter,
              end: fromTop ? Alignment.bottomCenter : Alignment.topCenter,
              colors: [
                Colors.black.withValues(alpha: 0.55),
                Colors.black.withValues(alpha: 0),
              ],
            ),
          ),
        ),
      );
}

/// Where the call's sound goes: the phone, the loudspeaker, a wired headset,
/// each Bluetooth one by its own name.
///
/// Drawn inside the call screen rather than as a bottom sheet, because there is
/// no Navigator above it to push one onto (see [CallHost]).
class _RoutePicker extends StatelessWidget {
  const _RoutePicker({
    required this.routes,
    required this.current,
    required this.label,
    required this.icon,
    required this.title,
    required this.onPick,
    required this.onClose,
  });

  final List<CallAudioRoute> routes;
  final CallAudioRouteKind current;
  final String Function(CallAudioRoute) label;
  final IconData Function(CallAudioRouteKind) icon;
  final String title;
  final ValueChanged<CallAudioRoute> onPick;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onClose,
      child: ColoredBox(
        color: Colors.black.withValues(alpha: 0.45),
        child: SafeArea(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: GestureDetector(
              onTap: () {},
              child: Container(
                margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                padding: const EdgeInsets.fromLTRB(8, 16, 8, 8),
                decoration: BoxDecoration(
                  color: AppColors.bgDeep,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: AppColors.glass(0.14)),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                      child: Text(
                        title,
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    for (final route in routes)
                      Material(
                        type: MaterialType.transparency,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(16),
                          onTap: () => onPick(route),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 14,
                            ),
                            child: Row(
                              children: [
                                Icon(icon(route.kind),
                                    color: AppColors.textPrimary),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Text(
                                    label(route),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: AppColors.textPrimary,
                                      fontSize: 15,
                                    ),
                                  ),
                                ),
                                if (route.kind == current)
                                  Icon(Icons.check_rounded,
                                      color: AppColors.brandPrimary),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
