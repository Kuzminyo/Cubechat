import 'dart:convert';
import 'dart:typed_data';

/// Packs a cubechat [Frame] (the exact bytes the BLE mesh carries) into the
/// `content` field of a Nostr event, and back.
///
/// Design: Nostr is used purely as an **internet-side store-and-forward pipe
/// for cubechat's own encrypted frames** — not as a general Nostr client. The
/// frame is already end-to-end encrypted (SealedBox / X3DH) and signed
/// (SignedPayload), so the relay never sees plaintext. This codec only needs
/// to make the payload self-identifying so that:
///
///   * a cubechat peer sharing a public relay with unrelated Nostr traffic can
///     cheaply skip events that aren't ours, and
///   * a future wire-format bump is detectable (the scheme tag carries a
///     version).
///
/// Content format: `"cc1:" + base64(frameBytes)`.
///
/// or `"cc2:" + base64(SealedBox(frameBytes, recipient's X25519 key))`.
///
/// `cc1` is the frame as it is, and whoever reads it reads the sender's
/// identity key and routing id. `cc2` (2026-12-30) is the same frame sealed to
/// its recipient, so a relay reads neither — see `relay_wrap.dart`. A build
/// before that date skips `cc2` as foreign traffic, silently, so it goes only
/// to a contact who has said their devices open it. Every build goes on
/// reading `cc1`.
class NostrFrameCodec {
  NostrFrameCodec._();

  /// Scheme + version prefix of a frame sent as it is.
  static const String scheme = 'cc1:';

  /// Scheme + version prefix of a frame sealed to its recipient.
  static const String sealedScheme = 'cc2:';

  /// Wrap a [SealedBox] holding a frame into event content.
  static String encodeSealed(Uint8List sealed) =>
      '$sealedScheme${base64.encode(sealed)}';

  /// The sealed box in [content], or null when it is not one.
  static Uint8List? decodeSealed(String content) =>
      _decode(content, sealedScheme);

  /// Wrap raw [frameBytes] into event content.
  static String encodeContent(Uint8List frameBytes) {
    return '$scheme${base64.encode(frameBytes)}';
  }

  /// Recover the frame bytes from event [content]. Returns null when the
  /// content is not a cubechat frame (wrong/missing scheme) or the base64 is
  /// malformed — callers treat null as "not for us, skip it" rather than an
  /// error, since a shared relay carries all kinds of traffic.
  static Uint8List? decodeContent(String content) => _decode(content, scheme);

  static Uint8List? _decode(String content, String prefix) {
    if (!content.startsWith(prefix)) return null;
    final b64 = content.substring(prefix.length);
    try {
      return base64.decode(b64);
    } on FormatException {
      return null;
    }
  }
}
