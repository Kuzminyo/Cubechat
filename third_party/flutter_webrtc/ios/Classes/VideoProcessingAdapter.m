#import "VideoProcessingAdapter.h"
#import <os/lock.h>

@implementation VideoProcessingAdapter {
  RTCVideoSource* _videoSource;
  CGSize _frameSize;
  NSArray<id<ExternalVideoProcessingDelegate>>* _processors;
  os_unfair_lock _lock;
  // CubeChat: where mirrored front frames are drawn. Touched only from the
  // capturer's frame queue, one frame at a time.
  CVPixelBufferPoolRef _mirrorPool;
  size_t _mirrorWidth;
  size_t _mirrorHeight;
  OSType _mirrorFormat;
}

- (instancetype)initWithRTCVideoSource:(RTCVideoSource*)source {
  self = [super init];
  if (self) {
    _lock = OS_UNFAIR_LOCK_INIT;
    _videoSource = source;
    _processors = [NSArray<id<ExternalVideoProcessingDelegate>> new];
  }
  return self;
}

- (RTCVideoSource* _Nonnull) source {
    return _videoSource;
}

- (void)addProcessing:(id<ExternalVideoProcessingDelegate>)processor {
  os_unfair_lock_lock(&_lock);
  _processors = [_processors arrayByAddingObject:processor];
  os_unfair_lock_unlock(&_lock);
}

- (void)removeProcessing:(id<ExternalVideoProcessingDelegate>)processor {
  os_unfair_lock_lock(&_lock);
  _processors = [_processors
      filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id evaluatedObject,
                                                                        NSDictionary* bindings) {
        return evaluatedObject != processor;
      }]];
  os_unfair_lock_unlock(&_lock);
}

- (void)setSize:(CGSize)size {
  _frameSize = size;
}

- (void)dealloc {
  if (_mirrorPool != NULL) CVPixelBufferPoolRelease(_mirrorPool);
}

#if TARGET_OS_IPHONE
/// CubeChat: which lens this frame came from, asked of the session itself
/// for every frame rather than kept from the Dart side's idea of it. The
/// call screen used to mirror the preview by a flag that turned over when
/// the flip *finished*, while the renderer still held the old lens's last
/// frame: the rear picture showed mirrored for about a second on each flip
/// back (screen recording, 2026-12-11). Here the answer and the pixels go
/// together, so at worst a single frame in flight across the swap is wrong.
static BOOL CubechatFrontLens(RTC_OBJC_TYPE(RTCVideoCapturer) * capturer) {
  if (![capturer isKindOfClass:[RTC_OBJC_TYPE(RTCCameraVideoCapturer) class]]) return NO;
  AVCaptureSession* session = ((RTC_OBJC_TYPE(RTCCameraVideoCapturer)*)capturer).captureSession;
  for (AVCaptureInput* input in session.inputs) {
    if (![input isKindOfClass:[AVCaptureDeviceInput class]]) continue;
    AVCaptureDevice* device = ((AVCaptureDeviceInput*)input).device;
    if ([device hasMediaType:AVMediaTypeVideo]) {
      return device.position == AVCaptureDevicePositionFront;
    }
  }
  return NO;
}

/// CubeChat: a copy of [source] mirrored left to right *as shown*, or NULL
/// when its format is not the bi-planar 4:2:0 the capturer delivers. The
/// frame is shown turned a quarter (RTCVideoRotation_90, see holdsPortrait),
/// so the screen's horizontal is the buffer's vertical: the mirror is the
/// rows in reverse order, plane by plane — a straight copy, no per-pixel
/// work, and the chroma pairs stay intact because a row is moved whole.
- (CVPixelBufferRef)cubechatMirroredCopy:(CVPixelBufferRef)source CF_RETURNS_RETAINED {
  const OSType format = CVPixelBufferGetPixelFormatType(source);
  if (format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange &&
      format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
    return NULL;
  }
  const size_t width = CVPixelBufferGetWidth(source);
  const size_t height = CVPixelBufferGetHeight(source);
  if (_mirrorPool == NULL || width != _mirrorWidth || height != _mirrorHeight ||
      format != _mirrorFormat) {
    if (_mirrorPool != NULL) {
      CVPixelBufferPoolRelease(_mirrorPool);
      _mirrorPool = NULL;
    }
    NSDictionary* attributes = @{
      (id)kCVPixelBufferPixelFormatTypeKey : @(format),
      (id)kCVPixelBufferWidthKey : @(width),
      (id)kCVPixelBufferHeightKey : @(height),
      (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes,
                                &_mirrorPool) != kCVReturnSuccess) {
      _mirrorPool = NULL;
      return NULL;
    }
    _mirrorWidth = width;
    _mirrorHeight = height;
    _mirrorFormat = format;
  }
  CVPixelBufferRef target = NULL;
  if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _mirrorPool, &target) !=
      kCVReturnSuccess) {
    return NULL;
  }
  CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
  CVPixelBufferLockBaseAddress(target, 0);
  const size_t planes = CVPixelBufferGetPlaneCount(source);
  for (size_t plane = 0; plane < planes; plane++) {
    const uint8_t* from = CVPixelBufferGetBaseAddressOfPlane(source, plane);
    uint8_t* to = CVPixelBufferGetBaseAddressOfPlane(target, plane);
    const size_t rows = CVPixelBufferGetHeightOfPlane(source, plane);
    const size_t fromStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane);
    const size_t toStride = CVPixelBufferGetBytesPerRowOfPlane(target, plane);
    const size_t rowBytes = MIN(fromStride, toStride);
    for (size_t row = 0; row < rows; row++) {
      memcpy(to + (rows - 1 - row) * toStride, from + row * fromStride, rowBytes);
    }
  }
  CVPixelBufferUnlockBaseAddress(target, 0);
  CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
  // Colour space and matrix travel with the pixels.
  CVBufferPropagateAttachments(source, target);
  return target;
}
#endif

- (void)capturer:(RTC_OBJC_TYPE(RTCVideoCapturer) *)capturer
    didCaptureVideoFrame:(RTC_OBJC_TYPE(RTCVideoFrame) *)frame {
#if TARGET_OS_IPHONE
  // CubeChat: RTCCameraVideoCapturer stamps each frame with a rotation taken
  // from UIDevice's *physical* orientation, though the app's interface is
  // locked to portrait. Tilting the phone past 45 degrees — leaning back,
  // reaching for something — turned the picture a quarter turn on both ends
  // and back again. The rotation is metadata only: re-stamping it copies no
  // pixels. Portrait is _90 for both lenses in the capturer's own table.
  if (_holdsPortrait && frame.rotation != RTCVideoRotation_90) {
    frame = [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:frame.buffer
                                                        rotation:RTCVideoRotation_90
                                                     timeStampNs:frame.timeStampNs];
  }
  // CubeChat: the front lens leaves mirrored, as its sender's preview shows
  // it — the other side used to see the true view, a face the sender never
  // sees, and the preview mirrored it in Flutter by a flag that lagged the
  // flip. The preview now draws these frames as they are.
  if (_holdsPortrait && _mirrorsFront && CubechatFrontLens(capturer) &&
      [frame.buffer isKindOfClass:[RTC_OBJC_TYPE(RTCCVPixelBuffer) class]]) {
    CVPixelBufferRef mirrored =
        [self cubechatMirroredCopy:((RTC_OBJC_TYPE(RTCCVPixelBuffer)*)frame.buffer).pixelBuffer];
    if (mirrored != NULL) {
      RTC_OBJC_TYPE(RTCCVPixelBuffer)* buffer =
          [[RTC_OBJC_TYPE(RTCCVPixelBuffer) alloc] initWithPixelBuffer:mirrored];
      CVPixelBufferRelease(mirrored);
      frame = [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                          rotation:frame.rotation
                                                       timeStampNs:frame.timeStampNs];
    }
  }
#endif
  os_unfair_lock_lock(&_lock);
  for (id<ExternalVideoProcessingDelegate> processor in _processors) {
    frame = [processor onFrame:frame];
  }
  [_videoSource capturer:capturer didCaptureVideoFrame:frame];
  os_unfair_lock_unlock(&_lock);
}

@end
