import assert from 'node:assert/strict';
import test from 'node:test';
import { openRegistry } from '../src/registry.js';
import { T0, b64u, cardFor, nostrPub, signedOp } from './helpers.js';

const A = '01'.repeat(32);
const B = '02'.repeat(32);
const DAY = 86_400;

function reg(startSeconds = T0) {
  let now = startSeconds;
  const r = openRegistry({ now: () => now * 1000 });
  return { r, advance: (s) => { now += s; } };
}

const claim = (key, name, extra = {}) =>
  signedOp({ op: 'claim', name, card: b64u(cardFor(nostrPub(key))) }, { key, ...extra });

test('claim, then lookup returns the same card bytes', () => {
  const { r } = reg();
  const event = claim(A, 'Dima');
  assert.equal(r.apply(event).status, 200);
  const found = r.lookup('dima');
  assert.equal(found.name, 'dima');
  assert.equal(found.reach, 'all');
  assert.equal(b64u(found.card), JSON.parse(event.content).card);
});

test('a card whose Nostr key is not the signer is refused', () => {
  const { r } = reg();
  const event = signedOp({ op: 'claim', name: 'dima', card: b64u(cardFor(nostrPub(B))) }, { key: A });
  assert.deepEqual(r.apply(event), { status: 403, body: { error: 'card-mismatch' } });
});

test('claim without enough proof-of-work is refused', () => {
  const { r } = reg();
  assert.equal(r.apply(claim(A, 'dima', { powBits: 0 })).body.error, 'pow');
});

test('stale, future and replayed events are refused', () => {
  const { r } = reg();
  assert.equal(r.apply(claim(A, 'old', { createdAt: T0 - 301 })).body.error, 'stale');
  assert.equal(r.apply(claim(A, 'new', { createdAt: T0 + 61 })).body.error, 'stale');
  const e = claim(A, 'once');
  assert.equal(r.apply(e).status, 200);
  assert.equal(r.apply(e).body.error, 'stale');
});

test('names are unique, one per key, and rules apply', () => {
  const { r } = reg();
  assert.equal(r.apply(claim(A, 'dima')).status, 200);
  assert.equal(r.apply(claim(B, 'DIMA')).body.error, 'taken');
  assert.equal(r.apply(claim(A, 'other', { createdAt: T0 + 1 })).body.error, 'has-name');
  assert.equal(r.apply(claim(B, 'admin')).body.error, 'reserved');
  assert.equal(r.apply(claim(B, 'x')).body.error, 'invalid');
});

test('a dot does not make a new name: lookalikes are taken, the owner may add one', () => {
  const { r, advance } = reg();
  assert.equal(r.apply(claim(A, 'kuzminyo')).status, 200);
  assert.equal(r.apply(claim(B, 'kuz.minyo')).body.error, 'taken');
  assert.equal(r.availability('k.uzminy.o').reason, 'taken');
  // The owner moves to the dotted spelling; the plain one is held for them.
  const card = b64u(cardFor(nostrPub(A)));
  const rename = signedOp({ op: 'rename', name: 'kuz.minyo', card }, { key: A, createdAt: T0 + 1 });
  assert.equal(r.apply(rename).status, 200);
  assert.equal(r.lookup('kuz.minyo').name, 'kuz.minyo');
  assert.equal(r.lookup('kuzminyo').name, 'kuzminyo', 'held, still finds the owner');
  assert.equal(r.apply(claim(B, 'kuzminyo', { createdAt: T0 + 2 })).body.error, 'taken');
  // A lookup is exact: the dots are part of the name people type.
  assert.equal(r.lookup('kuzmi.nyo'), null);
  // Revoking one spelling blocks every spelling.
  advance(DAY);
  assert.equal(r.revoke({ name: 'kuz.minyo', reason: 'test' }), 1);
  assert.equal(r.availability('kuzmin.yo').reason, 'reserved');
});

test('rename holds the old name for 30 days for the owner only', () => {
  const { r, advance } = reg();
  r.apply(claim(A, 'dima'));
  const card = b64u(cardFor(nostrPub(A)));
  assert.equal(r.apply(signedOp({ op: 'rename', name: 'dmytro', card }, { key: A, createdAt: T0 + 1 })).status, 200);
  assert.equal(r.lookup('dima').name, 'dima');
  assert.equal(r.lookup('dmytro').name, 'dmytro');
  advance(29 * DAY);
  assert.equal(r.apply(claim(B, 'dima', { createdAt: T0 + 29 * DAY })).body.error, 'taken');
  advance(2 * DAY);
  r.sweep();
  assert.equal(r.lookup('dima'), null);
  assert.equal(r.apply(claim(B, 'dima', { createdAt: T0 + 31 * DAY })).status, 200);
});

test('update replaces the card and the reach; none hides the name', () => {
  const { r } = reg();
  r.apply(claim(A, 'dima'));
  const card = b64u(cardFor(nostrPub(A), 'Dmytro'));
  assert.equal(r.apply(signedOp({ op: 'update', card, reach: 'none' }, { key: A, createdAt: T0 + 1, powBits: 0 })).status, 200);
  assert.equal(r.lookup('dima'), null);
  assert.equal(r.availability('dima').reason, 'taken');
  assert.equal(r.apply(signedOp({ op: 'update', card, reach: 'maybe' }, { key: A, createdAt: T0 + 2, powBits: 0 })).body.error, 'bad-request');
});

test('no renew for 182 days frees the name; renew keeps it', () => {
  const { r, advance } = reg();
  r.apply(claim(A, 'dima'));
  r.apply(claim(B, 'olga'));
  advance(100 * DAY);
  assert.equal(r.apply(signedOp({ op: 'renew' }, { key: A, createdAt: T0 + 100 * DAY, powBits: 0 })).status, 200);
  advance(83 * DAY);
  assert.deepEqual(r.sweep(), { expired: 1, unheld: 0 });
  assert.notEqual(r.lookup('dima'), null);
  assert.equal(r.lookup('olga'), null);
});

test('release frees at once; revoke frees and blocks the name', () => {
  const { r } = reg();
  r.apply(claim(A, 'dima'));
  assert.equal(r.apply(signedOp({ op: 'release' }, { key: A, createdAt: T0 + 1, powBits: 0 })).status, 200);
  assert.equal(r.availability('dima').available, true);
  r.apply(claim(B, 'dima', { createdAt: T0 + 2 }));
  assert.equal(r.revoke({ name: 'dima', reason: 'offensive' }), 1);
  assert.equal(r.lookup('dima'), null);
  assert.equal(r.availability('dima').reason, 'reserved');
  assert.equal(r.revokeNpubs(new Set([nostrPub(A)])), 0);
});

test('a banned key cannot take a name, and a ban does not burn the name for others', () => {
  const { r } = reg();
  r.apply(claim(A, 'dima'));
  r.setBanned(new Set([nostrPub(A)]));
  assert.equal(r.revokeNpubs(new Set([nostrPub(A)])), 1);
  assert.equal(r.lookup('dima'), null);
  assert.equal(r.apply(claim(A, 'other', { createdAt: T0 + 1 })).body.error, 'banned');
  assert.equal(r.availability('dima').available, true);
  assert.equal(r.apply(claim(B, 'dima', { createdAt: T0 + 2 })).status, 200);
});

test('a claim can carry the reach, so "nobody" is never public even for a moment', () => {
  const { r } = reg();
  const card = b64u(cardFor(nostrPub(A)));
  assert.equal(r.apply(signedOp({ op: 'claim', name: 'dima', card, reach: 'none' }, { key: A })).status, 200);
  assert.equal(r.lookup('dima'), null);
  assert.equal(r.apply(signedOp({ op: 'claim', name: 'olga', card: b64u(cardFor(nostrPub(B))), reach: 'maybe' }, { key: B })).body.error, 'bad-request');
});

test('operations on a key without a name are 404', () => {
  const { r } = reg();
  assert.equal(r.apply(signedOp({ op: 'renew' }, { key: A, powBits: 0 })).status, 404);
});

test('rotate moves the name, and a rename-held name, to the new key at once', () => {
  const { r } = reg();
  r.apply(claim(A, 'dima'));
  r.apply(signedOp({ op: 'rename', name: 'dmytro', card: b64u(cardFor(nostrPub(A))) }, { key: A, createdAt: T0 + 1 }));
  const rotate = signedOp({ op: 'rotate', newPub: nostrPub(B) }, { key: A, powBits: 0, createdAt: T0 + 2 });
  assert.equal(r.apply(rotate).status, 200);
  // The old key owns nothing now; the new one may update the card.
  assert.equal(r.apply(signedOp({ op: 'renew' }, { key: A, powBits: 0, createdAt: T0 + 3 })).status, 404);
  const update = signedOp({ op: 'update', card: b64u(cardFor(nostrPub(B))) }, { key: B, powBits: 0, createdAt: T0 + 4 });
  assert.equal(r.apply(update).status, 200);
  assert.equal(b64u(r.lookup('dmytro').card), JSON.parse(update.content).card);
  // The held old name still points at the account, now under its new key.
  assert.equal(b64u(r.lookup('dima').card), JSON.parse(update.content).card);
});

test('rotate is refused onto a key that has a name, or a malformed one', () => {
  const { r } = reg();
  r.apply(claim(A, 'dima'));
  r.apply(claim(B, 'olga'));
  const onto = signedOp({ op: 'rotate', newPub: nostrPub(B) }, { key: A, powBits: 0, createdAt: T0 + 1 });
  assert.equal(r.apply(onto).body.error, 'has-name');
  const junk = signedOp({ op: 'rotate', newPub: 'zz' }, { key: A, powBits: 0, createdAt: T0 + 2 });
  assert.equal(r.apply(junk).body.error, 'bad-request');
});
