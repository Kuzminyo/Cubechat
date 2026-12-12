import 'dart:async';
import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../../core/util/debug_log.dart';
import 'call_candidate_wait.dart';
import '../domain/call_network_quality.dart';

/// `video`: the pictures changed — a camera opened or closed, flipped, or the
/// other side's picture started or stopped arriving. Nothing about the call's
/// life; the screen redraws.
enum CallMediaEvent { connected, disconnected, failed, video }

/// Whether an SDP carries a picture both ways: an `m=video` line whose port
/// is not 0 (0 is a refused line) and that does not limit itself to one
/// direction.
///
/// Every call from a build with video has one, voice calls included, with no
/// camera on it yet — so a camera can join at any moment of any call without
/// a second offer, which would need a new kind of call signal. An old build
/// has none in its offer, and answers ours `recvonly`: it would receive a
/// picture and never draw it, so neither side shows a camera button then.
/// See `docs/superpowers/specs/2026-11-02-video-calls-design.md`.
bool sdpCarriesVideo(String sdp) {
  final start = RegExp(r'^m=video (\d+)', multiLine: true).firstMatch(sdp);
  if (start == null || start.group(1) == '0') return false;
  final next = sdp.indexOf('\nm=', start.end);
  final section = sdp.substring(start.end, next < 0 ? sdp.length : next);
  return !RegExp(r'^a=(recvonly|sendonly|inactive)\b', multiLine: true)
      .hasMatch(section);
}

/// The session name (`s=`) of an offer placed as a video call. WebRTC carries
/// the line and never reads it — `-` is what it writes itself — and an old
/// build ignores it the same way, so it costs no byte of protocol. It is how
/// the phone being called knows to say "video call" and answer with its
/// camera on; a voice call has the same picture line, without the name.
const String _videoSessionName = 'cubechat-video';

bool sdpStartsWithCamera(String sdp) =>
    RegExp('^s=$_videoSessionName\\r?\$', multiLine: true).hasMatch(sdp);

String markStartsWithCamera(String sdp) => sdp.replaceFirst(
      RegExp(r'^s=[^\r\n]*', multiLine: true),
      's=$_videoSessionName',
    );

/// [sdp] with the voice's redundancy (RED, RFC 2198) first among the audio
/// formats, when WebRTC offers it; unchanged otherwise.
///
/// **Voice that survives loss (2026-12-11).** WebRTC sends whichever audio
/// format the description lists first, and lists Opus first, so RED was
/// offered by both ends and used by neither. Put first, every voice packet
/// carries the one before it too: one lost packet in two costs no syllable,
/// where Opus's own in-band FEC only patches a little. It was asked for
/// after WhatsApp held up better than cubechat on a blackout's crowded
/// mobile network. The price is the voice's bytes twice — 32 kbit/s more at
/// most, beside a picture of up to 800, and still under coturn's 1.02 Mbit/s
/// per session with headers counted.
///
/// No byte of protocol: the SDP is the same text in another order. Each end
/// sends what the other's description lists first. An old build answering
/// our offer keeps the offer's order, so both send RED; an old build's own
/// offer lists Opus first, and that one direction stays Opus. Either way the
/// receiver decodes it — every build of this WebRTC offers both.
String preferVoiceRedundancy(String sdp) {
  final red = RegExp(r'^a=rtpmap:(\d+) red/48000/2\r?$', multiLine: true)
      .firstMatch(sdp);
  if (red == null) return sdp;
  final type = red.group(1)!;
  final line = RegExp(r'^(m=audio \S+ \S+)((?: \d+)+)(\r?)$', multiLine: true)
      .firstMatch(sdp);
  if (line == null) return sdp;
  final formats = line.group(2)!.trim().split(' ');
  if (!formats.contains(type) || formats.first == type) return sdp;
  formats
    ..remove(type)
    ..insert(0, type);
  return sdp.replaceRange(
    line.start,
    line.end,
    '${line.group(1)} ${formats.join(' ')}${line.group(3)}',
  );
}

/// [sdp] with H.264 first among the picture's formats, when both WebRTC
/// builds can make it; unchanged otherwise.
///
/// **The picture made by the phone's video chip (2026-12-12).** WebRTC lists
/// VP8 first, and the 2026-12-11 log showed what that costs: "picture made
/// by libvpx", VP8 encoded on the CPU, on Android and on iPhone alike — iOS
/// has no hardware VP8 at all, and the Android phone in that log had none
/// either. H.264 is the format every phone of the last decade encodes in
/// hardware (MediaCodec, VideoToolbox), the same block the camera app records
/// with: the CPU does a fraction of the work, the phone runs cooler and the
/// battery lasts longer in a video call, and a busy or hot phone no longer
/// lowers the picture with "limited by cpu".
///
/// WebRTC only offers a format it can encode, so nothing is forced on a phone
/// without it: Android's factory lists H.264 only for a hardware encoder
/// (`HardwareVideoEncoderFactory`: any on API 29+, Qualcomm and Exynos
/// before), the Android library carries no software H.264 (no OpenH264
/// symbol in `libjingle_peerconnection_so.so`, 125.6422.03), and such a phone
/// keeps VP8 on CPU as before. The one software H.264 is Windows' library
/// (OpenH264 in `libwebrtc.dll`): a computer in a call with a phone encodes
/// with it instead of libvpx, on a CPU that is rarely what limits it. The
/// order among the H.264 entries — profiles, packetisation modes — is
/// WebRTC's own, kept as it was.
///
/// No byte of protocol, exactly like [preferVoiceRedundancy]: the same text
/// in another order, and every build decodes both formats.
String preferHardwarePicture(String sdp) {
  final types = RegExp(r'^a=rtpmap:(\d+) H264/90000\r?$', multiLine: true)
      .allMatches(sdp)
      .map((m) => m.group(1)!)
      .toList();
  if (types.isEmpty) return sdp;
  final line = RegExp(r'^(m=video \S+ \S+)((?: \d+)+)(\r?)$', multiLine: true)
      .firstMatch(sdp);
  if (line == null) return sdp;
  final formats = line.group(2)!.trim().split(' ');
  final h264 = formats.where(types.contains).toList();
  if (h264.isEmpty) return sdp;
  final reordered = [...h264, ...formats.where((f) => !types.contains(f))];
  if (reordered.join(' ') == formats.join(' ')) return sdp;
  return sdp.replaceRange(
    line.start,
    line.end,
    '${line.group(1)} ${reordered.join(' ')}${line.group(3)}',
  );
}

/// The system would not give the call a microphone. Thrown by [CallMedia]
/// while it prepares, so the call ends as `microphone` and says so.
class CallMicrophoneUnavailable implements Exception {
  const CallMicrophoneUnavailable(this.reason);
  final String reason;
  @override
  String toString() => 'CallMicrophoneUnavailable($reason)';
}

/// Where a call's sound comes out.
enum CallAudioRouteKind { earpiece, speaker, bluetooth, wired }

/// One place the sound can go, as the platform names it.
class CallAudioRoute {
  const CallAudioRoute({
    required this.id,
    required this.label,
    required this.kind,
  });

  /// What the platform wants back to select it.
  final String id;

  /// The device's own name - "Pixel Buds", "AirPods Pro" - when it has one.
  final String label;
  final CallAudioRouteKind kind;
}

abstract interface class CallMedia {
  Stream<CallMediaEvent> get events;

  /// Every offer has a picture line; [video] marks it as placed as a video
  /// call ([markStartsWithCamera]). The answer needs no such flag: what it
  /// can do is read from the offer it answers.
  Future<String> offer(
    Map<String, dynamic> configuration, {
    bool video = false,
  });
  Future<String> answer(Map<String, dynamic> configuration, String remoteSdp);

  /// Whether both sides can show a picture: known once there is an answer.
  bool get videoPossible;

  /// The camera on or off, at any point in a call. Before the connection
  /// exists the choice is kept and applied as it opens. Returns whether it is
  /// on now: a camera that will not open leaves the call going without it.
  Future<bool> setCamera(bool on);

  /// Front to back and back again.
  Future<void> switchCamera();

  /// Whether a camera is actually capturing — not merely wanted.
  bool get cameraOpen;
  bool get frontCamera;

  /// Our own camera, for the preview. Null while it is off.
  MediaStream? get localVideo;

  /// Their picture, while frames are arriving. Null when their camera is off,
  /// their app is in the background, or they are on a build without video.
  MediaStream? get remoteVideo;
  Future<void> accept(String remoteSdp);
  Future<void> setMuted(bool muted);
  Future<void> setSpeaker(bool speaker);

  /// Every place the sound can go right now: the earpiece, the loudspeaker, a
  /// wired headset, a Bluetooth one.
  Future<List<CallAudioRoute>> routes();

  Future<void> selectRoute(CallAudioRoute route);
  Future<void> close();

  /// The signal bars: 0 while nothing has been measured, then 2 to 4.
  int get linkBars;

  /// Our picture is paused because the link cannot carry it and the voice
  /// comes first ([CallNetworkQuality.pictureHeld]). The camera stays open.
  bool get pictureHeld;
}

class WebRtcCallMedia implements CallMedia {
  final _events = StreamController<CallMediaEvent>.broadcast();

  /// Muted before there was a microphone to mute - the person being called
  /// pressed it while the call still rang. Applied to the track as it opens.
  bool _muted = false;
  RTCPeerConnection? _peer;
  MediaStream? _local;
  Future<String>? _opening;
  Future<void>? _closing;
  bool _closed = false;
  final _quality = CallNetworkQuality();
  Timer? _qualityTimer;
  Future<void>? _qualityWork;
  int? _appliedBitrate;
  int _qualityTicks = 0;
  String? _voiceCodec;
  bool _qualityErrorLogged = false;
  final Map<String, num> _remoteReports = {};
  final _gathered = Completer<void>();
  final _relayReady = Completer<void>();

  /// What a video call's encoder may spend, in bits per second. Every byte of
  /// it crosses our TURN server on the way in and again on the way out: at
  /// 800 kbit/s an hour of talking is about 360 MB each way through the
  /// droplet. WebRTC adapts below this on a poor link; the cap is what keeps
  /// a good one from spending two or three times as much on a picture a
  /// phone screen does not show the difference of.
  ///
  /// **Under coturn's own ceiling, not merely near it.** The server allows
  /// each session `max-bps=128000` bytes a second (`push/tool/
  /// configure_turn.py`), 1.02 Mbit/s. A picture at 1 Mbit/s — the first cap,
  /// 2026-11-02 — plus up to 32 kbit/s of voice plus SRTP, RTP and TURN
  /// headers is over it, and coturn drops what is over: a picture that
  /// stutters at exactly the quality it was meant to look best at. 800 leaves
  /// a fifth for the rest. Raise both together, and the server's
  /// `bps-capacity` with them — that is a decision about the bill.
  static const int videoMaxBitrate = 800000;

  /// The top step's frame rate. **Not 60** (asked for on 2026-11-16, kept at
  /// 30): at the relayed [videoMaxBitrate] 60 frames halve the bits each one
  /// gets, so the face goes blocky to buy motion a talking head barely has;
  /// most Android front cameras stop at 30 at 720p anyway; and the encoder's
  /// work is pixels times frames, so 60 doubles the top step's 27.6 Mpx/s —
  /// the very number a warm phone in a video call is about. Smoothness was
  /// won lower down instead: see [videoLimits] and [_capVideo].
  static const int videoMaxFramerate = 30;

  /// The ceiling when the call is direct — the mode a person turns on
  /// knowingly, where no byte crosses our server. Nothing is billed there, so
  /// the only limit worth setting is the one past which a phone screen shows
  /// no difference; WebRTC's congestion control finds the link's own below it.
  static const int videoDirectMaxBitrate = 2500000;

  /// What the picture's sender is held to on each step of the link ladder
  /// ([CallNetworkQuality.bitrate], driven by the same audio feedback).
  ///
  /// "Better picture on a good connection, lower on a bad one" was the ask.
  /// WebRTC already backs off on its own when packets go missing, but late
  /// and by dropping frames, and it shares the link with the voice: stepping
  /// the picture down first — fewer pixels, fewer frames, a lower ceiling —
  /// keeps the voice whole on a poor link. Recovery is as slow as the
  /// audio's (eight healthy reports in a row), so it does not pump.
  ///
  /// **Pixels go before frames (2026-11-16).** The steps were 30/24/15 fps;
  /// they are 30/30/20. A face at 480p that moves smoothly reads better on a
  /// phone than a sharper one that judders, and the steps below the top are
  /// where a picture spends a bad connection. Heat stays bounded by the top
  /// step: the encoder's work is width × height × fps, 27.6 Mpx/s at 720p30,
  /// and the middle step is 12.3 (was 9.8) and the bottom 4.6 (was 3.5) — no
  /// step costs more than a good link already did. The bits per frame drop
  /// by a fifth on the middle step (0.037 → 0.029 bit/px); WebRTC, held to
  /// the frame rate by [_capVideo], answers that with fewer pixels rather
  /// than fewer frames. The test pins the bound.
  ///
  /// **But not below the size of the step (2026-12-11, [keepSize]).** "Fewer
  /// pixels rather than fewer frames" had no floor: on the middle step's
  /// 360 kbit/s WebRTC held 30 fps by sending 320x180 ("picture made by
  /// libvpx: 320x180 at 26.0 fps, limited by bandwidth", 2026-12-11 log),
  /// stretched over a whole phone screen — "very pixelated", and worse than
  /// WhatsApp on the same weak internet. Every call starts there, too: the
  /// link estimate begins near 300 kbit/s, the ladder drops to the middle
  /// step at once and took 23 s to climb back. So on the two reduced steps
  /// the size is the step's own (480p, 360p) and held, and it is the frames
  /// that give when the bits run short; the fps above stays a ceiling. A good
  /// link is untouched: the top step still keeps its frames, where giving a
  /// little size costs nothing anyone sees.
  static ({int bitrate, int fps, double scale, bool keepSize}) videoLimits(
    int audioStep, {
    required bool relayed,
  }) {
    final ceiling = relayed ? videoMaxBitrate : videoDirectMaxBitrate;
    return switch (audioStep) {
      32000 => (
          bitrate: ceiling,
          fps: videoMaxFramerate,
          scale: 1.0,
          keepSize: false,
        ),
      24000 => (
          bitrate: ceiling * 45 ~/ 100,
          fps: 30,
          scale: 1.5,
          keepSize: true,
        ),
      _ => (
          bitrate: ceiling * 20 ~/ 100,
          fps: 20,
          scale: 2.0,
          keepSize: true,
        ),
    };
  }

  /// Media must go through our TURN — the default. False only in direct mode.
  bool _relayed = true;

  /// Placed as a video call — the audio mode, nothing else.
  bool _video = false;

  /// The other side's SDP carries a picture both ways ([sdpCarriesVideo]).
  bool _peerVideo = false;
  bool _cameraWanted = false;
  bool _front = true;
  bool _speakerWanted = false;
  MediaStream? _camera;
  MediaStream? _remote;
  RTCRtpTransceiver? _videoTransceiver;
  /// Camera work still running, or null when there is none — the way
  /// [_qualityWork] is kept, so [close] waits only for work that exists and
  /// never on a finished future from another zone.
  Future<void>? _cameraWork;
  Timer? _videoTimer;
  Future<void>? _videoWork;

  /// The last loss and round trip the other side reported. Feedback lands
  /// less often than the poll, so a line about this poll alone said "unknown"
  /// without telling whether any had ever come (all seven lines of the
  /// 2026-11-09 log).
  double? _lastLoss;
  double? _lastRtt;
  int? _lastAvailable;

  /// What the phone's encoder is doing for our picture, as last logged.
  String? _pictureWork;
  String? _pictureSize;
  int _picturePollsSinceLine = 0;
  static const int _pictureSizePolls = 10;

  /// One line whenever how our picture is made changes: which encoder (a
  /// hardware one — MediaCodec, VideoToolbox — or libvpx/OpenH264 in
  /// software, which is what makes a video call hot), the size and rate it
  /// actually sends, and what WebRTC says is holding it back. Asked for to
  /// answer "it heats during a video call" with a measurement rather than a
  /// guess; the size and rate are left out of the comparison, so a picture
  /// stepping with the link does not write a line a second.
  ///
  /// The size and rate do write a line when they change, but at most one
  /// every [_pictureSizePolls] polls: the 2026-12-11 log said 320x180 once,
  /// at the start, and nothing after, so "it is very pixelated" could not be
  /// told from the start of the call or the whole of it.
  void _notePictureWork(Map<dynamic, dynamic> values, Object? codec) {
    final encoder = values['encoderImplementation'];
    final limit = values['qualityLimitationReason'];
    if (encoder == null) return;
    // Whether [preferHardwarePicture] reached the chip is read here, not
    // assumed: the format, and WebRTC's own word on whether the encoder is
    // the power-efficient (hardware) one, where this build reports it.
    final chip = values['powerEfficientEncoder'];
    final made = [
      if (codec != null) '$codec',
      if (chip == true) 'hardware',
      if (chip == false) 'software',
    ].join(', ');
    final key = '$encoder|$limit|$made';
    final size = '${values['frameWidth']}x${values['frameHeight']}';
    _picturePollsSinceLine++;
    if (key == _pictureWork) {
      if (size == _pictureSize || _picturePollsSinceLine < _pictureSizePolls) {
        return;
      }
    }
    _pictureWork = key;
    _pictureSize = size;
    _picturePollsSinceLine = 0;
    _log('picture made by $encoder${made.isEmpty ? '' : ' ($made)'}: '
        '${values['frameWidth']}x${values['frameHeight']} '
        'at ${values['framesPerSecond']} fps, limited by $limit');
  }

  /// The voice's ceiling on a step of the ladder. **The picture gives first
  /// (2026-12-11).** While our camera sends, the voice stays whole and only
  /// the picture follows the ladder: in the 2026-12-11 log a video call cut
  /// the voice to 24 kbit/s because 360 kbit/s of picture did not fit, which
  /// saved 8 kbit/s of a 384 kbit/s budget and cost the part of the call that
  /// matters most — asked for as "the emphasis on sound, everywhere", after
  /// WhatsApp held up better on a blackout's crowded network. The picture's
  /// own steps take 440 and 640 kbit/s off; the voice's would add 8 and 16.
  /// With no picture the voice is all there is, and follows the ladder as it
  /// always did.
  int _voiceCap(int step) => _camera != null ? _voiceWhole : step;
  static const int _voiceWhole = 32000;

  /// What a step of the ladder asks of the link, in bits a second: speech,
  /// plus the picture while our camera is sending.
  /// A held picture sends nothing, so it asks nothing: the ladder then judges
  /// the link on the voice alone, which is how it can tell when to resume.
  int _sendBudget(int audioStep) =>
      _voiceCap(audioStep) +
      (_camera != null && !_quality.pictureHeld
          ? videoLimits(audioStep, relayed: _relayed).bitrate
          : 0);
  num? _framesSeen;

  /// Seconds without a new frame before their picture counts as gone. It was
  /// 2, and going means their face replaced by the avatar and the renderer
  /// thrown away: a 20-second call on 2026-11-09 flipped three times, each
  /// flip with a black start after it. A last frame held still is what every
  /// video call shows for a hiccup; a camera really turned off only takes
  /// three seconds longer to say so.
  static const int _picturePatience = 5;
  int _stillPolls = 0;
  bool _remoteLive = false;
  /// The ladder step ([CallNetworkQuality.bitrate]) the picture's sender was
  /// last limited for; null until it has been.
  int? _videoCappedFor;

  /// Whether the picture's sender is inactive now, as last applied.
  bool _videoHeld = false;
  bool _videoErrorLogged = false;

  @override
  int get linkBars => _quality.bars;

  @override
  bool get pictureHeld => _videoHeld;

  @override
  Stream<CallMediaEvent> get events => _events.stream;

  @override
  Future<String> offer(
    Map<String, dynamic> configuration, {
    bool video = false,
  }) {
    _video = video;
    return _opening = _open(configuration, null)
        .then((sdp) => video ? markStartsWithCamera(sdp) : sdp);
  }

  @override
  Future<String> answer(Map<String, dynamic> configuration, String remoteSdp) {
    _video = sdpStartsWithCamera(remoteSdp);
    _peerVideo = sdpCarriesVideo(remoteSdp);
    return _opening = _open(configuration, remoteSdp);
  }

  @override
  bool get videoPossible => _videoTransceiver != null && _peerVideo;

  @override
  bool get cameraOpen => _camera != null;

  @override
  bool get frontCamera => _front;

  @override
  MediaStream? get localVideo => _camera;

  @override
  MediaStream? get remoteVideo => _remoteLive ? _remote : null;

  void _emit(CallMediaEvent event) {
    if (!_closed) _events.add(event);
  }

  void _checkOpen() {
    if (_closed) throw StateError('call closed');
  }

  static void _log(String line) => DebugLog.instance.log('CALL', line);

  Future<String> _open(
      Map<String, dynamic> configuration, String? remote) async {
    _checkOpen();
    _relayed = configuration['iceTransportPolicy'] == 'relay';
    final watch = Stopwatch()..start();
    // Gathered once, said out loud rather than left to the platform default.
    // Nothing trickles candidates here — the whole SDP goes in one frame — so
    // this waits for gathering to finish, and a policy that gathers
    // continually never finishes: the offer would time out every time, before
    // an invite ever left. Android's default happens to be once today; the
    // design should not rest on a default nobody chose.
    final config = <String, dynamic>{
      ...configuration,
      'continualGatheringPolicy': 'gather_once',
    };
    final peer = _peer = await createPeerConnection(config);
    _checkOpen();
    peer.onIceCandidate = (candidate) {
      // Both test phones timed out at 12 s waiting for every network
      // interface. A usable relay route is sufficient for a complete SDP
      // snapshot; dead interfaces must not hold back a working route.
      if (candidate.candidate?.contains(' typ relay') ?? false) {
        _log('usable relay candidate (${watch.elapsedMilliseconds} ms)');
        if (!_relayReady.isCompleted) _relayReady.complete();
      }
    };
    peer.onIceGatheringState = (state) {
      _log('gathering ${state.name} (${watch.elapsedMilliseconds} ms)');
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
          !_gathered.isCompleted) {
        _gathered.complete();
      }
    };
    peer.onIceConnectionState =
        (state) => _log('ice ${state.name} (${watch.elapsedMilliseconds} ms)');
    peer.onConnectionState = (state) {
      _log('connection ${state.name} (${watch.elapsedMilliseconds} ms)');
      if (_closed) return;
      switch (state) {
        case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
          _startQualityMonitor();
          _startVideoMonitor();
          _events.add(CallMediaEvent.connected);
        case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
          _events.add(CallMediaEvent.disconnected);
        case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
          _events.add(CallMediaEvent.failed);
        default:
          break;
      }
    };
    // Their picture. Drawn from its stream, which both sides make sure it has
    // (see `setStreams` below): the renderer draws a stream, not a track.
    peer.onTrack = (event) {
      if (_closed || event.track.kind != 'video') return;
      if (event.streams.isEmpty) {
        _log('their picture arrived without a stream: not drawn');
        return;
      }
      _remote = event.streams.first;
      _log('their picture track arrived (${watch.elapsedMilliseconds} ms)');
      _emit(CallMediaEvent.video);
    };
    // Configure communication before capture activates the native audio
    // session. Bluetooth must open as a bidirectional voice route.
    if (Platform.isAndroid) {
      await Helper.setAndroidAudioConfiguration(
        AndroidAudioConfiguration.communication,
      );
    } else if (Platform.isIOS) {
      await _configureAppleAudio();
    }
    _checkOpen();
    final MediaStream local;
    try {
      local = _local = await navigator.mediaDevices.getUserMedia({
      'audio': {
        // flutter_webrtc 0.12's native parser ignores top-level browser
        // constraints. Supply its optional list so AGC/NS/AEC actually reach
        // the audio source, including a quiet Bluetooth headset microphone.
        'optional': [
          {'googEchoCancellation': true},
          {'googNoiseSuppression': true},
          {'googAutoGainControl': true},
        ],
      },
      'video': false,
    });
    } catch (e) {
      // Windows asks nothing, but its "let desktop apps use the microphone"
      // switch can be off, and capture then fails here — a microphone
      // problem, which the call screen names, not a call that failed.
      throw CallMicrophoneUnavailable('$e');
    }
    if (local.getAudioTracks().isEmpty) {
      throw const CallMicrophoneUnavailable('no audio track');
    }
    _checkOpen();
    if (_muted) {
      for (final track in local.getAudioTracks()) {
        await Helper.setMicrophoneMute(true, track);
      }
    }
    // The route asked for before the microphone opened — off for a voice
    // call, on for a video one — rather than always off, which undid a
    // speaker chosen while the call was still being placed.
    await setSpeaker(_speakerWanted);
    for (final track in local.getAudioTracks()) {
      await peer.addTrack(track, local);
      _checkOpen();
    }
    // The picture is negotiated once, `sendrecv` from the start — in every
    // call, voice ones too — and the camera then comes and goes by swapping
    // the sender's track. Turning it on, in a call placed as voice or as
    // video, never needs a second offer, which would need a new kind of call
    // signal and teach every installed build about it. A line with no track
    // on it sends nothing.
    if (remote == null) {
      _videoTransceiver = await peer.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(
          direction: TransceiverDirection.SendRecv,
          streams: [local],
        ),
      );
      _checkOpen();
    }
    if (remote != null)
      await peer.setRemoteDescription(RTCSessionDescription(remote, 'offer'));
    _checkOpen();
    if (remote != null && _peerVideo) {
      // The offer's picture made a transceiver of its own here, `recvonly`
      // and with no stream. Made to send as well, and given the audio's
      // stream, so the caller's renderer has something to draw.
      final transceivers = await peer.getTransceivers();
      _checkOpen();
      final video = transceivers
          .where((t) => t.receiver.track?.kind == 'video')
          .firstOrNull;
      if (video == null) {
        _log('the offer has a picture but no video transceiver came of it');
      } else {
        await video.setDirection(TransceiverDirection.SendRecv);
        await video.sender.setStreams([local]);
        _videoTransceiver = video;
      }
      _checkOpen();
    }
    // In the same queue as the camera button, which can be pressed from the
    // moment the transceiver exists: two opens at once would capture twice.
    await _inCameraQueue(
      () => _cameraWanted ? _openCamera() : Future.value(false),
    );
    _checkOpen();
    final created =
        remote == null ? await peer.createOffer() : await peer.createAnswer();
    final description = RTCSessionDescription(
      created.sdp == null
          ? null
          : preferHardwarePicture(preferVoiceRedundancy(created.sdp!)),
      created.type,
    );
    await peer.setLocalDescription(description);
    _log('microphone open, local description set '
        '(${watch.elapsedMilliseconds} ms)');
    // The wire carries a complete SDP, without candidate trickling. Never
    // invite a peer with an offer which cannot reach our required TURN relay.
    try {
      await waitForCallCandidates(
        gathered: _gathered.future,
        relayReady: _relayReady.future,
      );
    } on TimeoutException {
      // Named, because this is the failure that ends a call before anybody is
      // rung, and "TimeoutException after 0:00:12" says nothing about which
      // wait it was.
      throw StateError('candidate gathering did not finish in 12 s');
    }
    _checkOpen();
    final sdp = (await peer.getLocalDescription())?.sdp;
    if (sdp == null || !sdp.contains('a=candidate:')) {
      throw StateError('gathering finished with no candidates at all — '
          'the relay did not answer');
    }
    if (configuration['iceTransportPolicy'] == 'relay' &&
        !sdp.contains(' typ relay')) {
      throw StateError('gathering finished with no relay candidate — the '
          'relay refused this phone\'s credentials or could not be reached');
    }
    return sdp;
  }

  @override
  Future<void> accept(String remoteSdp) async {
    _checkOpen();
    await _peer!
        .setRemoteDescription(RTCSessionDescription(remoteSdp, 'answer'));
    _peerVideo = sdpCarriesVideo(remoteSdp);
    _log('answer applied, ${_peerVideo ? 'picture both ways' : 'voice only'}');
    _emit(CallMediaEvent.video);
  }

  @override
  Future<void> setMuted(bool muted) async {
    _checkOpen();
    _muted = muted;
    for (final track in _local?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      await Helper.setMicrophoneMute(muted, track);
    }
  }

  /// On or off, and actually applied either way.
  ///
  /// **"Speaker on and normal sound exactly the same" was the report, and on
  /// Android it was true.** flutter_webrtc's audio switch ranks the loudspeaker
  /// above the earpiece in its default preference list, so every call started
  /// on the loudspeaker while the button said it was off - pressing it turned
  /// on what was already on. Nothing ever asked for the earpiece. The call now
  /// states its route when the microphone opens and again when media connects,
  /// so the button and the sound agree from the first second. Off still
  /// prefers a headset over the earpiece when one is connected.
  @override
  Future<void> setSpeaker(bool speaker) async {
    _checkOpen();
    _speakerWanted = speaker;
    if (Platform.isIOS) {
      // The plugin's setSpeakerphoneOn helper re-enables A2DP. Keep the
      // bidirectional HFP voice category and change only the output override.
      await _configureAppleAudio();
      if (!_closed)
        await Helper.selectAudioOutput(speaker ? 'Speaker' : 'none');
    } else {
      await Helper.setSpeakerphoneOn(speaker);
    }
  }

  // `.videoChat` for a picture: the same echo cancelling, tuned for a phone
  // held at arm's length on the loudspeaker rather than at an ear.
  Future<void> _configureAppleAudio() =>
      Helper.setAppleAudioConfiguration(AppleAudioConfiguration(
        appleAudioCategory: AppleAudioCategory.playAndRecord,
        appleAudioMode:
            _video ? AppleAudioMode.videoChat : AppleAudioMode.voiceChat,
        appleAudioCategoryOptions: {AppleAudioCategoryOption.allowBluetooth},
      ));

  void _startQualityMonitor() {
    if (_qualityTimer != null || _closed) return;
    void poll() {
      if (_closed || _qualityWork != null) return;
      _qualityWork = _sampleQuality().whenComplete(() => _qualityWork = null);
    }

    _qualityTimer = Timer.periodic(const Duration(seconds: 3), (_) => poll());
    poll();
  }

  Future<void> _sampleQuality() async {
    final peer = _peer;
    if (_closed || peer == null) return;
    try {
      final reports = await peer.getStats().timeout(const Duration(seconds: 2));
      if (_closed) return;
      var freshReport = false;
      double? loss;
      double? rtt;
      // The connection's own view, present on every poll whether or not the
      // other side reports: WebRTC's estimate of what the link carries out of
      // this phone, and the round trip its connectivity checks measure.
      int? available;
      double? pairRtt;
      num? pairBytes;
      // Which format our voice actually leaves in — RED or plain Opus, see
      // [preferVoiceRedundancy] — read off the sender, not assumed.
      final codecs = <String, String>{};
      String? voiceCodecId;
      for (final report in reports) {
        final values = report.values;
        if (report.type == 'codec') {
          final mime = values['mimeType'];
          if (mime is String) codecs[report.id] = mime;
          continue;
        }
        if (report.type == 'outbound-rtp' &&
            (values['kind'] ?? values['mediaType']) == 'audio') {
          final id = values['codecId'];
          if (id is String) voiceCodecId = id;
          continue;
        }
        if (report.type == 'candidate-pair' &&
            (values['nominated'] == true || values['state'] == 'succeeded')) {
          final sent = values['bytesSent'];
          final bytes = sent is num ? sent : 0;
          if (pairBytes == null || bytes > pairBytes) {
            pairBytes = bytes;
            final estimate = values['availableOutgoingBitrate'];
            final roundTrip = values['currentRoundTripTime'];
            available = estimate is num ? estimate.round() : null;
            pairRtt = roundTrip is num ? roundTrip.toDouble() : null;
          }
          continue;
        }
        // Remote inbound describes how the OTHER phone receives OUR audio.
        // Local inbound loss is the opposite direction and cannot be fixed by
        // reducing our encoder's bandwidth.
        if (report.type != 'remote-inbound-rtp' ||
            (values['kind'] ?? values['mediaType']) != 'audio') continue;
        final counter =
            values['reportsReceived'] ?? values['roundTripTimeMeasurements'];
        final marker = counter is num ? counter : report.timestamp;
        if (_remoteReports[report.id] == marker) continue;
        _remoteReports[report.id] = marker;
        freshReport = true;
        final fraction = values['fractionLost'];
        final roundTrip = values['roundTripTime'];
        if (fraction is num) loss = fraction.toDouble();
        if (roundTrip is num) rtt = roundTrip.toDouble();
      }
      final voiceCodec = codecs[voiceCodecId];
      if (voiceCodec != null && voiceCodec != _voiceCodec) {
        _voiceCodec = voiceCodec;
        _log('voice sent as $voiceCodec');
      }
      // RTCP often arrives less frequently than getStats is polled, so a poll
      // counts only with something real in it: a fresh report from the other
      // side, or the connection's own estimate (see [CallNetworkQuality]).
      final roundTrip = rtt ?? pairRtt;
      if (freshReport || available != null || pairRtt != null) {
        _quality.sample(
          loss: loss,
          rtt: roundTrip,
          available: available,
          budget: _sendBudget(_quality.bitrate),
        );
      }
      _lastLoss = loss ?? _lastLoss;
      _lastRtt = roundTrip ?? _lastRtt;
      _lastAvailable = available ?? _lastAvailable;
      final target = _voiceCap(_quality.bitrate);
      final changed = _appliedBitrate != target;
      if (changed) {
        // Fetch fresh parameters: a cached addTrack sender can precede SDP
        // negotiation and have no negotiated encodings yet.
        final senders =
            await peer.getSenders().timeout(const Duration(seconds: 2));
        if (_closed) return;
        var applied = false;
        for (final sender in senders) {
          if (sender.track?.kind != 'audio') continue;
          final parameters = sender.parameters;
          final encodings = parameters.encodings;
          if (encodings == null || encodings.isEmpty) continue;
          for (final encoding in encodings) {
            encoding.maxBitrate = target;
          }
          if (!await sender
              .setParameters(parameters)
              .timeout(const Duration(seconds: 2))) {
            throw StateError('audio sender refused bitrate');
          }
          if (_closed) return;
          applied = true;
        }
        if (applied) _appliedBitrate = target;
      }
      // One line every 15 seconds, plus real policy changes. Never log SDP,
      // addresses or captured speech; just the measurements needed to debug.
      if (++_qualityTicks % 5 == 0 || changed && _appliedBitrate == target) {
        _log('audio quality: cap ${_appliedBitrate ?? 0} bps'
            '${_camera != null ? ' (picture on step ${_quality.bitrate})' : ''}, '
            'loss ${_lastLoss == null ? "unknown" : (_lastLoss! * 100).toStringAsFixed(1)}%, '
            'rtt ${_lastRtt == null ? "unknown" : (_lastRtt! * 1000).round()} ms, '
            'link ${_lastAvailable == null ? "unknown" : '${_lastAvailable! ~/ 1000} kbps'}'
            '${freshReport ? '' : ' (no new report)'}');
      }
      _qualityErrorLogged = false;
    } catch (e) {
      if (!_closed && !_qualityErrorLogged) {
        _log('audio quality update unavailable: $e');
        _qualityErrorLogged = true;
      }
      // A platform that cannot set a cap retains WebRTC's own congestion
      // control. Monitoring must never tear down an otherwise usable call.
    }
  }

  @override
  Future<bool> setCamera(bool on) {
    _cameraWanted = on;
    // Before there is a transceiver to put it on: kept, and [_open] applies
    // it. Answered with the wish, which the controller checks against
    // [cameraOpen] once the call is up.
    if (_videoTransceiver == null || _closed) {
      return Future.value(on && !_closed);
    }
    return _inCameraQueue(() async {
      if (on) return _openCamera();
      await _closeCamera();
      return false;
    });
  }

  @override
  Future<void> switchCamera() => _inCameraQueue(() async {
        final track = _camera?.getVideoTracks().firstOrNull;
        if (_closed) return false;
        if (track == null) {
          // Off: the next time it opens, it opens on the other side.
          _front = !_front;
          _emit(CallMediaEvent.video);
          return false;
        }
        try {
          await Helper.switchCamera(track);
          _front = !_front;
          _log('camera flipped to the ${_front ? 'front' : 'back'}');
          _emit(CallMediaEvent.video);
        } catch (e) {
          _log('camera would not flip: $e');
        }
        return true;
      });

  /// One camera step at a time — opening, closing, flipping — behind any
  /// still running, so two presses cannot capture twice. [_cameraWork] goes
  /// back to null when the queue is empty.
  Future<bool> _inCameraQueue(Future<bool> Function() step) {
    final previous = _cameraWork;
    final result = previous == null ? step() : previous.then((_) => step());
    late final Future<void> settled;
    settled = result.then<void>((_) {}, onError: (Object _) {}).whenComplete(
      () {
        if (identical(_cameraWork, settled)) _cameraWork = null;
      },
    );
    _cameraWork = settled;
    return result;
  }

  /// Capture the camera and put it on the picture's sender. A camera that
  /// will not open — refused, busy with another app, none on this computer —
  /// is logged and the call goes on without a picture from this side: a
  /// camera is never a reason to end a call.
  Future<bool> _openCamera() async {
    final transceiver = _videoTransceiver;
    if (transceiver == null || _closed) return false;
    if (_camera != null) return true;
    MediaStream? camera;
    try {
      camera = await navigator.mediaDevices.getUserMedia({
        'audio': false,
        'video': {
          'facingMode': _front ? 'user' : 'environment',
          // 720p at 30: what a phone screen can show of somebody's face. The
          // encoder is capped separately — [videoMaxBitrate].
          'mandatory': {
            'minWidth': '1280',
            'minHeight': '720',
            'minFrameRate': '$videoMaxFramerate',
          },
          'optional': <Object>[],
        },
      });
      final track = camera.getVideoTracks().firstOrNull;
      if (track == null) throw StateError('no video track');
      if (_closed) throw StateError('call closed');
      await transceiver.sender.replaceTrack(track);
      _camera = camera;
      _log('camera on (${_front ? 'front' : 'back'})');
      _emit(CallMediaEvent.video);
      return true;
    } catch (e) {
      _log('camera would not open: $e');
      await _dispose(camera);
      return false;
    }
  }

  Future<void> _closeCamera() async {
    final camera = _camera;
    _camera = null;
    if (camera == null) return;
    try {
      await _videoTransceiver?.sender.replaceTrack(null);
    } catch (e) {
      _log('camera track would not come off the sender: $e');
    }
    await _dispose(camera);
    _log('camera off');
    _emit(CallMediaEvent.video);
  }

  static Future<void> _dispose(MediaStream? stream) async {
    if (stream == null) return;
    try {
      for (final track in stream.getTracks()) {
        await track.stop();
      }
      await stream.dispose();
    } catch (_) {/* Already gone with the call. */}
  }

  /// Whether their picture is arriving, asked of the decoder once a second.
  ///
  /// There is no message for "my camera is off" — see the design note — and
  /// there need not be: a sender whose track is gone sends nothing, and a
  /// count of decoded frames that stops moving says so. The same count also
  /// catches an iPhone whose app went to the background, where iOS stops the
  /// camera, and a link that froze. [_picturePatience] still seconds before
  /// it counts as stopped.
  void _startVideoMonitor() {
    if (_videoTransceiver == null || _videoTimer != null || _closed) return;
    void poll() {
      if (_closed || _videoWork != null) return;
      _videoWork = _sampleVideo().whenComplete(() => _videoWork = null);
    }

    _videoTimer = Timer.periodic(const Duration(seconds: 1), (_) => poll());
    poll();
  }

  Future<void> _sampleVideo() async {
    final peer = _peer;
    // A call with somebody on a build without video asks nothing, every
    // second, for a picture that cannot come.
    if (_closed || peer == null || !videoPossible) return;
    try {
      final reports = await peer.getStats().timeout(const Duration(seconds: 2));
      if (_closed) return;
      num? frames;
      Map<dynamic, dynamic>? inbound;
      final codecs = {
        for (final report in reports)
          if (report.type == 'codec') report.id: report.values['mimeType'],
      };
      for (final report in reports) {
        final values = report.values;
        if (report.type == 'outbound-rtp' &&
            (values['kind'] ?? values['mediaType']) == 'video') {
          _notePictureWork(values, codecs[values['codecId']]);
          continue;
        }
        if (report.type != 'inbound-rtp' ||
            (values['kind'] ?? values['mediaType']) != 'video') {
          continue;
        }
        inbound = values;
        final decoded = values['framesDecoded'];
        if (decoded is num) frames = (frames ?? 0) + decoded;
      }
      final moved = frames != null && frames > (_framesSeen ?? 0);
      if (frames != null) _framesSeen = frames;
      if (moved) {
        _stillPolls = 0;
      } else {
        _stillPolls++;
      }
      final live = moved || (_remoteLive && _stillPolls < _picturePatience);
      if (live != _remoteLive) {
        _remoteLive = live;
        // Counters only, so the next report of a freeze says whether it was
        // the network (lost, nack) or the decoder (dropped, decoder).
        final why = !live && inbound != null
            ? ' (received ${inbound['framesReceived']}, '
                'dropped ${inbound['framesDropped']}, '
                'lost ${inbound['packetsLost']}, '
                'nack ${inbound['nackCount']}, '
                'pli ${inbound['pliCount']}, '
                'freezes ${inbound['freezeCount']}, '
                'decoder ${inbound['decoderImplementation']})'
            : live && inbound != null
                ? ' (${codecs[inbound['codecId']] ?? 'format unknown'}, '
                    'decoder ${inbound['decoderImplementation']})'
                : '';
        _log('their picture ${live ? 'started' : 'stopped'}$why');
        _emit(CallMediaEvent.video);
      }
      if (_videoCappedFor != _quality.bitrate ||
          _videoHeld != _quality.pictureHeld) {
        await _capVideo(peer);
      }
      _videoErrorLogged = false;
    } catch (e) {
      if (!_closed && !_videoErrorLogged) {
        _log('picture check unavailable: $e');
        _videoErrorLogged = true;
      }
    }
  }

  /// [videoLimits] for the link as it is now onto the picture's sender, once
  /// its encodings exist — they do not before negotiation, so this is retried
  /// from the once-a-second check until it takes, and again whenever the
  /// link moves a step.
  Future<void> _capVideo(RTCPeerConnection peer) async {
    final wanted = _videoTransceiver?.sender.senderId;
    if (wanted == null) return;
    final step = _quality.bitrate;
    final limits = videoLimits(step, relayed: _relayed);
    final senders = await peer.getSenders().timeout(const Duration(seconds: 2));
    if (_closed) return;
    for (final sender in senders) {
      if (sender.senderId != wanted) continue;
      final parameters = sender.parameters;
      final encodings = parameters.encodings;
      if (encodings == null || encodings.isEmpty) return;
      // WebRTC's default for a camera is `balanced`, which under a bandwidth
      // or CPU limit lowers the frame rate as well as the size — down to 15
      // fps once it has stepped to 640x480 in its own default table. With
      // our relayed ceiling that limit is often met, and the result was a
      // picture that stuttered rather than softened. Keep the frames; let
      // the size give — on a good link. On a reduced step the size is held
      // and the frames give instead ([videoLimits], `keepSize`): unbounded,
      // "let the size give" went to 320x180. Both native sides of the
      // vendored plugin read it (`updateRtpParameters` on Android,
      // `updateRtpParameters:` on iOS).
      parameters.degradationPreference = limits.keepSize
          ? RTCDegradationPreference.MAINTAIN_RESOLUTION
          : RTCDegradationPreference.MAINTAIN_FRAMERATE;
      // A held picture ([CallNetworkQuality.pictureHeld]) is an inactive
      // encoding: the track stays, the preview goes on, no frame is sent —
      // and turning it back on needs no new offer, as the camera never does.
      final held = _quality.pictureHeld;
      for (final encoding in encodings) {
        encoding.active = !held;
        encoding.maxBitrate = limits.bitrate;
        encoding.maxFramerate = limits.fps;
        encoding.scaleResolutionDownBy = limits.scale;
      }
      if (await sender
          .setParameters(parameters)
          .timeout(const Duration(seconds: 2))) {
        _videoCappedFor = step;
        if (held != _videoHeld) {
          _videoHeld = held;
          _log(held
              ? 'picture paused: the link cannot carry it, the voice goes on'
              : 'picture resumed');
          _emit(CallMediaEvent.video);
        }
        _log('picture capped at ${limits.bitrate} bps, ${limits.fps} fps, '
            '1/${limits.scale} size${limits.keepSize ? ' held' : ''} '
            '(${_relayed ? 'relayed' : 'direct'})');
      }
      return;
    }
  }

  @override
  Future<List<CallAudioRoute>> routes() async {
    try {
      final devices = await navigator.mediaDevices.enumerateDevices();
      if (Platform.isAndroid) return _androidRoutes(devices);
      if (Platform.isIOS) return _iosRoutes(devices);
    } catch (e) {
      _log('could not list audio routes: $e');
    }
    return const [];
  }

  /// Android names its outputs by kind: `earpiece`, `speaker`, `wired-headset`,
  /// `bluetooth` - and selecting one is selecting that name.
  static List<CallAudioRoute> _androidRoutes(List<MediaDeviceInfo> devices) {
    final routes = <CallAudioRoute>[];
    for (final device in devices.where((d) => d.kind == 'audiooutput')) {
      final kind = switch (device.deviceId) {
        'earpiece' => CallAudioRouteKind.earpiece,
        'speaker' => CallAudioRouteKind.speaker,
        'wired-headset' => CallAudioRouteKind.wired,
        'bluetooth' => CallAudioRouteKind.bluetooth,
        _ => null,
      };
      if (kind == null) continue;
      routes.add(CallAudioRoute(
        id: device.deviceId,
        label: device.label,
        kind: kind,
      ));
    }
    return routes;
  }

  /// iOS has no list of outputs to pick from, only inputs, and the output
  /// follows the input: choosing a headset's microphone routes the call to that
  /// headset. The loudspeaker is the one output that is chosen directly.
  static List<CallAudioRoute> _iosRoutes(List<MediaDeviceInfo> devices) {
    final routes = <CallAudioRoute>[];
    for (final device in devices.where((d) => d.kind == 'audioinput')) {
      final kind = switch (device.groupId) {
        'MicrophoneBuiltIn' => CallAudioRouteKind.earpiece,
        'BluetoothHFP' => CallAudioRouteKind.bluetooth,
        'HeadsetMic' || 'USBAudio' => CallAudioRouteKind.wired,
        _ => null,
      };
      if (kind == null) continue;
      routes.add(CallAudioRoute(
        id: device.deviceId,
        label: device.label,
        kind: kind,
      ));
    }
    routes.add(const CallAudioRoute(
      id: 'Speaker',
      label: 'Speaker',
      kind: CallAudioRouteKind.speaker,
    ));
    return routes;
  }

  @override
  Future<void> selectRoute(CallAudioRoute route) async {
    _checkOpen();
    if (Platform.isAndroid) {
      await Helper.selectAudioOutput(route.id);
      return;
    }
    if (route.kind == CallAudioRouteKind.speaker) {
      await Helper.selectAudioOutput('Speaker');
      return;
    }
    // Loudspeaker override off first, or the chosen headset stays silent
    // behind it.
    await Helper.selectAudioOutput('none');
    await Helper.selectAudioInput(route.id);
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _qualityTimer?.cancel();
    _qualityTimer = null;
    _videoTimer?.cancel();
    _videoTimer = null;
    if (!_gathered.isCompleted) _gathered.complete();
    // Native camera/audio creation cannot be disposed underneath its pending
    // future. The controller prevents a new call until this teardown ends.
    try {
      await _opening;
    } catch (_) {/* Cancelled setup still needs cleanup. */}
    try {
      await _qualityWork;
      await _videoWork;
      try {
        await _cameraWork;
      } catch (_) {/* A camera that failed still needs closing. */}
      await _peer?.close();
      await _peer?.dispose();
    } finally {
      try {
        final camera = _camera;
        _camera = null;
        await _dispose(camera);
        for (final track in _local?.getTracks() ?? <MediaStreamTrack>[]) {
          await track.stop();
        }
        await _local?.dispose();
      } finally {
        _peer = null;
        _local = null;
        _remote = null;
        _videoTransceiver = null;
        await _events.close();
      }
    }
  }
}
