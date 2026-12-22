# CubeChat patches to flutter_webrtc 0.12.12+hotfix.1

## No private `RPSystemBroadcastPickerView buttonPressed:` (2026-09-24)

App Review rejected build 1080 under guideline 2.5.1 for referencing
`RPSystemBroadcastPickerView.buttonPressed:`. Upstream's
`FlutterRTCDesktopCapturer.m` opened the iOS screen-broadcast picker by
performing that private selector. cubechat has voice calls only — no screen
sharing — so nothing ever asks for the picker; the block now only logs.
Patched in both `ios/Classes/` (what the podspec builds) and
`common/darwin/Classes/` (upstream's shared source).

Why not upgrade instead: 1.x no longer has the call, but a major version of the
WebRTC plugin under working calls is a far larger change than two deleted
lines, and calls can only be verified on two live phones.

## Trimmed to Android and iOS

The pub package carries a 97 MB prebuilt libwebrtc for Windows/Linux
(`third_party/`) plus macOS, elinux and example trees. The app ships on Android
and iOS only, so those trees are removed and `pubspec.yaml` declares only
`android` and `ios`. On a desktop build `flutter_webrtc` is simply absent —
calls there would throw MissingPluginException, and there are no calls there.

## Windows back (2026-10-12)

Calls on a Windows computer (docs/superpowers/specs/2026-10-12-desktop-calls-design.md).
Copied unchanged from the pub cache's `flutter_webrtc-0.12.12+hotfix.1`:

- `windows/` — the plugin's own CMake and C++ (9 KB);
- `third_party/uuidxx`, `third_party/svpng` — sources the plugin compiles;
- `third_party/libwebrtc/include` — headers;
- `third_party/libwebrtc/lib/win64` — `libwebrtc.dll` (18 MB) and its import
  library.

`pubspec.yaml` declares `windows` again. Linux, elinux and macOS stay out, with
the other ~79 MB of prebuilt libraries: only Windows has calls among the
desktops (`PlatformCapabilities.windows`). The DLL is committed, like
`windows/opus/libopus_x64.dll`, so a build needs no pub cache and CI fetches
nothing. `common/cpp` was already here and is identical to upstream's.

## macOS back (2026-11-01)

Calls on a Mac. `macos/` copied from the published
`flutter_webrtc-0.12.12+hotfix.1` archive (pub.dev sha256
`b832dc76…f62e08b`, checked against the API): the podspec and `Classes/`,
360 KB. WebRTC itself is the `WebRTC-SDK` pod at `125.6422.06`, the same
version iOS uses, fetched by CocoaPods — nothing prebuilt is committed.
`macos/Classes/FlutterRTCDesktopCapturer.m` is the patched iOS file: upstream
ships the two identical, and the private `buttonPressed:` call is in both.
`pubspec.yaml` declares `macos` again.

## No waiting for the camera on the main thread (2026-11-09)

Android's `GetUserMediaImpl.getUserVideo` called
`cameraEventsHandler.waitForCameraOpen()`, a `Thread.sleep(1)` loop until the
first camera frame, on the main thread that Flutter's UI also runs on. Every
camera start froze the app for 328-569 ms (`[STALL]`, three calls of three).
The call is gone. Its result was never used, and a camera that fails still
reports through the handler it already has.

## A call's picture holds still when the phone tilts (2026-11-16)

iOS only, in `ios/Classes/` and the identical `common/darwin/Classes/`; the
Mac copy is untouched (no tilt, no stabilization there).

- **Portrait, always.** `RTCCameraVideoCapturer` (inside the `WebRTC-SDK`
  binary, not patchable here) stamps each frame's rotation from
  `UIDevice.orientation` — the phone's physical tilt — while the app's
  interface is locked to portrait (`main.dart`). Leaning back past 45° turned
  the picture a quarter turn on both screens and back. The round-message
  camera had the same bug and the same fix: use the locked orientation, not
  the live one (`camera_android_camerax/CUBECHAT_PATCH.md`).
  `VideoProcessingAdapter.holdsPortrait`, set for camera capture in
  `getUserVideo`, re-stamps every frame `RTCVideoRotation_90` — metadata, no
  pixel copy. Someone who deliberately holds the phone sideways now sends a
  sideways face, as their own portrait-locked screen already shows them.
  Android needs nothing: `Camera2Session` takes the rotation from the display,
  which the lock keeps at 0.
- **Stabilization.** The capturer never sets a mode, so an iPhone sent every
  tremor. `stabilizeCapture:` (`CameraUtils.m`) asks each video connection
  for `AVCaptureVideoStabilizationModeStandard` where the format supports it,
  after the first start and after every flip (a new input, a new
  connection). Standard rather than cinematic, which buffers more frames.
  Android's `Camera2Session.chooseStabilizationMode` already turns on OIS, or
  EIS without it — checked by disassembling the 125.6422.03 AAR.

Not measured on a phone yet: the latency standard stabilization adds, and
whether the front lens of a given iPhone offers it at 720p (the log says
`cubechat: video stabilization …` either way).

## The selfie leaves as the sender sees it (2026-12-11)

Android, and iOS in `ios/Classes/` plus the identical `common/darwin/Classes/`
(inside `TARGET_OS_IPHONE`; the Mac and Windows are untouched and the call
screen still mirrors a computer's preview itself).

The preview was mirrored in Flutter (`RTCVideoView.mirror`) while the frames
left as the true view, so the other side saw a face the sender never sees —
asked to be the same picture on both ends. And the Flutter flag turned over
when `switchCamera` *finished*, while the renderer still held the old lens's
last frame: on every flip back to the front, the rear picture showed mirrored
for about a second (screen recording, 2026-12-11). Now the front lens's frames
are mirrored at the source and both the preview and the encoder take them as
they are, so the mirror changes with the very frame the lens does.

- **Android** — `LocalVideoTrack.mirrorFrontLens`, given the track's
  `CameraEventsHandler`, which learns the lens in `onCameraOpening`. That runs
  on the camera thread, the frames' thread, after the old session stopped and
  before the new one's first frame (checked in the 125.6422.03 AAR's
  `CameraCapturer`), so the answer is exact per frame. The mirror is a texture
  matrix (`TextureBufferImpl.applyTransformMatrix`, which retains; released
  after the sink), no pixel copy; across the buffer's height at rotation
  90/270, its width at 0/180.
- **iOS** — `VideoProcessingAdapter.mirrorsFront`, set beside `holdsPortrait`.
  The lens is read from the capture session's input for each frame; the
  pixels are a row-reversed copy of the NV12 planes into a pooled buffer (the
  frame is shown at `_90`, so the screen's horizontal is the buffer's
  vertical). A memcpy of ~1.4 MB per 720p frame; not measured on a phone.

Old builds on the other end simply receive the mirrored picture.

## The camera goes on behind the call's small window (2026-12-22)

iOS only, `FlutterRTCMediaStream.m` in `ios/Classes/` and the identical
`common/darwin/Classes/`. Leaving the app during a video call opens the phone's
picture-in-picture window (`ios/Runner/CubechatCallPictureInPicture.swift`), and
iOS stopped the camera at that moment: the other side lost our picture. The
capture session now sets `multitaskingCameraAccessEnabled` before it starts,
where `isMultitaskingCameraAccessSupported` says yes. Apple's header: on iOS 18
and later that is every app with the `voip` background mode, which we have, and
it needs no entitlement; on iOS 16 and 17, only some iPads. Elsewhere the camera
stops as before. Not tried on a phone yet; the log says
`cubechat: camera while multitasking …` either way.

## Upgrading

Take the new version from the pub cache, reapply all eight changes (including
the Windows and macOS trees above, from the new version), and check:

```bash
grep -rn "NSSelectorFromString(@\"buttonPressed" third_party/flutter_webrtc
```

must print nothing.
