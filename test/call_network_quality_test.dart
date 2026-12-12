import 'package:cubechat/features/call/data/call_media.dart';
import 'package:cubechat/features/call/domain/call_network_quality.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('loss reduces bandwidth immediately; recovery needs sustained health',
      () {
    final quality = CallNetworkQuality();
    final normal = quality.bitrate;
    quality.sample(loss: 0.12, rtt: 0.8);
    expect(quality.bitrate, lessThan(normal));
    final constrained = quality.bitrate;
    quality.sample(loss: 0, rtt: 0.1);
    expect(quality.bitrate, constrained);
    for (var i = 0; i < 8; i++) {
      quality.sample(loss: 0, rtt: 0.1);
    }
    expect(quality.bitrate, normal);
  });

  test('missing measurements cannot restore quality', () {
    final quality = CallNetworkQuality()..sample(loss: 0.2, rtt: 1);
    final constrained = quality.bitrate;
    for (var i = 0; i < 12; i++) {
      quality.sample();
    }
    expect(quality.bitrate, constrained);
  });

  test('oscillating network does not alternate bitrate every sample', () {
    final quality = CallNetworkQuality()..sample(loss: 0.1, rtt: 0.7);
    final constrained = quality.bitrate;
    for (var i = 0; i < 10; i++) {
      quality.sample(loss: 0, rtt: 0.1);
      quality.sample(loss: 0.06, rtt: 0.4);
    }
    expect(quality.bitrate, constrained);
  });

  test('the bars say nothing until feedback arrives, then follow the ladder',
      () {
    final quality = CallNetworkQuality();
    expect(quality.bars, 0);
    quality.sample();
    expect(quality.bars, 0);
    quality.sample(loss: 0, rtt: 0.1);
    expect(quality.bars, 4);
    quality.sample(loss: 0.04, rtt: 0.1);
    expect(quality.bars, 3);
    quality.sample(loss: 0.2, rtt: 0.1);
    expect(quality.bars, 2);
  });

  group('with WebRTC\'s own bandwidth estimate', () {
    const budget = 832000; // 800 kbit/s of picture and 32 of speech.

    test('a link short of what we send steps down without any RTCP', () {
      final quality = CallNetworkQuality()
        ..sample(rtt: 0.1, available: 400000, budget: budget);
      expect(quality.bitrate, 24000);
      expect(quality.bars, 3, reason: 'an estimate is a measurement');
      // Still short of the smaller step: one more down.
      quality.sample(rtt: 0.1, available: 150000, budget: 384000);
      expect(quality.bitrate, 16000);
    });

    test('a link that carries what we send does not step down', () {
      final quality = CallNetworkQuality()
        ..sample(rtt: 0.1, available: 900000, budget: budget);
      expect(quality.bitrate, 32000);
    });

    test('a clear link climbs back with no loss figure from the other side',
        () {
      final quality = CallNetworkQuality()
        ..sample(rtt: 0.1, available: 200000, budget: budget);
      expect(quality.bitrate, lessThan(32000));
      for (var i = 0; i < 8; i++) {
        quality.sample(rtt: 0.1, available: 400000, budget: 184000);
      }
      expect(quality.bitrate, 32000);
    });

    test('right after climbing, a lagging estimate does not knock it down',
        () {
      final quality = CallNetworkQuality()
        ..sample(rtt: 0.1, available: 200000, budget: budget);
      for (var i = 0; i < 8; i++) {
        quality.sample(rtt: 0.1, available: 400000, budget: 184000);
      }
      expect(quality.bitrate, 32000);
      // The estimate still describes the old ceiling for a moment.
      quality.sample(rtt: 0.1, available: 400000, budget: budget);
      quality.sample(rtt: 0.1, available: 450000, budget: budget);
      expect(quality.bitrate, 32000, reason: 'two polls of grace');
      quality.sample(rtt: 0.1, available: 450000, budget: budget);
      expect(quality.bitrate, 24000, reason: 'then it is believed');
    });

    test('an estimate alone, with no round trip, cannot restore quality', () {
      final quality = CallNetworkQuality()
        ..sample(rtt: 0.1, available: 200000, budget: budget);
      final constrained = quality.bitrate;
      for (var i = 0; i < 12; i++) {
        quality.sample(available: 5000000, budget: budget);
      }
      expect(quality.bitrate, constrained);
    });
  });

  test('the picture steps down with the link and up to its ceiling', () {
    const good = 32000;
    const fair = 24000;
    const poor = 16000;
    final relayed = WebRtcCallMedia.videoLimits(good, relayed: true);
    expect(relayed.bitrate, WebRtcCallMedia.videoMaxBitrate);
    expect(relayed.scale, 1.0);
    // Direct: nothing crosses our server, so a good link gets more.
    final direct = WebRtcCallMedia.videoLimits(good, relayed: false);
    expect(direct.bitrate, greaterThan(relayed.bitrate));
    final reduced = WebRtcCallMedia.videoLimits(fair, relayed: true);
    final low = WebRtcCallMedia.videoLimits(poor, relayed: true);
    expect(reduced.bitrate, lessThan(relayed.bitrate));
    expect(low.bitrate, lessThan(reduced.bitrate));
    expect(low.fps, lessThan(reduced.fps));
    expect(low.scale, greaterThan(reduced.scale));
  });

  test('a weak link holds the size and lets the frames give', () {
    // 2026-12-11: holding 30 fps on the middle step sent 320x180. Only the
    // top step may trade size for frames.
    for (final relayed in [true, false]) {
      expect(
        WebRtcCallMedia.videoLimits(32000, relayed: relayed).keepSize,
        isFalse,
      );
      expect(
        WebRtcCallMedia.videoLimits(24000, relayed: relayed).keepSize,
        isTrue,
      );
      expect(
        WebRtcCallMedia.videoLimits(16000, relayed: relayed).keepSize,
        isTrue,
      );
    }
  });

  test('no step of the picture makes the encoder work harder than the top', () {
    // The encoder's cost is pixels a second; frames were raised on the lower
    // steps on the promise that this never exceeds a good link's 720p30.
    double work(({int bitrate, int fps, double scale, bool keepSize}) l) =>
        (1280 / l.scale) * (720 / l.scale) * l.fps;
    for (final relayed in [true, false]) {
      final top = work(WebRtcCallMedia.videoLimits(32000, relayed: relayed));
      for (final step in [24000, 16000]) {
        final limits = WebRtcCallMedia.videoLimits(step, relayed: relayed);
        expect(work(limits), lessThanOrEqualTo(top));
        expect(limits.fps, greaterThanOrEqualTo(20));
      }
    }
  });

  group('the picture pauses for the voice', () {
    test('only after trouble persists at the bottom step', () {
      final quality = CallNetworkQuality();
      // The first bad poll drops to the bottom; the picture still goes.
      quality.sample(loss: 0.12, rtt: 0.2);
      expect(quality.bitrate, CallNetworkQuality.bottom);
      expect(quality.pictureHeld, isFalse);
      quality.sample(loss: 0.12, rtt: 0.2);
      quality.sample(loss: 0.12, rtt: 0.2);
      expect(quality.pictureHeld, isFalse);
      quality.sample(loss: 0.12, rtt: 0.2);
      expect(quality.pictureHeld, isTrue);
    });

    test('a passing burst does not pause it', () {
      final quality = CallNetworkQuality();
      for (var i = 0; i < 6; i++) {
        quality.sample(loss: 0.12, rtt: 0.2);
        quality.sample(loss: 0.01, rtt: 0.1);
      }
      expect(quality.pictureHeld, isFalse);
    });

    test('a link short even of the bottom budget pauses it', () {
      final quality = CallNetworkQuality();
      for (var i = 0; i < 6; i++) {
        quality.sample(rtt: 0.1, available: 60000, budget: 192000);
      }
      expect(quality.bitrate, CallNetworkQuality.bottom);
      expect(quality.pictureHeld, isTrue);
    });

    test('comes back only when the ladder climbs, and stays until then', () {
      final quality = CallNetworkQuality();
      for (var i = 0; i < 5; i++) {
        quality.sample(loss: 0.12, rtt: 0.2);
      }
      expect(quality.pictureHeld, isTrue);
      // Healthy on the voice's budget alone, but not yet for long enough.
      for (var i = 0; i < 7; i++) {
        quality.sample(loss: 0, rtt: 0.1, available: 300000, budget: 32000);
        expect(quality.pictureHeld, isTrue);
      }
      quality.sample(loss: 0, rtt: 0.1, available: 300000, budget: 32000);
      expect(quality.bitrate, greaterThan(CallNetworkQuality.bottom));
      expect(quality.pictureHeld, isFalse);
    });
  });

  group('voice redundancy', () {
    const offer = 'v=0\r\n'
        's=-\r\n'
        'm=audio 9 UDP/TLS/RTP/SAVPF 111 63 9 0 8 13 110 126\r\n'
        'a=rtpmap:111 opus/48000/2\r\n'
        'a=rtpmap:63 red/48000/2\r\n'
        'a=fmtp:63 111/111\r\n'
        'm=video 9 UDP/TLS/RTP/SAVPF 96 97 98\r\n'
        'a=rtpmap:96 VP8/90000\r\n'
        'a=rtpmap:98 red/90000\r\n';

    test('goes first among the audio formats, the rest kept in order', () {
      final out = preferVoiceRedundancy(offer);
      expect(
        out,
        contains('m=audio 9 UDP/TLS/RTP/SAVPF 63 111 9 0 8 13 110 126\r\n'),
      );
      // The picture's line and every attribute are untouched.
      expect(out, contains('m=video 9 UDP/TLS/RTP/SAVPF 96 97 98\r\n'));
      expect(out.length, offer.length);
    });

    test('leaves an SDP without it, or already preferring it, as it was', () {
      final plain = offer.replaceAll('a=rtpmap:63 red/48000/2\r\n', '');
      expect(preferVoiceRedundancy(plain), plain);
      final once = preferVoiceRedundancy(offer);
      expect(preferVoiceRedundancy(once), once);
    });
  });

  group('the picture made in hardware', () {
    // The shape WebRTC offers: VP8 and VP9 first, two H.264 profiles later,
    // each with its retransmission format.
    const offer = 'v=0\r\n'
        'm=audio 9 UDP/TLS/RTP/SAVPF 111 63\r\n'
        'a=rtpmap:111 opus/48000/2\r\n'
        'm=video 9 UDP/TLS/RTP/SAVPF 96 97 98 99 100 101 102 103\r\n'
        'a=rtpmap:96 VP8/90000\r\n'
        'a=rtpmap:97 rtx/90000\r\n'
        'a=rtpmap:98 VP9/90000\r\n'
        'a=rtpmap:99 rtx/90000\r\n'
        'a=rtpmap:100 H264/90000\r\n'
        'a=fmtp:100 profile-level-id=640c1f;packetization-mode=1\r\n'
        'a=rtpmap:101 rtx/90000\r\n'
        'a=rtpmap:102 H264/90000\r\n'
        'a=fmtp:102 profile-level-id=42e01f;packetization-mode=1\r\n'
        'a=rtpmap:103 rtx/90000\r\n';

    test('H.264 goes first, in WebRTC order, the rest kept as it was', () {
      final out = preferHardwarePicture(offer);
      expect(
        out,
        contains('m=video 9 UDP/TLS/RTP/SAVPF 100 102 96 97 98 99 101 103\r\n'),
      );
      expect(out, contains('m=audio 9 UDP/TLS/RTP/SAVPF 111 63\r\n'));
      expect(out.length, offer.length);
    });

    test('a phone with no H.264 encoder, or an SDP already preferring it, '
        'is left alone', () {
      final noChip = offer
          .replaceAll(RegExp(r'a=rtpmap:10[02] H264/90000\r\n'), '')
          .replaceAll(RegExp(r'a=fmtp:10[02] [^\r]*\r\n'), '');
      expect(preferHardwarePicture(noChip), noChip);
      final once = preferHardwarePicture(offer);
      expect(preferHardwarePicture(once), once);
    });

    test('goes with the voice redundancy without touching it', () {
      const both = 'v=0\r\n'
          'm=audio 9 UDP/TLS/RTP/SAVPF 111 63\r\n'
          'a=rtpmap:111 opus/48000/2\r\n'
          'a=rtpmap:63 red/48000/2\r\n'
          'm=video 9 UDP/TLS/RTP/SAVPF 96 100\r\n'
          'a=rtpmap:96 VP8/90000\r\n'
          'a=rtpmap:100 H264/90000\r\n';
      final out = preferHardwarePicture(preferVoiceRedundancy(both));
      expect(out, contains('m=audio 9 UDP/TLS/RTP/SAVPF 63 111\r\n'));
      expect(out, contains('m=video 9 UDP/TLS/RTP/SAVPF 100 96\r\n'));
    });
  });
}
