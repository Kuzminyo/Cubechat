import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import test from 'node:test';
import { schnorr } from '@noble/curves/secp256k1';
import { server } from '../src/index.js';

function signed({ tags, content = 'a'.repeat(64) }) {
  const key = '03'.repeat(32);
  const event = { pubkey: Buffer.from(schnorr.getPublicKey(key)).toString('hex'),
    created_at: Math.floor(Date.now() / 1000), kind: 24242, tags, content };
  event.id = createHash('sha256').update(JSON.stringify([
    0, event.pubkey, event.created_at, event.kind, event.tags, event.content,
  ])).digest('hex');
  event.sig = Buffer.from(schnorr.sign(event.id, key)).toString('hex');
  return event;
}

// `platformOf` read `tag[0]` off whatever was in the list. The signature is
// valid, so nothing before it refused the event, and the throw ended the
// process: one request, no pushes for anybody.
test('a signed event whose tags are not arrays is refused, and the server lives', async () => {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const base = `http://127.0.0.1:${server.address().port}`;
  try {
    for (const tags of [[null], [1], ['platform'], [{}], [['platform', null]]]) {
      for (const path of ['/register', '/turn', '/report']) {
        const response = await fetch(base + path, {
          method: 'POST', headers: { 'content-type': 'application/json' },
          body: JSON.stringify(signed({ tags })) });
        assert.ok(response.status >= 400 && response.status < 500,
          `${path} ${JSON.stringify(tags)} answered ${response.status}`);
        await response.text();
      }
    }
    for (const body of ['null', '[]', '"x"', '1']) {
      const response = await fetch(`${base}/register`, { method: 'POST', body });
      assert.ok(response.status >= 400 && response.status < 500);
      await response.text();
    }
    assert.equal((await fetch(`${base}/health`)).status, 200);
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
});
