---
name: wire-protocol
description: The cubechat wire format and its compatibility rules. Load before touching lib/core/transport/** or lib/core/crypto/**, or when the task mentions a frame, envelope, payload type, tag byte, cipher tag, manifest version, peer id, handshake, Noise XX/IK, relay, store-and-forward, fragmentation, or channel crypto. Also load before adding any new kind of message, attachment, or shared object that has to travel between phones.
user-invocable: true
---

# cubechat wire protocol

Phones already in the field run older builds. A change here that compiles, passes
tests and looks right can still make two installed phones unable to talk. Nothing
in the toolchain catches that — this file is the check.

## The path of one message

```
BLE write / notify  ->  Frame              [type:1][payload:N]
                          |- transport     -> TransportEnvelope
                                              [originHash:8][destHash:8][msgId:16][ttl:1][body]
                                                body = [cipherTag:1][ciphertext]
                                                  ciphertext -> SignedPayload (Ed25519)
                                                                  -> InnerPayload [type:1][body]
```

`destHash` all-zero means broadcast (announcements, channels). Every relay
decrements `ttl`. Short text is padded to a 48-byte bucket so a passive sniffer
cannot read length. Frames larger than the link's negotiated MTU are split into
`fragment` frames and rejoined **before** dispatch, so dedup, replay and relay
never see a fragment.

## Five independent tag namespaces

They are separate numbering spaces and they overlap numerically. Check the right
one before assigning a byte.

| Namespace | Source of truth | Taken |
|---|---|---|
| `FrameType` | `lib/core/transport/frame.dart` | `noiseHandshake1..3` 0x01–0x03, `noiseIk1` 0x04, `noiseIk2` 0x05, `transport` 0x10, `peerAnnouncement` 0x20, `proBadge` 0x21, `fragment` 0x40, `reset` 0xFE |
| envelope cipher tag | `messaging_service.dart`, the `_cipher*` constants | SealedBox 0x01, X3DH 0x02, channel 0x03, forward-secret media 0x04, radio 0x05 (walkie-talkie, 2026-10-21: `[0x05][tag:8][RadioCrypto blob]`, broadcast only, ttl ≤ 3; group key from name+password on a radio domain, 1:1 pair key from static-static X25519 behind a tag rotating with the hourly peer-id epoch; the signature covers the tag; never stored, queued or put in a kind-1059 event. Since 2026-10-31 the same frame bytes also ride our relay as an **ephemeral kind — 23517 since 2026-11-02, 21059 in build 1182** (NIP-59 registered 21059 as "Ephemeral Gift Wrap"), tag `y` = the radio tag in hex, no `p`, signed by a throwaway secp256k1 key per connection, content `cr1:` + base64url `[count:1]([len:2 BE][frame])*` (1–8 frames, ≤16 KiB); each batch is published under **both** kinds and both are subscribed to (`kRadioSendKinds`, `kRadioListenKinds`) until the first build cut on or after 2027-01-01, which drops 21059 from both; the twin is dropped by content in the link, and frames are dedup-checked again by (origin, msgId) and never forwarded onto the mesh — `radio_crypto.dart`, `sendRadioTo*`, `nostr/radio_relay_link.dart`; `relay/write-policy.mjs` must list a radio kind before a build sends it) |
| `InnerPayloadType` | `lib/core/transport/inner_payload.dart` | 40 types on 2026-11-17. The round values 0x10–0xD0 are the originals; everything since has been packed into 0xE0–0xED and 0xF0–0xFC. `ownDevice` 0xEB (between the devices of one account: hello / sign-out / goodbye, and since 2026-10-15 kind 0x04 `profile` — nickname plus the stored avatar in ≤32 KiB parts with a SHA-256, last writer wins by `sentAtMs`, media lane; a 1147–1152 build drops 0x04 as an unknown kind; sealed to our own key, believed only from it, survives the replay window — `own_device_notice.dart`, `own_profile_sync.dart`. Since 2026-11-01 kinds 0x05 `mirror` (a payload we sent a contact, before sealing, filed as our own outgoing elsewhere), 0x06 `read` and 0x07 `contact` (keys of a contact) keep the conversation one across devices — `device_sync.dart`; a build before them drops the kind), after `nearbyBump` 0xEA. `callSignal` 0xE7 gained kind 0x07 `device` the same day (see the calls skill). `radioChunk` 0xEC (2026-10-21) is one 300 ms walkie-talkie slice (`radio_chunk.dart`); it rides only under cipher 0x05, is refused inside a room frame or a directed frame, and never survives the replay window. `keyRotation` 0xED (2026-11-01) is "this account now has these keys", 265 bytes, signed by the old and the new Ed25519 key over a `cubechat-key-rotation-v1` domain (`key_rotation.dart`); 1:1 only, refused in a room frame, survives the replay window; a contact moves the chat and drops "verified", and refuses a second, different rotation of the same old key (`key_rotation_receiver.dart`). **Print what is free — never pick from this row** |
| per-payload version byte | e.g. `MediaManifest.versionV1 .. versionV8ViewOnceCaptionFs` | one per field combination; `viewOnceVersionOffset` adds 0x04; `NearbyAnswer` has its own: version 1 is the plain 19-byte accept/decline, `nearbyAnswerVersionWifi` (0x02) appends a `NearbyWifiEndpoint` (address, port, per-transfer key) and is only ever sent in reply to an offer that set `nearbyFlagWifi` — a part-1 build never sets that flag, so it never sees version 2. Since 1110 a version-1 *acceptance* of a Wi-Fi offer carries `NearbyDeclineReason.noLocalNetwork` (0x05) in the reason byte when the receiver is on no network; reason 0 there means an app too old for Wi-Fi. Every build reads that byte only on a decline |
| Nostr event kinds | `kCubechatFrameKind`, `radio_relay_link.dart`, `features/area/domain/area_event.dart`, the HTTP servers | 1059 frame (gift-wrapped, the pool); 23517 radio and legacy 21059 (ephemeral, our relay); **1060 area message, 1062 area note, 21060 area presence** (2026-11-02, public, only on `relay.cubechat.tech/area`, never in the pool — `verifyInboundEvent` still passes 1059 alone; an old build never subscribes to `/area`, so it never sees them); 5 deletion of one's own area note (NIP-09); 24242 signed HTTP request (`/register`, `/turn`, `/report`, Cube ID); 24243 Cube ID. Check the NIP list before taking a number, and add it to the relay's write policy before a build sends it |

### A frame on a relay does not name its sender

Since 2026-12-30 (`nostr/relay_wrap.dart`) every kind-1059 event is signed by a
key made for that event, and its content is one of two schemes: `cc1:` + base64
of the frame, or `cc2:` + base64 of the frame in a SealedBox to the recipient's
X25519 key. The second is needed because a frame names its sender by itself: a
cipher-0x02 body carries their identity key, and every envelope their routing id.

**Never send `cc2` unasked.** A build before that date skips it as foreign
traffic, and the message is lost without a word. Who opens it is learned from a
flags byte behind the ids of a `delivered` receipt (0x01 = yes, 0 = no, absent =
nothing said; only ever behind status 0x01; an old build ignores the tail). The
devices of an account share one npub, so a phone says yes only when all of them
do, which they tell each other in bit 1 of the own-device hello's flags.
Announcements, first messages and older builds therefore still go as `cc1`. So
does a contact who writes while a sealed text of ours has lain unanswered for two
minutes: an account moved to an older build cannot say that it stopped reading
`cc2` (`DeliveryConfirmations.takeDoubted`).
Nothing may take an event's `pubkey` for the sender any more.

`proBadge` 0x21 is **reserved, not free**: nothing in this build sends or reads
it, and it is held so the branch that sells a subscription cannot collide with
it. An unused-looking enum value is not an unused byte.

The high end of `InnerPayloadType` is nearly full. This prints what is left
(`python` on Windows):

```bash
python3 -c "import re;s=open('lib/core/transport/inner_payload.dart',encoding='utf-8').read();b=re.search(r'enum InnerPayloadType \{(.*?)const InnerPayloadType',s,re.S).group(1);u={int(x,16) for x in re.findall(r'\((0x[0-9A-Fa-f]+)\)',b)};print(len(u),'used; free from 0xE0:',' '.join('0x%02X'%i for i in range(0xE0,0x100) if i not in u))"
```

On 2026-11-17 it printed `40 used; free from 0xE0: 0xEE 0xEF 0xFD 0xFE 0xFF` —
five bytes left. Run it rather than trusting this line. Before spending one,
ask whether the thing needs a type at all — see the next section.

## Do not add an InnerPayloadType for a small payload

A few fields travel as a `cubechat:<kind>:v1:<base64url>` URI **inside an
ordinary text message**. That is the established pattern, and it is why an old
build shows a harmless unknown-payload line instead of dropping the message.

Existing kinds: `cubechat:loc:v1:` (`shared_location.dart`),
`cubechat:contact:v1:` (`shared_contact.dart`), `cubechat:sticker:v1`
(`Message.stickerMarker`), `cubechat:q1:channel:` (`qr/data/channel_qr_payload.dart`),
`cubechat:c1:` (`contact_card.dart`), `cubechat:t1:` (`phone_transfer_socket_service.dart`),
`cubechat:call:v1:` (`features/call/domain/call_record.dart`).

The last one never travels: each side writes its own call record **locally**,
because both ends already know how the call ended. A marker can need a place in
the chat without ever needing a byte on the wire.

Adding a kind means teaching `lib/features/chat/domain/message_preview.dart`
about it too — that file is what stops a raw `cubechat:loc:v1:NTAuMDQx…` from
appearing in a chat row, a notification or a reply quote.

A new `InnerPayloadType` is for something genuinely new on the wire: a new
transfer mechanism, a new chunk stream, a new signed control message.

## Adding a payload type, in order

1. Pick an unused byte in the right namespace — printed by the script above for
   `InnerPayloadType`, read from the enum for the others. Reserved values such
   as `proBadge` count as taken.
2. Encode/decode with an explicit length check and a `FormatException` on bad
   input — every existing decoder does; a decoder that trusts its input is a
   remote crash.
3. Add a round-trip test plus a tampered-bytes test. `edit_delete_test.dart`
   and `channel_invite_test.dart` are the shape to copy.
4. Decide what an old build does when it receives it. Unknown inner types are
   dropped; if silently vanishing is wrong for this feature, it belongs in a
   text URI instead.
5. If it rides in a channel, it must survive arriving before the roster knows
   the sender — see `_replayHeldChannelState` / `_replayHeldChannelPosts` in
   `messaging_service.dart`.
6. Give it an owner. A new type lands in the transport's exhaustive
   `_onDirectPayload` / `_onRoomPayload` switch by default; if a feature answers
   it, follow the inbound convention in `CLAUDE.md`.
   `inbound_registry_complete_test.dart` fails while any type has none.

## Rotating peer ids

```
id(pubkey, epoch) = BLAKE2s("cubechat/peer-id/v1" || pubkey || epoch_be64)[0:8]
epoch             = unix_millis ~/ 1h
```

Deterministic, so anyone holding the pubkey recomputes it with no negotiation —
but only stable for an hour. Receivers accept previous, current and next
(`PeerId.activeEpochs`), because a frame held in store-and-forward arrives
bearing the epoch it was minted in. A relay keeps mail for days, so anything off
one is also matched against the hours around its event's send time
(`PeerId.epochsFor(now, sentAt: …)`) — for the destination **and** the origin: a
forward-secret text whose origin does not resolve is held and lost. Until
2026-12-16 neither was, and mail over about two hours old vanished after the
sender read "delivered" (`test/relay_mail_age_test.dart`). The event's time is
the publisher's claim, so one older than `PeerId.maxMailAge` (15 days) is not
believed, and deleted ids are remembered longer than that
(`WithdrawnMessages`) — change the two together.

**Never treat a peer id as a stable key.** Anything that indexes by it needs the
reverse index and its invalidation (`peer_id_test.dart` pins this). Store-and-
forward drains *all* of a peer's live ids — draining only the current one
strands exactly the mail that waited longest. The pre-rotation fixed hash is
still accepted on receive for staggered rollout; nothing mints it any more.

## Two handshakes

- **XX** — meeting a stranger. The responder's static key is in message 2:
  encrypted, but the initiator reads it, and the initiator is whoever just
  dialled you.
- **IK** (`noise_ik_handshake_state.dart`) — calling a peer whose key we already
  hold. The opener is encrypted under `es`, so producing one that decrypts *is*
  proof of holding the key. One round trip shorter; neither static key goes on
  the wire.

With **Profile → Discoverable nearby** off, XX is refused on sight and only IK is
answered — that is what makes id rotation more than theatre, since the cleartext
announcement would otherwise hand a listener the key every future id derives
from. Separate frame types rather than a flag, so a responder can refuse without
parsing.

## Hop budget

`TransportEnvelope.ttlForLinkCount`: full depth 7 at <=5 links, cut to 5 at 6+.
A flood costs roughly `fanout ^ hops`. Applied both when minting and at every
forward, using the density of whichever node relays. **It only ever lowers a
ttl** — a deliberately short budget (a relay introduction rides at 1) must never
be inflated. Same numbers as bitchat (checked against its WHITEPAPER.md
2026-09-29), which also stops at 7.

Since 2026-12-26 that is the budget of everything **except what people write**.
Text, replies, receipts, reactions, edits, deletes, pins and polls are minted
with `textTtl` = 255 (`MessagingService._ttlFor`) and relays leave it alone in a
crowd too (`relayedTtl` in `relay_policy.dart`). So are the commands that belong
to them: `conversationClear`, `forwardedFrom`, `channelModeration`,
`channelAdmin`, `channelAdminOnly`, `channelDelete`. What stops such a frame is
the dedup cache — each phone passes one (origin, msgId) on once an hour — not
the ttl. Two conditions, both checked by the relay: the body is at most 2048
bytes, and this phone has relayed fewer than 40 such frames in 10 s
(`FarFrameBudget`, an unmeasured guess); otherwise it gets the 7/5 budget.

- **A room's read receipts keep the 7/5** (`_ttlFor(type, room: true)`). Every
  reader broadcasts one per post, and a relay cannot tell them from texts, so
  forty readers would empty `FarFrameBudget` for everybody.
- **A room frame is published to the relays with `defaultTtl` at most**
  (`_broadcastChannelOverNostr`). Each member publishes it to twenty contacts
  more, phones forget it after an hour and relays keep it for days, so there the
  ttl *is* what ends the flood. The copy kept for a neighbour who comes later
  (`_rememberChannelFrame`) is cut the same way. Builds up to 1230 do not cut
  either: one that heard a 255 frame over Bluetooth still publishes it with 254.
- The stamp in the msgId may be 1–7 or 255. **A build before that date reads
  255 as "unknown"**: it shows no hop count, and without a session with the
  sender it takes the frame for a relayed one. So anything the receiver only
  accepts straight from its sender (AirDrop) must stay at 7 or less.
- An old build cuts the ttl to 7/5 when it relays, so a 255 stamp with ttl <= 7
  is "hops unknown", never "250 hops".

Since 2026-09-29 a **relayed broadcast** (not our own send, not a directed
frame) waits a random 10–220 ms (10–400 ms at 6+ links) and goes out on only
~log₂ of our client links, chosen by msgId — `relay_policy.dart`, bitchat's
flood control. Up to two links are never thinned (a chain must not break), and
the peripheral notify still reaches every subscribed central. Purely local: no
byte on the wire changed. Don't "fix" a missing broadcast by removing it —
measure first.

**The chunks of a file we send ourselves** go out on one link when the road is
known — `mesh_routes.dart`, `_sendDownRoad`. The road is the link the first copy
of the newest message from that person came in on, believed for five minutes;
unknown, old or closed means a flood. It is learned only from a frame this phone
opened and checked against the key it holds for that contact, and dated by the
signed time — never from an envelope, whose origin anybody can write and which
does not say how long the frame was carried. Also purely local.

**Do not route anything else this way, and never on a relaying phone.** Build
1230 did both, going by size, and lost long texts, photos and voice notes behind
a "delivered" tick. Only a file's lost chunks are asked for again, and a relay
cannot see what it carries. The cipher tag does not say either: 0x04 is a photo,
a voice note or a file, and a chunk for a contact with no prekey is 0x01.

## Sent, then delivered

A link or a relay taking a frame makes a message `MessageStatus.sent`. Only the
recipient's receipt with status 0x01 makes it `delivered`
(`delivery_confirmations.dart`, since 2026-12-30). **Never write `delivered` on a
message of ours from the sending side.** That was the fault this replaced: any
neighbour's phone counted, and the text was then neither queued nor offered to
the internet.

- The byte is as old as the receipt. Earlier builds decode it and do nothing, and
  never send it, so `confirms(contact)` is false until a contact has answered
  once. Without it, silence means nothing: no doorbell, no second flood.
- A text's retry keeps its msgId and is signed again past 45 minutes
  (`sendText(resendOf:)`). Phones drop a repeated (origin, msgId) for an hour, so
  another flood before that reaches only those who have not had it.
- The recipient drops a repeat *before* opening it. `heardAgain` is what makes it
  answer again; remove it and a lost answer is lost for good.
- An 0x01 receipt is accepted past the replay window (`saysItArrived`), because
  the author may have been offline for hours. An 0x02 is not.
- Texts one to one only. Media has no retry of its own yet, and a room no second
  tick.

## A room's key changes when somebody is removed

`channelInvite` carries two things since 2026-12-30: the plain `ChannelInvite`,
and, with a first byte of `0x02`, a signed `RoomKeyChange`
(`room_key_change.dart`; `RoomKeys` in `room_keys.dart` decides). No new type
byte. The admin always sends a plain invite with the new key first: a build
before that date reads only that, and drops the record as malformed.

- Epochs count up; on a tie the higher key bytes win, so two admins removing at
  once end on one key.
- The old key opens mail for 15 days (`PeerId.maxMailAge`), and only from people
  already known in the room and not removed. A new name under an old key is the
  removed person coming back.
- A plain invite no longer replaces the key of a room we are in, except from a
  known admin at epoch 0, or where nobody else was ever heard.
- Never derive a room's key from its name after epoch 0 — `keyForTag`.

## Relays through Tor

Everything that leaves for a relay or our own server goes through
`InternetRoad.instance` (`transport/tor/internet_road.dart`). **Never call
`WebSocketChannel.connect` or `HttpClient()` directly**: that is a connection
from the phone's own address while the person believes Tor is on. With Tor, the
pool is two: `inbox` proves our key and reads, `outbox` only writes. Anything
addressed to our own key is published on `inbox`; on `outbox` it would name us.

## Media chunking

Chunks are sized for the fragmenter, not for one BLE write. Matching a chunk to
the MTU was measured at **1367 chunks for one photo** — over half the airtime was
envelope, AEAD and chunk header. At 4 KiB the same photo is ~34 chunks and
overhead drops under 3%. `bleMediaChunkData` steps the target down on narrow
links so a frame can never need more fragments than the 255 the header counts.
See `mtu_budget.dart` and `frame_fragment.dart`.
