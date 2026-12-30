import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../util/cost_meter.dart';
import '../../util/debug_log.dart';
import '../tor/internet_road.dart';
import 'link_quality.dart';
import 'nostr_event.dart';
import 'nostr_relay_protocol.dart';
import 'nostr_transport.dart';

/// Connection state of one relay, surfaced to the settings UI.
enum RelayState { idle, connecting, connected, failed }

/// A [NostrRelayClient] over real `wss://` sockets — the thin transport wrapper
/// [NostrRelayProtocol] was written to sit under.
///
/// A pool: every configured relay gets its own socket, and the pool as a whole
/// behaves like one relay. An outbound event is published to *every* connected
/// relay (relays don't gossip, so redundancy is the only delivery guarantee we
/// get); inbound events from all relays are merged into a single stream, gated
/// on [NostrRelayProtocol.verifyInboundEvent] and de-duplicated by event id, so
/// the same event arriving from three relays surfaces once.
///
/// A public relay is untrusted: it can drop, replay, re-order, or invent
/// events. Signature verification here is the first gate; the frame inside is
/// separately end-to-end encrypted and signed, and [MessagingService]'s dedup +
/// replay window is the second. This class must therefore never be the thing
/// that decides a frame is authentic — it only decides it is *well-formed*.
class WebSocketNostrRelayClient implements NostrRelayClient {
  /// [connect] is the socket factory; production leaves it null and gets
  /// [WebSocketChannel.connect]. Tests inject an in-process channel so the
  /// whole pool (REQ, publish, verification, dedup, reconnect) runs without a
  /// network.
  WebSocketNostrRelayClient({
    required List<String> relayUrls,
    NostrEventSigner? authSigner,
    Future<bool> Function(NostrEvent)? verifyInbound,
    List<String> conversationRelayUrls = const <String>[],
    List<String> mediaRelayUrls = const <String>[],
    String? mediaPrimaryUrl,
    List<String> locationRelayUrls = const <String>[],
    bool subscribeToMedia = true,
    WebSocketChannel Function(Uri)? connect,
    int? sinceSeconds,
    void Function(int seconds)? onWatermark,
    int? mediaSinceSeconds,
    void Function(int seconds)? onMediaWatermark,
    Iterable<String>? seenIds,
    void Function(List<String> ids)? onSeenIds,
    Duration? publishAckTimeout,
    Duration? probeTimeout,
    Duration? connectTimeout,
    LinkQualityMeter? linkQuality,
    this.anchorUrl,
    List<String> pushWatchedUrls = const <String>[],
    WebSocketNostrRelayClient Function(LinkQualityMeter meter)? outbox,
  })  :_pushWatched = Set.unmodifiable(pushWatchedUrls),
        _linkQuality = linkQuality ?? LinkQualityMeter(),
        _ownsLinkQuality = linkQuality == null,
        _authSigner = authSigner,
        _probeTimeout = probeTimeout ?? defaultProbeTimeout,
        _connectTimeout = connectTimeout ?? defaultConnectTimeout,
        _mediaSubscriptionsEnabled = subscribeToMedia,
        _mediaOnlyUrls = mediaRelayUrls.toSet().difference(<String>{
          ...relayUrls,
          ...conversationRelayUrls,
          ...locationRelayUrls,
        }),
        _verifyInbound = verifyInbound ?? _verifyOffThread,
        _urls = List.unmodifiable(
          <String>{
            ...relayUrls,
            ...conversationRelayUrls,
            ...mediaRelayUrls,
            ...locationRelayUrls,
          }.toList(),
        ),
        // Conversation had no lane of its own, and a lane that is not
        // configured means "every open relay" — so every text, receipt and
        // presence beacon was written to all eight sockets, media and map
        // included. A field log from 2026-09-16 had 192 beacons in 19 minutes
        // each written eight times, and all 54 `rate limited` refusals in it
        // came from `nostr.oxtr.dev`: a media relay, refusing traffic it was
        // never meant to carry. Empty still means the old behaviour.
        _lanes = Map.unmodifiable(<RelayLane, Set<String>>{
          if (conversationRelayUrls.isNotEmpty)
            RelayLane.conversation: conversationRelayUrls.toSet(),
          RelayLane.media: mediaRelayUrls.toSet(),
          RelayLane.location: locationRelayUrls.toSet(),
        }),
        _lanePrimary = Map.unmodifiable(<RelayLane, String>{
          if (mediaPrimaryUrl != null &&
              mediaRelayUrls.contains(mediaPrimaryUrl))
            RelayLane.media: mediaPrimaryUrl,
        }),
        // No conversation lane means conversation goes to every relay the
        // caller named — see [_lanes] — so those are the ones it can keep.
        _conversationUrls = List.unmodifiable(
          <String>{
            ...(conversationRelayUrls.isNotEmpty
                ? conversationRelayUrls
                : relayUrls),
          }.toList(),
        ),
        _connect = connect ??
            ((uri) => InternetRoad.instance.open(uri, circuit: Circuit.inbox)),
        _watermark = sinceSeconds,
        _onWatermark = onWatermark,
        // Seeded from the pool's own mark the first time. With nothing
        // stored the media relays were asked with no `since` at all — the
        // first launch of the build that split the lanes would have pulled
        // every event the two public media relays still hold for us, weeks of
        // old chunks, on whatever network the phone happened to be on.
        _mediaWatermark = mediaSinceSeconds ?? sinceSeconds,
        _onMediaWatermark = onMediaWatermark,
        _onSeenIds = onSeenIds,
        _publishAckTimeout = publishAckTimeout ?? defaultPublishAckTimeout {
    for (final url in _urls) {
      _states[url] = RelayState.idle;
    }
    if (seenIds != null) _seenIds.addAll(seenIds);
    _slowSub = _linkQuality.changes.listen(_applySlowMode);
    final out = _outbox = outbox?.call(_linkQuality);
    _outboxSub = out?.stateChanges.listen((_) {
      if (!_stateController.isClosed) _stateController.add(states);
    });
  }

  /// A second pool that carries what we write to others, over connections of
  /// its own. Null unless Tor is on.
  ///
  /// Our mail is read under our own key: relays ask for proof of it before
  /// handing over kind 1059 (NIP-42). Whatever goes out on that same socket is
  /// then ours as well, whoever signed it — the throwaway key and the hidden
  /// sender of a gift wrap say nothing to a relay that watched it arrive. The
  /// outbox proves no key, asks for no mail and goes by another circuit
  /// ([Circuit.outbox]), so what the relay sees there is a stranger.
  ///
  /// What it does not hide is time. A relay's owner can still notice that two
  /// connections open and close together, or that an answer follows a message
  /// by a second.
  ///
  /// Without Tor there is no point: both connections would come from the same
  /// address, and cost twice the sockets.
  late final WebSocketNostrRelayClient? _outbox;
  StreamSubscription<Map<String, RelayState>>? _outboxSub;

  /// Longest gap between reconnect attempts. Backoff doubles from 2 s up to
  /// this, so a relay that's down doesn't spin the radio.
  static const Duration _maxBackoff = Duration(minutes: 2);
  static const Duration _initialBackoff = Duration(seconds: 2);

  /// How far back before the watermark a REQ still asks. Relays index on the
  /// *sender's* `created_at`, so a sender whose clock trails ours can stamp an
  /// event below a watermark we already advanced past; the overlap keeps that
  /// message from being skipped. Re-downloading a few minutes of backlog is
  /// cheap and harmless — the message store dedups on wireId.
  static const Duration _sinceSlack = Duration(minutes: 10);

  /// Cap on remembered event ids for cross-relay de-duplication. Ids are 32 B
  /// of hex; a few thousand is nothing and covers any realistic burst.
  static const int _seenCapacity = 2048;

  final List<String> _urls;

  /// How fast the relays have been answering — what every wait below is
  /// stretched by. Built here when nobody hands one in, and then disposed
  /// with the pool; an injected one belongs to whoever injected it.
  final LinkQualityMeter _linkQuality;
  final bool _ownsLinkQuality;

  /// Our own relay, the conversation socket a slow link always keeps — the
  /// meeting point every build with lanes listens on, and for a peer with an
  /// edited relay list the only relay we share. See [_slowKeep].
  final String? anchorUrl;

  /// The public relays the push service watches for the doorbell — see
  /// `RelaySettings.pushWatchedUrls`. A slow link keeps one of these as its
  /// public conversation relay when it can; see [_chooseSlowKeep].
  final Set<String> _pushWatched;

  /// Where conversation traffic goes, in the caller's order.
  final List<String> _conversationUrls;

  /// The only relays with a socket while the link is slow; null otherwise.
  ///
  /// The default lists open nine sockets — four conversation relays (three
  /// public and ours), three media, two location — and on EDGE they share one
  /// uplink of a few KB/s: every REQ, every probe, every reconnect handshake
  /// and every copy of a publish queues behind the others. What a slow link
  /// keeps is the least that still delivers:
  ///
  /// - ours ([anchorUrl]), always. Still connecting counts — on a cold start
  ///   over EDGE every socket handshakes at once, the second past 5 s makes
  ///   the link slow, and ours is usually still mid-handshake. Judged by
  ///   "open right now" it was closed for the whole slow spell, which on EDGE
  ///   can be all day. Down, it reconnects on its own backoff;
  /// - one public conversation relay beside it, because a peer on an older
  ///   build may not listen on ours — one the push service watches when there
  ///   is one ([_pushWatched]), or the doorbell stops ringing; the fastest
  ///   measured only among equals;
  /// - a second public one only while ours is [RelayState.failed], so text
  ///   never loses its road — chosen again whenever ours fails or comes back;
  /// - our media relay, so a file keeps the one road its chunks take anyway.
  ///
  /// Location and the public media fallbacks wait for the link to recover. A
  /// map beacon is sent again every 45 s; missing a few of them is the price
  /// of the text getting through.
  Set<String>? _slowKeep;

  StreamSubscription<bool>? _slowSub;

  /// True while the relays are answering like EDGE — see [LinkQualityMeter].
  bool get isSlow => _linkQuality.isSlow;

  /// Emits only when [isSlow] changes.
  Stream<bool> get slowChanges => _linkQuality.changes;

  /// One line for the debug log: the median `OK` and the last connect time.
  String describeLink() => _linkQuality.describe();

  final NostrEventSigner? _authSigner;
  final Future<bool> Function(NostrEvent) _verifyInbound;
  Future<void> _verificationTail = Future<void>.value();

  // The 2026-09-09 circle log measured 204 ms of UI-isolate signature work
  // for 54 chunks in 5 s. Move that arithmetic off UI on Android/iOS, with
  // only one worker per pool so a backlog cannot create dozens of isolates.
  static Future<bool> _verifyOffThread(NostrEvent event) => compute(
        NostrRelayProtocol.verifyInboundEvent,
        event,
        debugLabel: 'nostr-verify',
      );

  /// Relays kept for a lane. See [RelayLane].
  final Map<RelayLane, Set<String>> _lanes;

  /// The relay a lane writes to *alone* while it is taking events, before the
  /// rest of the lane is used at all. Only the media lane has one: ours.
  ///
  /// The media lane wrote every chunk to all three of its relays. The publish
  /// settles on the first `OK`, so that looked free, but the other two writes
  /// were already in their sockets' buffers and went out anyway — on a phone
  /// uplink the next chunk queued behind the last one's copies, and a circle
  /// (~80 chunks of ~87 KB) was uploaded three times over: ~15 MB to deliver
  /// 5. perf-triage carried it as an open item ("the radio uploads it twice")
  /// since 1106. Every build since 1094 subscribes to `/media`, so one copy
  /// there is delivery; the public two are now the fallback, not the default.
  final Map<RelayLane, String> _lanePrimary;

  /// How long the media lane leaves its own relay out after it failed to take
  /// a chunk. A silent relay costs [defaultPublishAckTimeout] per attempt, and
  /// paying that on every chunk of a transfer is the stall this exists to
  /// avoid; a minute later it is tried first again.
  static const Duration primaryMissPause = Duration(seconds: 60);

  /// Media-only sockets stay available for outbound uploads, but their inbox
  /// subscription can be paused on cellular data. Shared sockets are excluded
  /// so a media preference can never silence text or location traffic.
  final Set<String> _mediaOnlyUrls;
  bool _mediaSubscriptionsEnabled;

  final WebSocketChannel Function(Uri) _connect;

  /// Longest an upgrade may take before it counts as failed. Generous next to
  /// a real handshake — a slow relay answers in a second or two, EDGE in
  /// 3-8 s — and short next to the OS giving up on a connect that will never
  /// complete. Running out of it is also a measurement: see
  /// [LinkQualityMeter.recordConnectTimeout].
  static const Duration defaultConnectTimeout = Duration(seconds: 15);

  final Duration _connectTimeout;

  /// Unix seconds of the newest event we've accepted, pool-wide. Sent as the
  /// REQ `since` (minus [_sinceSlack]) so neither a reconnect nor a fresh app
  /// launch re-downloads the whole backlog a relay is holding for us. Seeded
  /// from the persisted value by the caller; every advance is reported through
  /// [_onWatermark] so it can be persisted again.
  int? _watermark;
  final void Function(int seconds)? _onWatermark;
  int? _mediaWatermark;
  final void Function(int seconds)? _onMediaWatermark;

  final _conns = <String, _RelayConnection>{};
  final _states = <String, RelayState>{};
  final _stateController =
      StreamController<Map<String, RelayState>>.broadcast();

  /// Inbound events, merged across relays. Created on the first [subscribe].
  StreamController<NostrEvent>? _inbound;
  String? _subscribedTo;

  /// Event ids already emitted, so N relays delivering one event yield one
  /// frame. Insertion-ordered; oldest evicted past [_seenCapacity].
  ///
  /// Seeded from disk and written back, because the same set answers a second
  /// question the moment it survives a restart: the REQ deliberately asks for
  /// ten minutes *before* the watermark, and everything in that overlap used
  /// to be decrypted, reassembled and hashed again on every launch before the
  /// message store recognised it. A shipped log had 1.43 MB — 61% of a
  /// launch's inbound media — arriving, being fully rebuilt, and being thrown
  /// away. The gate that reads this set sits above verification, so carrying
  /// it across a restart skips all of that rather than some of it.
  final _seenIds = <String>{};

  final void Function(List<String> ids)? _onSeenIds;

  /// Coalesces the write-back. A relay backlog arrives in a burst and the set
  /// is a hundred-odd kilobytes; persisting per event would spend more than
  /// the duplicates cost.
  static const Duration _seenFlushDelay = Duration(seconds: 5);
  Timer? _seenFlush;

  bool _disposed = false;

  /// Per-relay connection state, for the settings screen. With an [_outbox] a
  /// relay is only as well as the worse of its two connections.
  Map<String, RelayState> get states {
    final out = _outbox?._states;
    if (out == null) return Map.unmodifiable(_states);
    RelayState worse(RelayState a, RelayState? b) {
      if (b == null || a == b) return a;
      for (final s in const [
        RelayState.failed,
        RelayState.connecting,
        RelayState.idle,
      ]) {
        if (a == s || b == s) return s;
      }
      return a;
    }

    return Map.unmodifiable({
      for (final e in _states.entries) e.key: worse(e.value, out[e.key]),
    });
  }

  /// Fires whenever any relay's state changes.
  Stream<Map<String, RelayState>> get stateChanges => _stateController.stream;

  /// True once at least one relay socket is up — one that can be written to,
  /// which is what everybody asking wants to know.
  bool get isConnected =>
      (_outbox ?? this)._states.values.any((s) => s == RelayState.connected);

  /// Open every configured relay. Returns immediately; sockets come up in the
  /// background and [stateChanges] reports progress.
  ///
  /// While the link is slow only [_slowKeep] is opened; leaving slow mode
  /// calls this again for the rest.
  void start() {
    if (_disposed) return;
    _outbox?.start();
    if (_linkQuality.isSlow && _slowKeep == null) {
      // A meter that was already slow when this pool was built.
      _slowKeep = _chooseSlowKeep();
    }
    final keep = _slowKeep;
    for (final url in _urls) {
      if (_conns.containsKey(url)) continue;
      if (keep != null && !keep.contains(url)) continue;
      final conn = _RelayConnection(url, this);
      _conns[url] = conn;
      unawaited(conn.open());
    }
  }

  /// Enable or pause inbox subscriptions on relays used only for media.
  ///
  /// Connections remain open because sending a photo over cellular must still
  /// work. Pausing only sends CLOSE for our inbox REQ; enabling sends it again,
  /// which lets the relay deliver the retained backlog.
  void setMediaSubscriptions(bool enabled) {
    if (_disposed || _mediaSubscriptionsEnabled == enabled) return;
    _mediaSubscriptionsEnabled = enabled;
    for (final entry in _conns.entries) {
      if (!_mediaOnlyUrls.contains(entry.key)) continue;
      if (enabled) {
        entry.value.sendReqIfOpen();
      } else {
        entry.value.closeSubscriptionIfOpen();
      }
    }
    DebugLog.instance.log(
      'NOSTR',
      enabled ? 'media inbox resumed' : 'media inbox paused on cellular data',
    );
  }

  /// False while the media-only relays are held back on a metered network.
  bool get mediaSubscriptionsEnabled => _mediaSubscriptionsEnabled;

  bool _shouldSubscribe(String url) =>
      _mediaSubscriptionsEnabled || !_mediaOnlyUrls.contains(url);

  /// Reconnect every relay that is down, right now.
  ///
  /// The backoff exists for a phone with no network: it grows to two minutes so
  /// a dead connection is not retried every second all day. That is exactly
  /// wrong for the moment somebody opens the app again.
  ///
  /// iOS is where this hurt. Android keeps the process — and its sockets —
  /// alive under the foreground service, so a relay that was up stays up. iOS
  /// suspends the app and tears the socket down, so every return to the
  /// foreground started with every relay disconnected and a backoff that had
  /// been doubling while the phone was asleep. Nothing asked them to try again,
  /// so the app sat there for up to two minutes with no internet transport at
  /// all: messages did not arrive, receipts did not go back, and anything
  /// between an iPhone and an Android took however long the timer happened to
  /// have left. Coming back to the app is the strongest possible signal that
  /// the network is worth another try.
  ///
  /// And a relay that *looks* up is asked whether it still is — see
  /// [_RelayConnection.probe]. The paragraph above was half the story: iOS
  /// does not always tear the socket down. A shipped iPhone log had every one
  /// of eight sockets still "connected" after the phone came back, taking every
  /// write and answering none, for three and a half minutes. Two calls to an
  /// Android rang nowhere and two texts sat in the queue, while this method
  /// skipped all eight because they were up.
  void wake() {
    if (_disposed) return;
    // start() first, so a relay added while we were away gets a connection at
    // all rather than only the existing ones being poked. On a slow link that
    // is only [_slowKeep]: the rest have no connection here to wake.
    start();
    _outbox?.wake();
    for (final conn in _conns.values) {
      conn.wake();
    }
  }

  /// Close every socket outside [_slowKeep] when the link turns slow; open
  /// them all again when it recovers.
  ///
  /// Closed on purpose, which is not a failure: no backoff, no reconnect
  /// timer, no silence for the meter, and the relay shows idle rather than
  /// failed. The connection is dropped from the pool, so neither [start],
  /// [wake] nor a retry timer can bring it back while the link is slow. On the
  /// way out [start] opens it fresh, and its REQ asks from the watermark less
  /// [_sinceSlack] — which is not "from where this relay left off". The
  /// watermark is pool-wide, and the sockets kept through the slow spell go on
  /// advancing it, so a reopened relay is asked for the last ten minutes or so
  /// of the spell, not all of it. An event that reached only let-go relays
  /// before that is never fetched. In practice that is a peer on a build from
  /// before the meeting point whose relay list misses the public one we kept:
  /// narrow, but not nothing.
  void _applySlowMode(bool slow) {
    if (_disposed) return;
    if (!slow) {
      if (_slowKeep == null) return;
      _slowKeep = null;
      DebugLog.instance.log(
        'NOSTR',
        'link fast again (${describeLink()}) — reopening every relay',
      );
      start();
      return;
    }
    final keep = _slowKeep = _chooseSlowKeep();
    DebugLog.instance.log(
      'NOSTR',
      'link slow (${describeLink()}) — keeping ${keep.join(', ')} '
          'until it recovers',
    );
    _enforceSlowKeep(keep);
  }

  /// Our relay failed or came back while the link is slow: the second public
  /// relay that stands in for it is opened, or let go. See [_slowKeep].
  void _rechooseSlowKeep() {
    final before = _slowKeep;
    if (_disposed || before == null) return;
    final keep = _chooseSlowKeep();
    if (setEquals(before, keep)) return;
    _slowKeep = keep;
    DebugLog.instance.log(
      'NOSTR',
      '$anchorUrl ${_states[anchorUrl]?.name} on a slow link — now keeping '
          '${keep.join(', ')}',
    );
    _enforceSlowKeep(keep);
  }

  /// Let go of every connection outside [keep], and open any in it that has
  /// none yet.
  void _enforceSlowKeep(Set<String> keep) {
    for (final url in _conns.keys.where((u) => !keep.contains(u)).toList()) {
      _letGo(url);
    }
    start();
  }

  void _letGo(String url) {
    final conn = _conns.remove(url);
    if (conn == null) return;
    unawaited(conn.close());
    _forgetOwed(url);
    // A write still waiting on this socket will never hear from it, and that
    // is our doing, not the link's: it stops waiting for it at once.
    for (final pending in _pending.values.toList()) {
      pending.letGo(url);
    }
  }

  /// See [_slowKeep]. Never empty while any relay is configured: if the rule
  /// finds nothing to keep, everything is kept, because no socket at all is
  /// worse than too many.
  Set<String> _chooseSlowKeep() {
    bool isOpen(String url) => _conns[url]?.isOpen ?? false;
    final anchor = anchorUrl;
    final keepAnchor = anchor != null && _conversationUrls.contains(anchor);
    final anchorUp = keepAnchor && _states[anchor] != RelayState.failed;
    final public = _conversationUrls.where((u) => u != anchor).toList();
    final wanted = anchorUp ? 1 : 2;
    final picked = <String>[];
    final before = _slowKeep ?? const <String>{};
    // The relays the push service watches come first, whatever is faster: the
    // doorbell rings only for events on those (see `nostr_transport.dart`
    // above `wakesPeer`), so a slow phone keeping nostr.mom beside ours sent
    // every text and call invite where nothing watched — delivered ticks, no
    // notification, a call that does not ring a sleeping iPhone. Costs, when
    // wrong, a public relay a few hundred milliseconds slower than the best.
    final watched = public.where(_pushWatched.contains).toList();
    // Within each tier open ones first, then — if too few are up — ones that
    // are down: a relay reconnecting is still a road, and keeping none would
    // leave peers on older builds with no way to hear us. One already kept is
    // kept again before the fastest is measured afresh, so a re-pick when ours
    // fails or comes back does not swap the public relay for a new handshake.
    for (final pool in [
      watched.where(isOpen).toList(),
      watched,
      public.where(isOpen).toList(),
      public,
    ]) {
      final rest = pool.where((u) => !picked.contains(u)).toList();
      while (picked.length < wanted && rest.isNotEmpty) {
        final kept = rest.where(before.contains).toList();
        final among = kept.isNotEmpty ? kept : rest;
        final next = _linkQuality.fastestOf(among) ?? among.first;
        picked.add(next);
        rest.remove(next);
      }
    }
    final mediaPrimary = _lanePrimary[RelayLane.media];
    final keep = <String>{
      if (keepAnchor) anchor,
      ...picked,
      if (mediaPrimary != null) mediaPrimary,
    };
    return keep.isEmpty ? _urls.toSet() : keep;
  }

  /// How long a socket that looks open has to answer a probe before it is
  /// taken for dead and opened again.
  ///
  /// A live relay answers a REQ with its `EOSE` in a round trip — a few
  /// hundred milliseconds on a mobile link. Two seconds leaves room for a slow
  /// one, and a wrong verdict costs one reconnect, not a message.
  ///
  /// It is a floor now, not the wait itself: [_currentProbeTimeout] stretches
  /// it by what [_linkQuality] has measured. On EDGE a round trip is already
  /// 0.5-1 s before queueing behind an upload, so a live socket answered past
  /// 2 s, was torn down, and its replacement paid a fresh TLS handshake over
  /// the same link — then went quiet the same way: silence, probe, reopen, in
  /// a loop. The "wrong verdict costs one reconnect" above is only true when
  /// the verdict is rare. On a good link nothing has stretched, and this is
  /// still the whole wait.
  static const Duration defaultProbeTimeout = Duration(seconds: 2);

  final Duration _probeTimeout;

  Duration get _currentProbeTimeout =>
      _linkQuality.probeTimeout(floor: _probeTimeout);

  /// How long a publish waits for a socket reopened after a failed probe
  /// before it sends again without it.
  static const Duration _reopenWait = Duration(seconds: 3);

  /// How long to wait for relays to answer an `EVENT` before giving up on the
  /// stragglers.
  ///
  /// Long enough that a healthy relay on a slow link still counts, short enough
  /// that a send never visibly hangs behind one that has gone quiet. Silence is
  /// reported as silence rather than as refusal — the event has most likely
  /// been stored, we just did not hear so.
  ///
  /// A floor now, not a ceiling: the wait is
  /// [LinkQualityMeter.ackTimeout] over this, about four times the median
  /// `OK` once any has been measured. On EDGE the median sits past 2 s on its
  /// own (0.5-1 s a round trip, plus queueing behind whatever else is on the
  /// uplink), so a fixed 2 s called most healthy publishes silent and sent
  /// each into the probe-and-reopen loop described at [defaultProbeTimeout].
  /// Where relays answer in a few hundred milliseconds, the stretch stays
  /// under this and 2 s is still the wait.
  static const Duration defaultPublishAckTimeout = Duration(seconds: 2);

  final Duration _publishAckTimeout;

  /// Publishes still waiting for their `OK`, keyed by event id.
  final Map<String, _PendingPublish> _pending = {};

  /// Publishes that ran out of time recently, by event id: each relay that
  /// still owes an answer, and when *that* relay was written to.
  ///
  /// A late `OK` is still the best measurement there is. Dropped, the meter
  /// would only ever see the answers that beat the deadline, so on EDGE the
  /// median could never climb past the wait it is meant to stretch — the
  /// slower the link, the less of it got measured.
  ///
  /// Per relay, because one id goes out more than once: the media lane writes
  /// to our relay alone and then to the rest, and a silent publish is sent
  /// again after the probe. Timed against the later write, our relay's 2.4 s
  /// answer would have been recorded as 0.4 s; and re-registering the id
  /// replaced the earlier relays' entries, losing their late answers outright.
  final Map<String, Map<String, DateTime>> _timedOut = {};

  /// Room for a run of file chunks timing out back to back; the oldest is
  /// forgotten first, and an `OK` that arrives after that has stopped being a
  /// timing worth waiting by.
  static const int _timedOutCapacity = 64;

  @override
  Future<PublishReceipt> publish(
    NostrEvent event, {
    RelayLane lane = RelayLane.conversation,
  }) async {
    if (_disposed) throw StateError('relay client disposed');
    final out = _outbox;
    if (out != null) {
      // What goes to our own key — the copy for our other devices — goes the
      // way our key is known already. On the outbox it would be the one
      // address that stranger writes to after every message, and that gives
      // the stranger away.
      final toOurselves = _subscribedTo != null &&
          event.firstTagValue(kRecipientTag) == _subscribedTo;
      if (!toOurselves) return out.publish(event, lane: lane);
    }
    final open = _conns.values.where((c) => c.isOpen).toList();
    // The lane's relays, if any of them are up; otherwise the whole pool.
    //
    // Falling back is the important half: a lane relay that is down has to
    // cost a slower transfer, never a lost message. With no lane configured —
    // an older setting, or a user-edited list — this is every relay, exactly
    // as it was before lanes existed.
    final wanted = _lanes[lane] ?? const <String>{};
    final preferred = wanted.isEmpty
        ? const <_RelayConnection>[]
        : open.where((c) => wanted.contains(c.url)).toList();
    final inLane = preferred.isNotEmpty ? preferred : open;
    if (inLane.isEmpty) {
      throw StateError('no relay connected (${_urls.length} configured)');
    }
    // Leave out a relay that has just told us to slow down, while another in
    // the lane can carry this. Writing to it again is what it asked us not to
    // do, and it answers by refusing — the same 2026-09-16 log had one relay
    // refuse 54 times in 19 minutes, each refusal a write the radio paid for.
    // Never at the price of the event: if every relay here is pausing, it
    // goes to all of them anyway.
    final now = DateTime.now();
    final willing = inLane.where((c) => !_isPausing(c.url, now)).toList();
    var targets = willing.isNotEmpty ? willing : inLane;
    final everyTarget = targets;
    final id = event.id;
    final payload = NostrRelayProtocol.event(event);
    // Our own relay first, and alone — see [_lanePrimary]. Anything short of
    // an acceptance (a refusal, or silence until the ack deadline) sends the
    // same event to the rest of the lane at once and leaves ours out for
    // [primaryMissPause], so a relay that is down costs one chunk a delay,
    // not every chunk.
    PublishReceipt? receipt;
    var primaryRefused = false;
    final primaryUrl = _lanePrimary[lane];
    if (primaryUrl != null && id != null) {
      final primary = targets.where((c) => c.url == primaryUrl).firstOrNull;
      final rest = targets.where((c) => c.url != primaryUrl).toList();
      if (primary != null && rest.isNotEmpty) {
        final first = await _publishTo([primary], id, payload, lane);
        if (first.accepted > 0) {
          receipt = first;
        } else {
          primaryRefused = first.rejected > 0;
          final already = _isPausing(primaryUrl, DateTime.now());
          _pausedUntil[primaryUrl] = DateTime.now().add(primaryMissPause);
          if (!already) {
            DebugLog.instance.log(
              'NOSTR',
              '$primaryUrl did not take ${id.substring(0, 8)} ($first) — '
                  'the rest of the lane carries it for '
                  '${primaryMissPause.inSeconds} s',
            );
          }
          targets = rest;
        }
      }
    }
    receipt ??= await _publishTo(targets, id, payload, lane);

    // Slow mode closed every socket this went to while it waited (see
    // [_letGo]). Nobody was there to answer, which says nothing about the
    // link: no probe of sockets we closed ourselves, and no silence.
    final allLetGo = everyTarget.every((c) => !identical(_conns[c.url], c));

    // Nobody answered at all: find out whether anybody is there.
    //
    // One relay being slow is ordinary, and the publish already settles on the
    // first `OK` without waiting for it. Every relay quiet at once is the
    // pattern of sockets that died without saying so — the phone asleep, a
    // network switch — and a shipped iPhone log had exactly that for three and
    // a half minutes: every write taken, none answered, nothing reconnecting,
    // because nothing had closed. Two calls rang nowhere and two texts stayed
    // queued in that window.
    //
    // So each socket is probed, the dead ones are opened again, and the same
    // event goes out once more over whatever answered. Sending twice is safe:
    // a relay answers a duplicate id with `OK`, and the frame inside carries a
    // msgId the recipient already dedups on. Waiting costs the sender a few
    // seconds; not sending costs the message.
    //
    // On a slow link quiet is not dead, so the probe waits as long as the
    // measured link needs (see [defaultProbeTimeout]) rather than calling a
    // crawling socket dead and paying a new TLS handshake to replace it. A
    // socket that misses even the stretched probe is reopened as before.
    if (id != null &&
        receipt.accepted == 0 &&
        receipt.rejected == 0 &&
        !allLetGo) {
      final before = targets.length;
      final probeTimeout = _currentProbeTimeout;
      final alive = await Future.wait([
        for (final c in targets) c.probe(timeout: probeTimeout),
      ]);
      final revived = alive.where((a) => !a).length;
      if (revived > 0 && !_disposed) {
        DebugLog.instance.log(
          'NOSTR',
          'no answer from $before relay(s) — $revived did not answer a probe '
              'either, reopened; sending ${id.substring(0, 8)} again',
        );
        await Future.wait([
          for (final c in targets) c.whenOpen(_reopenWait),
        ]);
        final reopened = _conns.values.where((c) => c.isOpen).toList();
        final again = wanted.isEmpty
            ? reopened
            : reopened.where((c) => wanted.contains(c.url)).toList();
        final retargets = again.isNotEmpty ? again : reopened;
        if (retargets.isNotEmpty && !_disposed) {
          receipt = await _publishTo(retargets, id, payload, lane);
        }
      }
    }

    // One silence per publish nobody answered — after every write it got
    // (ours alone, the rest of the lane, the resend after the probe), never
    // one per quiet relay. The meter calls the link slow on two in a row, and
    // counting relays would have let one publish to three quiet relays do
    // that alone. A refusal is an answer, so it is not a silence either.
    if (id != null &&
        receipt.accepted == 0 &&
        receipt.rejected == 0 &&
        !primaryRefused &&
        !allLetGo &&
        !_disposed) {
      _linkQuality.recordSilence(targets.first.url);
    }

    // A map beacon that landed is summed up once per round by
    // `MapPresenceController` instead. Per event it was a line per friend per
    // round, and a 75-minute log from 2026-10-16 was 70% map beacons — 47
    // rounds to 5 friends at 15 lines each — with not one chat message left in
    // the window to measure the "slow to send" report by. A beacon that did not
    // land still says so here.
    //
    // A media chunk that landed is summed up once per transfer by the sender
    // too (`MessagingService`'s "sent … chunks" lines). On a slow link a file
    // goes in 16 KiB pieces, four times as many, and a 1 MB file was ~64 of
    // these plus as many "sent … via relay" — enough to push the single
    // `[NET]` transition line out of the 200-line log the owner sends us.
    // A chunk that did not land still says so here.
    final summedElsewhere =
        lane == RelayLane.location || lane == RelayLane.media;
    if (id != null && !(summedElsewhere && receipt.isAccepted)) {
      DebugLog.instance.log(
        'NOSTR',
        'published ${id.substring(0, 8)} — $receipt',
      );
    }
    return receipt;
  }

  /// One write of [payload] to [targets], and the answers to it. [lane]
  /// decides the wait: a media chunk is bulk — see
  /// [LinkQualityMeter.ackTimeout].
  Future<PublishReceipt> _publishTo(
    List<_RelayConnection> targets,
    String? id,
    String payload,
    RelayLane lane,
  ) async {
    final sentAt = DateTime.now();
    final sentTo = <String>[];
    for (final c in targets) {
      if (c.send(payload)) sentTo.add(c.url);
    }
    if (sentTo.isEmpty) {
      throw StateError('every relay write failed');
    }

    // An unsigned event has no id to match an OK against; nothing downstream
    // should be publishing one, but reporting the writes beats hanging.
    if (id == null) {
      return PublishReceipt(sentTo: sentTo.length, accepted: 0, rejected: 0);
    }

    final pending = _PendingPublish(urls: sentTo, sentAt: sentAt);
    // A relay that answers the same id twice, or an id we are already waiting
    // on (a re-publish), resolves the earlier wait rather than colliding.
    _pending.remove(id)?.settle();
    _pending[id] = pending;

    final receipt = await pending.wait(
      _linkQuality.ackTimeout(
        floor: _publishAckTimeout,
        bulk: lane == RelayLane.media,
      ),
    );
    if (identical(_pending[id], pending)) _pending.remove(id);
    // Only the bookkeeping for a late answer here. Whether the publish as a
    // whole went unanswered is decided once, in [publish], over every write.
    // A socket we let go meanwhile will never answer this write, and a later
    // one under the same url must not be timed from it.
    if (pending.timedOut && !_disposed) {
      _owe(id, pending.unanswered.where(_conns.containsKey).toSet(), sentAt);
    }
    return receipt;
  }

  /// Remember that [urls] were written [id] at [sentAt] and have not answered.
  /// A relay already owed keeps its own, earlier time — see [_sentAtFor].
  void _owe(String id, Set<String> urls, DateTime sentAt) {
    if (urls.isEmpty) return;
    // Removed and put back, so the id counts as the newest for eviction.
    final owed = _timedOut.remove(id) ?? <String, DateTime>{};
    for (final url in urls) {
      owed.putIfAbsent(url, () => sentAt);
    }
    _timedOut[id] = owed;
    while (_timedOut.length > _timedOutCapacity) {
      _timedOut.remove(_timedOut.keys.first);
    }
  }

  /// A socket that went down will never answer what was written to it; its
  /// replacement's answer belongs to the write that went over the new one.
  void _forgetOwed(String url) {
    for (final owed in _timedOut.values) {
      owed.remove(url);
    }
    _timedOut.removeWhere((_, owed) => owed.isEmpty);
  }

  /// When the write that [url]'s `OK` for [eventId] answers went out, or null
  /// when it is not one we are timing.
  ///
  /// An earlier write still owed comes first: one socket answers in the order
  /// it was written to, so a relay that missed the first deadline and was
  /// written to again is answering the first write when its `OK` arrives.
  DateTime? _sentAtFor(String url, String eventId) {
    final owed = _timedOut[eventId];
    final early = owed?.remove(url);
    if (early != null) {
      if (owed!.isEmpty) _timedOut.remove(eventId);
      return early;
    }
    final pending = _pending[eventId];
    if (pending != null && pending.awaits(url)) return pending.sentAt;
    return null;
  }

  /// Route an `OK` back to whoever is waiting on that event id, and time it.
  ///
  /// Only acceptances are timed: the meter's median is "how long until an
  /// event is stored", and a refusal can come back before the relay did any
  /// of that work.
  void _onOk(String url, String eventId, bool accepted, String message) {
    final sentAt = _sentAtFor(url, eventId);
    if (accepted && sentAt != null) {
      _linkQuality.recordAck(url, DateTime.now().difference(sentAt));
    }
    _pending[eventId]?.record(url: url, accepted: accepted, message: message);
  }

  /// How long a relay that refused us for rate is left alone. A little over
  /// two presence heartbeats — see `MessagingService.presenceHeartbeat` — so
  /// the rounds it would have refused are the rounds it does not get.
  static const Duration rateLimitPause = Duration(seconds: 60);

  final Map<String, DateTime> _pausedUntil = <String, DateTime>{};

  bool _isPausing(String url, DateTime now) {
    final until = _pausedUntil[url];
    if (until == null) return false;
    if (now.isBefore(until)) return true;
    _pausedUntil.remove(url);
    return false;
  }

  /// A refusal that means "too often", as NIP-01 spells it (`rate-limited:`)
  /// and as relays actually word it (`rate limited`).
  @visibleForTesting
  static bool isRateLimit(String message) {
    final m = message.toLowerCase();
    return m.contains('rate-limited') || m.contains('rate limited');
  }

  void _noteRateLimited(String url) {
    final already = _isPausing(url, DateTime.now());
    _pausedUntil[url] = DateTime.now().add(rateLimitPause);
    if (!already) {
      DebugLog.instance.log(
        'NOSTR',
        '$url asked us to slow down — leaving it out for '
            '${rateLimitPause.inSeconds} s while the others carry it',
      );
    }
  }

  @override
  Stream<NostrEvent> subscribe({required String recipientPubkeyHex}) {
    if (_disposed) return const Stream.empty();
    // One subscription per client — we only ever ask for our own mail. A second
    // call with the same pubkey re-uses the merged stream; with a different one
    // it's a bug in the caller, so fail loudly rather than silently mixing.
    if (_subscribedTo != null && _subscribedTo != recipientPubkeyHex) {
      throw StateError('already subscribed as $_subscribedTo');
    }
    _subscribedTo = recipientPubkeyHex;
    final controller = _inbound ??= StreamController<NostrEvent>.broadcast();
    for (final c in _conns.values) {
      if (_shouldSubscribe(c.url)) c.sendReqIfOpen();
    }
    return controller.stream;
  }

  /// Tear down every socket and close the streams. The client is single-use —
  /// build a fresh one when the relay list changes.
  Future<void> dispose() async {
    if (_disposed) return;
    // Before the flag, so the pending flush is not swallowed by its own guard.
    // A teardown after a burst is exactly the case worth keeping: the phone
    // that just took a backlog is the phone about to relaunch and be offered
    // it again.
    final pendingFlush = _seenFlush != null;
    _seenFlush?.cancel();
    _seenFlush = null;
    if (pendingFlush) _onSeenIds?.call(_seenIds.toList(growable: false));
    _disposed = true;
    await _slowSub?.cancel();
    _slowSub = null;
    await _outboxSub?.cancel();
    _outboxSub = null;
    await _outbox?.dispose();
    // Settle anything still waiting, or its caller is left on a future that
    // can never complete now the sockets are going away.
    for (final p in _pending.values) {
      p.settle();
    }
    _pending.clear();
    _timedOut.clear();
    for (final c in _conns.values) {
      await c.close();
    }
    _conns.clear();
    await _inbound?.close();
    await _stateController.close();
    if (_ownsLinkQuality) _linkQuality.dispose();
  }

  // ---------------------------------------------------------------- internals

  void _setState(String url, RelayState state) {
    if (_states[url] == state) return;
    _states[url] = state;
    if (!_stateController.isClosed) _stateController.add(states);
    // Connecting is neither: ours still counts as kept until it has failed.
    if (url == anchorUrl &&
        (state == RelayState.failed || state == RelayState.connected)) {
      _rechooseSlowKeep();
    }
  }

  /// Gate an inbound event and hand it to the merged stream. Everything that
  /// fails verification is dropped silently — a shared public relay carries
  /// plenty of traffic that isn't ours, and that isn't an error.
  Future<void> _onEvent(String url, NostrEvent event) {
    _verificationTail = _verificationTail.then((_) async {
      final id = event.id;
      if (_disposed || id == null || _seenIds.contains(id)) return;
      try {
        final valid = await CostMeter.instance.measure(
          'nostr-verify',
          () => _verifyInbound(event),
        );
        if (_disposed) return;
        if (!valid) {
          DebugLog.instance
              .log('NOSTR', 'drop event from $url: failed verification');
          return;
        }
        // Dedup after verification, in the same serial queue: concurrent relay
        // copies used to pass the seen check together. A forged first copy
        // must never reserve an id and suppress the authentic copy behind it.
        _remember(id);
        _advanceWatermark(event.createdAt);
        if (_mediaOnlyUrls.contains(url)) {
          _advanceMediaWatermark(event.createdAt);
        }
        final c = _inbound;
        if (c != null && !c.isClosed) c.add(event);
      } catch (e) {
        // A worker failure must not poison the queue for every later message.
        DebugLog.instance.log('NOSTR', 'verification failed on $url: $e');
      }
    });
    return _verificationTail;
  }

  /// Move the watermark up to [createdAt]. Clamped to now: a relay can hand us
  /// a validly-signed event stamped years in the future (a signature says who
  /// wrote an event, not when), and letting that set `since` would blind the
  /// subscription to every real message that follows.
  void _advanceWatermark(int createdAt) {
    final nowSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (createdAt > nowSeconds) return;
    if (_watermark != null && createdAt <= _watermark!) return;
    _watermark = createdAt;
    _onWatermark?.call(createdAt);
  }

  void _advanceMediaWatermark(int createdAt) {
    final nowSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (createdAt > nowSeconds) return;
    if (_mediaWatermark != null && createdAt <= _mediaWatermark!) return;
    _mediaWatermark = createdAt;
    _onMediaWatermark?.call(createdAt);
  }

  int? _reqSinceFor(String url) {
    final watermark =
        _mediaOnlyUrls.contains(url) ? _mediaWatermark : _watermark;
    if (watermark == null) return null;
    final since = watermark - _sinceSlack.inSeconds;
    return since <= 0 ? null : since;
  }

  void _remember(String id) {
    _seenIds.add(id);
    if (_seenIds.length > _seenCapacity) {
      _seenIds.remove(_seenIds.first);
    }
    _scheduleSeenFlush();
  }

  void _scheduleSeenFlush() {
    if (_onSeenIds == null || _disposed || _seenFlush != null) return;
    _seenFlush = Timer(_seenFlushDelay, () {
      _seenFlush = null;
      if (_disposed) return;
      _onSeenIds.call(_seenIds.toList(growable: false));
    });
  }

  String? get _subscriptionTarget => _subscribedTo;
}

/// One relay socket: connect, (re)subscribe, pump messages, reconnect with
/// exponential backoff. Owned by [WebSocketNostrRelayClient].
/// One in-flight publish, collecting `OK`s until every relay has answered or
/// the deadline passes.
class _PendingPublish {
  _PendingPublish({required this.urls, required this.sentAt});

  /// The relays that took the write.
  final List<String> urls;

  /// When it went out, for timing each `OK`.
  final DateTime sentAt;

  int get sentTo => urls.length;
  final _completer = Completer<PublishReceipt>();
  final List<String> _rejections = [];
  final Set<String> _answered = <String>{};

  /// Relays among [urls] whose socket the pool closed on purpose while this
  /// waited; they will never answer, and are not waited for.
  final Set<String> _letGo = <String>{};
  int _accepted = 0;
  int _rejected = 0;
  Timer? _deadline;
  bool _timedOut = false;

  /// Settled by the deadline rather than by the answers.
  bool get timedOut => _timedOut;

  bool get isSettled => _completer.isCompleted;

  /// Relays among [urls] that have said nothing yet.
  Set<String> get unanswered =>
      urls.where((u) => !_answered.contains(u) && !_letGo.contains(u)).toSet();

  /// Whether an `OK` from [url] now would be this write's first answer from
  /// it — the only one worth timing against [sentAt].
  bool awaits(String url) =>
      !isSettled &&
      urls.contains(url) &&
      !_answered.contains(url) &&
      !_letGo.contains(url);

  /// Stop waiting for [url]: its socket was closed on purpose. Settles at
  /// once when nobody else is left to answer, rather than at the deadline.
  void letGo(String url) {
    if (!awaits(url)) return;
    _letGo.add(url);
    if (_accepted + _rejected + _letGo.length >= sentTo) settle();
  }

  void record({
    required String url,
    required bool accepted,
    required String message,
  }) {
    if (_completer.isCompleted) return;
    _answered.add(url);
    if (accepted) {
      _accepted++;
    } else {
      _rejected++;
      if (message.isNotEmpty) _rejections.add(message);
    }
    // One acceptance is delivery: the event is stored and the recipient's
    // subscription will find it there. Waiting for the rest bought nothing and
    // cost the slowest relay's round trip on *every* publish — which a file
    // pays once per chunk. A 1 MB transfer is 63 chunks, and a field log had
    // them landing ~300 ms apart with damus.io refusing nearly all of them as
    // rate-limited; the transfer was pacing itself against relays that were not
    // going to store it anyway.
    //
    // Refusal still needs the full count, because "every relay refused" is only
    // knowable once every relay has spoken.
    if (_accepted > 0 || _accepted + _rejected + _letGo.length >= sentTo) {
      settle();
    }
  }

  Future<PublishReceipt> wait(Duration timeout) {
    _deadline = Timer(timeout, () {
      if (!_completer.isCompleted) _timedOut = true;
      settle();
    });
    return _completer.future;
  }

  void settle() {
    _deadline?.cancel();
    _deadline = null;
    if (_completer.isCompleted) return;
    _completer.complete(
      PublishReceipt(
        sentTo: sentTo,
        accepted: _accepted,
        rejected: _rejected,
        rejections: List.unmodifiable(_rejections),
      ),
    );
  }
}

class _RelayConnection {
  _RelayConnection(this.url, this._pool);

  final String url;
  final WebSocketNostrRelayClient _pool;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;
  Timer? _retryTimer;
  Duration _backoff = WebSocketNostrRelayClient._initialBackoff;
  bool _closed = false;

  /// True only once the socket has actually completed its upgrade. Distinct
  /// from `_channel != null`, which is true the instant the factory returns and
  /// says nothing about whether anything is on the other end.
  bool _connected = false;
  String? _authChallenge;
  String? _authEventId;
  bool _authInFlight = false;

  final String _subId = 'cc-${Random().nextInt(1 << 32).toRadixString(16)}';

  bool get isOpen => _connected;

  /// Try again immediately, whatever the backoff had grown to.
  ///
  /// A socket that is already up is not reopened — that would drop the
  /// subscription and re-ask for the backlog for nothing — but it is asked
  /// whether it is really there. See [probe].
  void wake() {
    if (_closed) return;
    if (_connected) {
      unawaited(probe(timeout: _pool._currentProbeTimeout));
      return;
    }
    _reopenNow();
  }

  void _reopenNow() {
    if (_closed) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    _backoff = WebSocketNostrRelayClient._initialBackoff;
    unawaited(open());
  }

  /// Completed by the next frame of any kind to arrive on this socket, which is
  /// all a probe waits for.
  Completer<void>? _heardSomething;

  Future<bool>? _probing;

  /// Whether a socket that looks open still has a relay on the other end.
  ///
  /// A socket can die without closing: the phone is suspended, the network
  /// changes under it, and no FIN ever arrives. The channel then goes on
  /// taking writes into nothing, and every check this class made — connected,
  /// not errored, not done — keeps saying yes. So it is asked something a relay
  /// must answer (see [NostrRelayProtocol.probe]); anything at all coming back
  /// inside [timeout] is life. Silence tears the socket down and opens it
  /// again at once.
  ///
  /// True when it answered. False when it did not, or was already down, and a
  /// fresh socket is on its way — [whenOpen] waits for that. Probes asked for
  /// while one is running share it.
  Future<bool> probe({required Duration timeout}) {
    if (_closed) return Future<bool>.value(true);
    if (!_connected) {
      if (_retryTimer != null) _reopenNow();
      return Future<bool>.value(false);
    }
    return _probing ??= _runProbe(timeout).whenComplete(() => _probing = null);
  }

  Future<bool> _runProbe(Duration timeout) async {
    final channel = _channel;
    final waiter = _heardSomething = Completer<void>();
    final probeId = 'cc-probe-${Random().nextInt(1 << 32).toRadixString(16)}';
    if (!send(NostrRelayProtocol.probe(probeId))) return false;
    final answered = await waiter.future
        .then((_) => true)
        .timeout(timeout, onTimeout: () => false);
    if (identical(_heardSomething, waiter)) _heardSomething = null;
    if (_closed) return true;
    if (answered) {
      send(NostrRelayProtocol.close(probeId));
      return true;
    }
    // It went down by itself while we waited, and is already coming back.
    if (!identical(channel, _channel)) return false;
    _onDown('no answer to a probe in ${timeout.inMilliseconds} ms');
    _reopenNow();
    return false;
  }

  /// Wait, up to [max], for this socket to be open.
  Future<void> whenOpen(Duration max) async {
    final deadline = DateTime.now().add(max);
    while (!_connected && !_closed && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// Open the socket and wait for it to actually be up.
  ///
  /// The await is the whole point. [WebSocketChannel.connect] is lazy: it hands
  /// back a channel object immediately and does the DNS lookup and the upgrade
  /// afterwards. Treating that return as success meant every attempt logged
  /// "connected", published `RelayState.connected`, and — the part that really
  /// hurt — reset the backoff, milliseconds before the failure arrived
  /// asynchronously on the stream. `_onDown` would double a backoff that the
  /// next attempt immediately reset, so a phone with no network retried three
  /// relays every 2 s indefinitely, filling the log and holding the radio awake,
  /// while `publish` could pick a socket that had never connected.
  Future<void> open() async {
    // A resume can wake the pool before its initial upgrade completes. The
    // 2026-09-21 regression test opened three sockets for start + two wakes;
    // overwriting _channel left two subscriptions outside dispose's reach.
    // A channel already owns the attempt, even before it is connected.
    if (_closed || _channel != null) return;
    _retryTimer?.cancel();
    _pool._setState(url, RelayState.connecting);
    WebSocketChannel? channel;
    final handshake = Stopwatch()..start();
    try {
      channel = _connectOrThrow();
      _channel = channel;
      _sub = channel.stream.listen(
        _onMessage,
        onError: (Object e) => _onDown('error: $e'),
        onDone: () => _onDown('closed by relay'),
        cancelOnError: false,
      );
      // Bounded, because the guard above makes a pending upgrade the only
      // attempt there is: a TCP connect into a black hole hangs for the OS's
      // own timeout, a minute or two, and a wake() on resume could do nothing
      // for all of it. Past this it is a failure like any other, and retried.
      await channel.ready.timeout(_pool._connectTimeout);
      // Each attempt answers only for its own socket. A handshake that lands
      // after its socket was torn down and replaced used to report the
      // replacement connected — or, failing late, tear the replacement down.
      if (_closed || !identical(channel, _channel)) return;
      // DNS, TCP and TLS together: several round trips, so on EDGE this
      // says the link is slow before a single publish has been timed — once
      // a second relay agrees, or when it is ours. See
      // [LinkQualityMeter.recordConnect].
      _pool._linkQuality.recordConnect(
        url,
        handshake.elapsed,
        anchor: url == _pool.anchorUrl,
      );
      // Writable is not subscribed: kind 1059 reads may require NIP-42 AUTH.
      // A CLOSED response below records that distinction and AUTH retries REQ.
      _connected = true;
      _pool._setState(url, RelayState.connected);
      _backoff = WebSocketNostrRelayClient._initialBackoff;
      DebugLog.instance.log('NOSTR', 'connected $url');
      sendReqIfOpen();
    } catch (e) {
      if (!identical(channel, _channel)) return;
      _onDown('connect failed: $e');
      // After the retry is scheduled, not before: this can put the pool into
      // slow mode, which lets this very relay go — and closing it then
      // cancels the retry rather than leaving one behind.
      if (e is TimeoutException) {
        _pool._linkQuality.recordConnectTimeout(url, handshake.elapsed);
      }
    }
  }

  WebSocketChannel _connectOrThrow() => _pool._connect(Uri.parse(url));

  /// (Re)send our REQ. Called on connect and whenever the pool gains a
  /// subscription target after the socket was already up.
  void sendReqIfOpen() {
    final target = _pool._subscriptionTarget;
    if (target == null || _channel == null || !_pool._shouldSubscribe(url)) {
      return;
    }
    send(
      NostrRelayProtocol.req(
        _subId,
        recipientPubkeyHex: target,
        since: _pool._reqSinceFor(url),
      ),
    );
  }

  void closeSubscriptionIfOpen() {
    if (_channel == null) return;
    send(NostrRelayProtocol.close(_subId));
  }

  /// Write [payload]; returns false if the socket rejected it (and schedules a
  /// reconnect), so the pool can count real successes.
  bool send(String payload) {
    final ch = _channel;
    if (ch == null) return false;
    try {
      ch.sink.add(payload);
      return true;
    } catch (e) {
      _onDown('write failed: $e');
      return false;
    }
  }

  /// On 2026-09-09 our relay stored all 55 events of a circle, but denied
  /// unauthenticated kind-1059 reads. Ignoring AUTH/CLOSED made "connected"
  /// indistinguishable from a working inbox. Bind proofs to this socket,
  /// challenge and URL; an old signing future must not authenticate a new one.
  Future<void> _authenticate(String challenge) async {
    final signer = _pool._authSigner;
    final channel = _channel;
    if (signer == null || channel == null || _closed) return;
    if (_authChallenge == challenge) return;
    _authChallenge = challenge;
    _authInFlight = true;
    try {
      final event = await signer.sign(
        NostrEvent(
          pubkey: signer.npubHex,
          createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
          kind: 22242,
          tags: [
            ['relay', url],
            ['challenge', challenge],
          ],
          content: '',
        ),
      );
      if (_closed ||
          !identical(channel, _channel) ||
          _authChallenge != challenge) {
        return;
      }
      _authEventId = event.id;
      send(jsonEncode(['AUTH', event.toJson()]));
    } catch (e) {
      if (identical(channel, _channel) && _authChallenge == challenge) {
        _authInFlight = false;
        _pool._setState(url, RelayState.failed);
        DebugLog.instance.log('NOSTR', '$url authentication failed: $e');
      }
    }
  }

  void _onMessage(dynamic raw) {
    final waiter = _heardSomething;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
    if (raw is! String) return;
    final msg = NostrRelayProtocol.parse(raw);
    switch (msg) {
      case RelayEvent(:final event):
        // The watermark advances in the pool, and only for events that pass
        // verification — an unsigned event with a future timestamp must not be
        // able to push our subscription past real messages.
        unawaited(_pool._onEvent(url, event));
      case RelayOk(:final eventId, :final accepted, :final message):
        if (eventId == _authEventId) {
          _authEventId = null;
          _authInFlight = false;
          DebugLog.instance.log(
            'NOSTR',
            accepted
                ? '$url authenticated — renewing inbox subscription'
                : '$url authentication refused: $message',
          );
          if (accepted) {
            _pool._setState(url, RelayState.connected);
            sendReqIfOpen();
          } else {
            _pool._setState(url, RelayState.failed);
          }
          break;
        }
        if (!accepted) {
          DebugLog.instance.log('NOSTR', '$url rejected publish: $message');
          if (WebSocketNostrRelayClient.isRateLimit(message)) {
            _pool._noteRateLimited(url);
          }
        }
        _pool._onOk(url, eventId, accepted, message);
      case RelayAuth(:final challenge):
        unawaited(_authenticate(challenge));
      case RelayClosed(:final subscriptionId, :final message):
        DebugLog.instance
            .log('NOSTR', '$url subscription $subscriptionId closed: $message');
        if (subscriptionId == _subId && !_authInFlight) {
          // An open socket alone must not appear healthy after read refusal.
          _pool._setState(url, RelayState.failed);
        }
      case RelayNotice(:final message):
        DebugLog.instance.log('NOSTR', '$url notice: $message');
      case RelayEose():
      case RelayUnknown():
        break;
    }
  }

  void _onDown(String reason) {
    if (_closed) return;
    // A failed connect surfaces twice — the `ready` future rejects *and* the
    // stream errors — and a dropped socket can report both error and done.
    // Without this the backoff would double per report rather than per failure,
    // and two retry timers would race.
    if (_channel == null) return;
    DebugLog.instance.log(
        'NOSTR',
        '$url down ($reason) — retry in '
            '${_backoff.inSeconds}s');
    _teardownSocket();
    _pool._forgetOwed(url);
    _pool._setState(url, RelayState.failed);
    _retryTimer?.cancel();
    _retryTimer = Timer(_backoff, () => unawaited(open()));
    final next = _backoff * 2;
    _backoff = next > WebSocketNostrRelayClient._maxBackoff
        ? WebSocketNostrRelayClient._maxBackoff
        : next;
  }

  void _teardownSocket() {
    _connected = false;
    _heardSomething = null;
    _authChallenge = null;
    _authEventId = null;
    _authInFlight = false;
    unawaited(_sub?.cancel());
    _sub = null;
    try {
      _channel?.sink.close();
    } catch (_) {}
    _channel = null;
  }

  Future<void> close() async {
    _closed = true;
    _retryTimer?.cancel();
    _teardownSocket();
    _pool._setState(url, RelayState.idle);
  }
}
