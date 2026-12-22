import AVFoundation
import AVKit
import Flutter
import UIKit
import WebRTC
import flutter_webrtc

/// Their picture in the iPhone's own picture-in-picture window, when the app
/// is left during a video call — "the way Telegram does it" (2026-12-14).
///
/// iOS does not shrink the app into the window, as Android does: the window
/// shows a view of its own, and Flutter draws nothing while the app is in the
/// background. So the frames go there from WebRTC directly. Their video track
/// is found in flutter_webrtc by the id Dart sends, and while the window is up
/// a renderer on it turns each decoded frame into a sample buffer for an
/// `AVSampleBufferDisplayLayer` inside an
/// `AVPictureInPictureVideoCallViewController` — Apple's content source for
/// exactly this, iOS 15 and later. The renderer is on the track only while
/// the window is up: in the app, Flutter's own renderer draws the picture, and
/// a second copy of every frame would be work for nobody.
///
/// The window opens on its own as the app goes to the background
/// (`canStartPictureInPictureAutomaticallyFromInline`), but only while Dart
/// says their picture is arriving: a voice call never opens one. It closes
/// when the app is opened again, from the window or from anywhere, and when
/// the call ends. Its closing brings the call screen back (Dart, `CallHost`).
///
/// The source the window grows out of is a clear view over the whole app that
/// takes no touches: the system wants a visible view in the window to start
/// from, and the whole screen is where the call's picture is.
///
/// Our own picture sits small in the window's corner while our camera is on
/// ("like in Telegram", 2026-12-22). The camera goes on capturing behind the
/// window on iOS 18 and later, where an app with the `voip` background mode may
/// (`multitaskingCameraAccess`, set in the vendored flutter_webrtc). Before
/// that the system stops it as the app leaves, and the corner goes empty.
///
/// The window has no buttons for the microphone or the camera, as Android's
/// has: the system draws its own two, close and back to the app, there is no
/// way to add one, and no touch reaches the views in here.
///
/// Dart to here, on `cubechat/call_pip`: `update` with `live`, `track`, `ours`
/// and `aspect`. Here to Dart: `open` with whether the window is up.
final class CubechatCallPictureInPicture: NSObject {
  static let shared = CubechatCallPictureInPicture()
  static let channelName = "cubechat/call_pip"

  private var channel: FlutterMethodChannel?

  /// A call is going on.
  private var live = false

  /// Their picture's track, while it is arriving.
  private var trackId: String?

  /// Our camera's track, while it is on.
  private var ourTrackId: String?

  /// Width over height of their picture, upright.
  private var aspect: CGFloat = 9.0 / 16.0

  private var controller: AVPictureInPictureController?
  private var source: UIView?
  private var content: UIViewController?
  private let window = CallWindowView()
  private var picture: CallPictureView { window.theirs }
  private lazy var feed = CallFrameFeed(view: window.theirs) { [weak self] aspect in
    self?.setAspect(aspect)
  }
  private lazy var ourFeed = CallFrameFeed(view: window.ours) { [weak self] aspect in
    self?.window.ourAspect = aspect
  }

  /// The track the feed is on now.
  private var fed: RTCVideoTrack?
  private var ourFed: RTCVideoTrack?

  /// Between the window starting to open and being open. The controller does
  /// not count it as active yet, and a stop asked for now is lost: whoever
  /// comes back to the app, or ends the call, in that moment left a window
  /// over it. So what is asked meanwhile waits for `didStart`.
  private var starting = false

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self, call.method == "update" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let args = call.arguments as? [String: Any]
      self.update(
        live: args?["live"] as? Bool ?? false,
        trackId: args?["track"] as? String,
        ourTrackId: args?["ours"] as? String,
        aspect: (args?["aspect"] as? NSNumber)?.doubleValue
      )
      result(self.controller != nil)
    }
    self.channel = channel
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(didBecomeActive),
      name: UIApplication.didBecomeActiveNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(cameraInterrupted),
      name: .AVCaptureSessionWasInterrupted,
      object: nil
    )
  }

  /// The system took the camera away: another app's, or this one gone to the
  /// background before iOS 18. The corner would hold the last frame, as if we
  /// were still being seen; it empties instead, and fills with the next frame.
  /// Posted on the capture session's own queue.
  @objc private func cameraInterrupted() {
    DispatchQueue.main.async { [weak self] in self?.window.ours.clear() }
  }

  private func update(live: Bool, trackId: String?, ourTrackId: String?, aspect: Double?) {
    self.live = live
    self.trackId = live ? trackId : nil
    self.ourTrackId = live ? ourTrackId : nil
    if let aspect, aspect.isFinite, aspect > 0, fed == nil {
      setAspect(CGFloat(aspect))
    }
    guard live else {
      if let controller, controller.isPictureInPictureActive {
        // Torn down once it has gone; see didStop.
        controller.stopPictureInPicture()
      } else if !starting {
        tearDown()
      }
      return
    }
    // Made the first time their picture arrives, not for a voice call.
    if trackId != nil { makeController() }
    controller?.canStartPictureInPictureAutomaticallyFromInline = self.trackId != nil
    if starting || controller?.isPictureInPictureActive == true {
      feedTrack()
      feedOurs()
    }
  }

  private func makeController() {
    guard controller == nil,
          AVPictureInPictureController.isPictureInPictureSupported(),
          let host = Self.keyWindow()?.rootViewController?.view
    else { return }
    let source = UIView(frame: host.bounds)
    source.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    source.backgroundColor = .clear
    source.isUserInteractionEnabled = false
    source.isAccessibilityElement = false
    host.addSubview(source)

    let content = AVPictureInPictureVideoCallViewController()
    content.view.backgroundColor = .black
    window.frame = content.view.bounds
    window.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    content.view.addSubview(window)
    content.preferredContentSize = Self.size(for: aspect)

    let controller = AVPictureInPictureController(
      contentSource: .init(activeVideoCallSourceView: source, contentViewController: content)
    )
    controller.delegate = self
    self.source = source
    self.content = content
    self.controller = controller
  }

  private func tearDown() {
    starting = false
    empty()
    controller?.delegate = nil
    controller = nil
    content = nil
    source?.removeFromSuperview()
    source = nil
  }

  /// Back in the app, from anywhere: the call screen is there, and a window
  /// over it would show the same picture twice.
  @objc private func didBecomeActive() {
    if let controller, controller.isPictureInPictureActive {
      controller.stopPictureInPicture()
    }
  }

  private func feedTrack() {
    guard let trackId else {
      // Their camera went off. The layer keeps the last frame it was given, so
      // the window froze on it for the rest of the call, as if the video hung.
      unfeed()
      picture.showNoPicture()
      return
    }
    if fed?.trackId == trackId { return }
    unfeed()
    guard let track = FlutterWebRTCPlugin.sharedSingleton()?.remoteTrack(forId: trackId)
      as? RTCVideoTrack
    else {
      NSLog("cubechat: picture-in-picture found no track %@", trackId)
      return
    }
    picture.accepting = true
    track.add(feed)
    fed = track
  }

  private func feedOurs() {
    guard let ourTrackId else {
      unfeedOurs()
      return
    }
    if ourFed?.trackId == ourTrackId { return }
    unfeedOurs()
    guard let track = (FlutterWebRTCPlugin.sharedSingleton()?.localTracks?[ourTrackId]
      as? LocalVideoTrack)?.videoTrack
    else {
      NSLog("cubechat: picture-in-picture found no camera track %@", ourTrackId)
      return
    }
    window.ours.accepting = true
    track.add(ourFeed)
    ourFed = track
  }

  private func unfeedOurs() {
    ourFed?.remove(ourFeed)
    ourFed = nil
    window.ours.accepting = false
    window.ours.clear()
  }

  private func empty() {
    unfeed()
    unfeedOurs()
    picture.clear()
  }

  private func unfeed() {
    fed?.remove(feed)
    fed = nil
    picture.accepting = false
  }

  private func setAspect(_ aspect: CGFloat) {
    guard abs(aspect - self.aspect) > 0.01 else { return }
    self.aspect = aspect
    content?.preferredContentSize = Self.size(for: aspect)
  }

  /// Only the shape counts; the system picks the window's size.
  private static func size(for aspect: CGFloat) -> CGSize {
    CGSize(width: 1000 * aspect, height: 1000)
  }

  private func report(_ open: Bool) {
    channel?.invokeMethod("open", arguments: open)
  }

  private static func keyWindow() -> UIWindow? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
    return windows.first { $0.isKeyWindow } ?? windows.first
  }
}

extension CubechatCallPictureInPicture: AVPictureInPictureControllerDelegate {
  func pictureInPictureControllerWillStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    starting = true
    feedTrack()
    feedOurs()
    report(true)
  }

  func pictureInPictureControllerDidStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    starting = false
    // The call ended, or the app was opened again, while it was opening.
    if !live || UIApplication.shared.applicationState == .active {
      pictureInPictureController.stopPictureInPicture()
    }
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    NSLog("cubechat: picture-in-picture failed to start: %@", error.localizedDescription)
    starting = false
    empty()
    report(false)
    if !live { tearDown() }
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    starting = false
    empty()
    report(false)
    if !live { tearDown() }
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
      @escaping (Bool) -> Void
  ) {
    // The app is already coming forward; the call screen comes back when Dart
    // hears the window has gone.
    completionHandler(true)
  }
}

/// What the window shows: their picture edge to edge, and ours small in the
/// bottom corner while there is one.
final class CallWindowView: UIView {
  let theirs = CallPictureView()
  let ours = CallPictureView(hidesWhenEmpty: true)

  /// Width over height of our picture, upright.
  var ourAspect: CGFloat = 9.0 / 16.0 {
    didSet { setNeedsLayout() }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    addSubview(theirs)
    addSubview(ours)
  }

  required init?(coder: NSCoder) {
    fatalError("not from a storyboard")
  }

  /// The person can pull the window to any size, so ours is a share of it:
  /// never more than a third either way, as `windowSelfSize` in
  /// call_screen.dart has it for Android.
  override func layoutSubviews() {
    super.layoutSubviews()
    theirs.frame = bounds
    let width = min(bounds.width / 3, bounds.height / 3 * ourAspect)
    let height = width / ourAspect
    let gap = min(bounds.width, bounds.height) * 0.05
    ours.frame = CGRect(
      x: bounds.maxX - gap - width,
      y: bounds.maxY - gap - height,
      width: width,
      height: height
    )
    ours.layer.cornerRadius = width * 0.15
  }
}

/// A view whose layer is the sample-buffer layer the window shows, turned to
/// the way the sending phone was held.
final class CallPictureView: UIView {
  private let video = CallSampleView()
  private var rotation: RTCVideoRotation = ._0

  /// Off while no track feeds it: a frame already on its way to the main
  /// thread would otherwise land after [clear] and stay there.
  var accepting = false

  /// What the window shows while their camera is off.
  private let noPicture: UIImageView = {
    let image = UIImageView(image: UIImage(systemName: "video.slash.fill"))
    image.tintColor = UIColor.white.withAlphaComponent(0.6)
    image.contentMode = .scaleAspectFit
    image.isHidden = true
    return image
  }()

  /// Not there at all until a frame arrives, rather than a black square.
  private let hidesWhenEmpty: Bool

  init(hidesWhenEmpty: Bool = false) {
    self.hidesWhenEmpty = hidesWhenEmpty
    super.init(frame: .zero)
    isHidden = hidesWhenEmpty
    backgroundColor = .black
    clipsToBounds = true
    video.displayLayer.videoGravity = .resizeAspectFill
    addSubview(video)
    addSubview(noPicture)
  }

  required init?(coder: NSCoder) {
    fatalError("not from a storyboard")
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let sideways = rotation == ._90 || rotation == ._270
    video.transform = .identity
    video.bounds = CGRect(
      origin: .zero,
      size: sideways ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
    )
    video.center = CGPoint(x: bounds.midX, y: bounds.midY)
    video.transform = CGAffineTransform(rotationAngle: CGFloat(rotation.rawValue) * .pi / 180)
    let side = min(bounds.width, bounds.height) * 0.3
    noPicture.bounds = CGRect(x: 0, y: 0, width: side, height: side)
    noPicture.center = video.center
  }

  func showNoPicture() {
    clear()
    noPicture.isHidden = false
  }

  /// On the main thread.
  func show(_ sample: CMSampleBuffer, rotation: RTCVideoRotation) {
    guard accepting else { return }
    isHidden = false
    noPicture.isHidden = true
    if rotation != self.rotation {
      self.rotation = rotation
      setNeedsLayout()
    }
    let layer = video.displayLayer
    if #available(iOS 17.0, *) {
      if layer.sampleBufferRenderer.status == .failed { layer.sampleBufferRenderer.flush() }
      layer.sampleBufferRenderer.enqueue(sample)
    } else {
      if layer.status == .failed { layer.flush() }
      layer.enqueue(sample)
    }
  }

  func clear() {
    isHidden = hidesWhenEmpty
    noPicture.isHidden = true
    if #available(iOS 17.0, *) {
      video.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
    } else {
      video.displayLayer.flushAndRemoveImage()
    }
  }
}

private final class CallSampleView: UIView {
  override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

  var displayLayer: AVSampleBufferDisplayLayer {
    // swiftlint:disable:next force_cast
    layer as! AVSampleBufferDisplayLayer
  }
}

/// Their decoded frames, as sample buffers for the window. Runs on WebRTC's
/// render thread; only the hand-over to the layer goes to the main thread.
///
/// A frame decoded in hardware (H.264, which both ends prefer — see
/// `preferHardwarePicture` in call_media.dart) already is a pixel buffer and is passed on
/// as it is. A software-decoded one (VP8, from a phone without H.264) is
/// I420 planes, copied into an NV12 pixel buffer from a pool.
final class CallFrameFeed: NSObject, RTCVideoRenderer {
  private weak var view: CallPictureView?
  private let onAspect: (CGFloat) -> Void
  private var pool: CVPixelBufferPool?
  private var poolSize = CGSize.zero
  private var lastAspect: CGFloat = 0

  init(view: CallPictureView, onAspect: @escaping (CGFloat) -> Void) {
    self.view = view
    self.onAspect = onAspect
  }

  func setSize(_ size: CGSize) {}

  func renderFrame(_ frame: RTCVideoFrame?) {
    guard let frame, frame.width > 0, frame.height > 0 else { return }
    let pixels: CVPixelBuffer?
    if let buffer = frame.buffer as? RTCCVPixelBuffer {
      pixels = buffer.pixelBuffer
    } else {
      pixels = nv12(from: frame.buffer.toI420())
    }
    guard let pixels, let sample = Self.sample(of: pixels) else { return }
    let sideways = frame.rotation == ._90 || frame.rotation == ._270
    let aspect = sideways
      ? CGFloat(frame.height) / CGFloat(frame.width)
      : CGFloat(frame.width) / CGFloat(frame.height)
    let rotation = frame.rotation
    let reportAspect = abs(aspect - lastAspect) > 0.01
    lastAspect = aspect
    DispatchQueue.main.async { [weak self] in
      self?.view?.show(sample, rotation: rotation)
      if reportAspect { self?.onAspect(aspect) }
    }
  }

  private func nv12(from i420: RTCI420BufferProtocol) -> CVPixelBuffer? {
    let width = Int(i420.width)
    let height = Int(i420.height)
    if pool == nil || poolSize != CGSize(width: width, height: height) {
      let attributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String:
          kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      ]
      var made: CVPixelBufferPool?
      CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &made)
      pool = made
      poolSize = CGSize(width: width, height: height)
    }
    guard let pool else { return nil }
    var out: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess,
          let out
    else { return nil }
    CVPixelBufferLockBaseAddress(out, [])
    defer { CVPixelBufferUnlockBaseAddress(out, []) }
    guard let y = CVPixelBufferGetBaseAddressOfPlane(out, 0),
          let uv = CVPixelBufferGetBaseAddressOfPlane(out, 1)
    else { return nil }
    RTCYUVHelper.i420(
      toNV12: i420.dataY,
      srcStrideY: i420.strideY,
      srcU: i420.dataU,
      srcStrideU: i420.strideU,
      srcV: i420.dataV,
      srcStrideV: i420.strideV,
      dstY: y.assumingMemoryBound(to: UInt8.self),
      dstStrideY: Int32(CVPixelBufferGetBytesPerRowOfPlane(out, 0)),
      dstUV: uv.assumingMemoryBound(to: UInt8.self),
      dstStrideUV: Int32(CVPixelBufferGetBytesPerRowOfPlane(out, 1)),
      width: i420.width,
      height: i420.height
    )
    return out
  }

  /// Shown as soon as it arrives: a call has no timeline to wait for.
  private static func sample(of pixels: CVPixelBuffer) -> CMSampleBuffer? {
    var format: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: kCFAllocatorDefault,
      imageBuffer: pixels,
      formatDescriptionOut: &format
    ) == noErr, let format else { return nil }
    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
      decodeTimeStamp: .invalid
    )
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreateReadyWithImageBuffer(
      allocator: kCFAllocatorDefault,
      imageBuffer: pixels,
      formatDescription: format,
      sampleTiming: &timing,
      sampleBufferOut: &sample
    ) == noErr, let sample else { return nil }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
       CFArrayGetCount(attachments) > 0
    {
      let first = unsafeBitCast(
        CFArrayGetValueAtIndex(attachments, 0),
        to: CFMutableDictionary.self
      )
      CFDictionarySetValue(
        first,
        Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
      )
    }
    return sample
  }
}
