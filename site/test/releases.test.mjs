import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import worker from '../src/index.js';

function makeFakeBucket(objects) {
  return {
    async head(key) {
      const item = objects.get(key);
      if (!item) return null;
      return {
        size: item.body.byteLength,
        httpEtag: item.etag,
        writeHttpMetadata(headers) {
          if (item.contentType) headers.set('Content-Type', item.contentType);
        },
      };
    },
    async get(key, options = {}) {
      const item = objects.get(key);
      if (!item) return null;
      let bytes = item.body;
      let range;
      const rangeHeader = options.range?.get?.('range');
      if (rangeHeader) {
        const match = /^bytes=(\d+)-(\d+)$/.exec(rangeHeader);
        if (match) {
          const start = Number(match[1]);
          const end = Number(match[2]);
          bytes = item.body.subarray(start, end + 1);
          range = { offset: start, length: bytes.byteLength };
        }
      }
      return {
        body: bytes,
        size: item.body.byteLength,
        httpEtag: item.etag,
        range,
        writeHttpMetadata(headers) {
          if (item.contentType) headers.set('Content-Type', item.contentType);
        },
      };
    },
  };
}

describe('speeddial.sh R2 releases hosting', () => {
  const manifestBytes = Buffer.from(JSON.stringify({ version: '162.0.8249.0-sd1' }));
  const archiveBytes = Buffer.from('0123456789abcdef');
  const env = {
    RELEASES_BUCKET: makeFakeBucket(
      new Map([
        [
          'viz-browser/linux-x64/latest.json',
          { body: manifestBytes, etag: '"etag-manifest"', contentType: 'application/json' },
        ],
        [
          'viz-browser/linux-x64/speeddial-viz-browser-162.tar.zst',
          { body: archiveBytes, etag: '"etag-archive"' },
        ],
      ]),
    ),
  };

  it('serves latest.json with short cache TTL and ETag', async () => {
    const res = await worker.fetch(
      new Request('https://speeddial.sh/releases/viz-browser/linux-x64/latest.json'),
      env,
    );
    assert.equal(res.status, 200);
    assert.equal(res.headers.get('cache-control'), 'public, max-age=60');
    assert.equal(res.headers.get('etag'), '"etag-manifest"');
    assert.deepEqual(await res.json(), { version: '162.0.8249.0-sd1' });
  });

  it('serves versioned archives with immutable cache and supports HEAD, 304, and Range', async () => {
    const url = 'https://speeddial.sh/releases/viz-browser/linux-x64/speeddial-viz-browser-162.tar.zst';

    const headRes = await worker.fetch(new Request(url, { method: 'HEAD' }), env);
    assert.equal(headRes.status, 200);
    assert.equal(headRes.headers.get('content-length'), '16');
    assert.equal(headRes.headers.get('cache-control'), 'public, max-age=31536000, immutable');

    const notMod = await worker.fetch(
      new Request(url, { headers: { 'If-None-Match': '"etag-archive"' } }),
      env,
    );
    assert.equal(notMod.status, 304);

    const partial = await worker.fetch(
      new Request(url, { headers: { Range: 'bytes=4-7' } }),
      env,
    );
    assert.equal(partial.status, 206);
    assert.equal(partial.headers.get('content-range'), 'bytes 4-7/16');
    assert.equal(await partial.text(), '4567');
  });

  it('rejects path traversal and non-GET/HEAD methods', async () => {
    const badPath = await worker.fetch(
      new Request('https://speeddial.sh/releases/viz-browser/../secret'),
      env,
    );
    assert.equal(badPath.status, 404);

    const badMethod = await worker.fetch(
      new Request('https://speeddial.sh/releases/viz-browser/linux-x64/latest.json', {
        method: 'POST',
      }),
      env,
    );
    assert.equal(badMethod.status, 405);
  });
});
