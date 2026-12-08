// Allergy scanner OCR route and Vision client (report Module 10 FR-2). Google is never called: Vision is replaced by fakes.
const { test, describe, before, after } = require('node:test');
const assert = require('node:assert/strict');
const express = require('express');
const { createScanRouter, readImage } = require('../routes/scan');
const { createVisionClient, parseAnnotateResponse, VisionError } = require('../services/vision');
const fixture = require('./fixtures/vision_label_response.json');

// A real 1x1 PNG, padded so it passes the minimum-size check.
const PNG = Buffer.concat([
  Buffer.from('89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d4944415478da63f8cfc0f01f0005000201a0d5e8e30000000049454e44ae426082', 'hex'),
  Buffer.alloc(64),
]).toString('base64');
const JPEG = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.alloc(200)]).toString('base64');

const fakeAuth = (req, res, next) => {
  const m = (req.headers.authorization || '').match(/^Bearer (.+)$/);
  if (!m) return res.status(401).json({ success: false, error: 'Missing auth token' });
  req.uid = m[1];
  next();
};

async function serve(router) {
  const app = express();
  app.use(express.json({ limit: '12mb' }));
  app.use('/api/scan', router);
  const server = await new Promise((resolve) => { const s = app.listen(0, () => resolve(s)); });
  const base = `http://127.0.0.1:${server.address().port}`;
  const post = (body, uid = 'user-a') => fetch(`${base}/api/scan/ocr`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...(uid ? { Authorization: `Bearer ${uid}` } : {}) },
    body: JSON.stringify(body),
  });
  return { server, base, post };
}

function fakeVision(impl) {
  const calls = [];
  return { calls, isConfigured: () => true, extractText: async (b64) => { calls.push(b64); return impl(b64); } };
}

describe('POST /api/scan/ocr', () => {
  let srv;
  const vision = fakeVision(() => ({ text: 'INGREDIENTS: Wheat flour, milk powder', confidence: 0.97, language: 'en' }));
  before(async () => { srv = await serve(createScanRouter({ requireAuth: fakeAuth, vision, limit: 3, windowMs: 60_000 })); });
  after(() => srv.server.close());

  test('rejects a request without a Firebase token', async () => {
    const res = await srv.post({ imageBase64: PNG }, null);
    assert.equal(res.status, 401);
    assert.equal(vision.calls.length, 0);
  });

  test('returns the recognised text, confidence and language', async () => {
    const res = await srv.post({ imageBase64: PNG }, 'ocr-ok');
    assert.equal(res.status, 200);
    assert.deepEqual(await res.json(), { success: true, text: 'INGREDIENTS: Wheat flour, milk powder', confidence: 0.97, language: 'en' });
  });

  test('accepts a data URL and sends Vision bare base64', async () => {
    const before = vision.calls.length;
    const res = await srv.post({ imageBase64: `data:image/jpeg;base64,${JPEG}` }, 'ocr-dataurl');
    assert.equal(res.status, 200);
    assert.equal(vision.calls[before], JPEG);
  });

  test('missing image -> 400', async () => {
    const res = await srv.post({}, 'v1');
    assert.equal(res.status, 400);
    assert.equal((await res.json()).success, false);
  });

  test('not base64 -> 400', async () => {
    assert.equal((await srv.post({ imageBase64: 'not base64 at all!!' }, 'v2')).status, 400);
  });

  test('a non-image file -> 415', async () => {
    const pdf = Buffer.concat([Buffer.from('%PDF-1.7'), Buffer.alloc(200)]).toString('base64');
    assert.equal((await srv.post({ imageBase64: pdf }, 'v3')).status, 415);
  });

  test('an image over 8 MB -> 413', async () => {
    const big = 'A'.repeat(Math.ceil((8 * 1024 * 1024) / 0.75) + 8);
    assert.equal((await srv.post({ imageBase64: big }, 'v4')).status, 413);
  });

  test('limits scans per user (paid API)', async () => {
    const codes = [];
    for (let i = 0; i < 4; i++) codes.push((await srv.post({ imageBase64: PNG }, 'busy-user')).status);
    assert.deepEqual(codes, [200, 200, 200, 429]);
    assert.equal((await srv.post({ imageBase64: PNG }, 'other-user')).status, 200, 'another user is not affected');
  });
});

describe('OCR failures reach the app as clear errors', () => {
  const cases = [
    ['not configured', 503, { isConfigured: () => false, extractText: async () => assert.fail('must not be called') }],
    ['Vision timeout', 504, fakeVision(() => { throw new VisionError(504, 'Text recognition took too long. Please try again.'); })],
    ['unreadable image', 422, fakeVision(() => { throw new VisionError(422, 'This image could not be processed. Try another photo of the label.', 'Bad image data.'); })],
    ['unexpected crash', 502, fakeVision(() => { throw new Error('boom'); })],
  ];
  for (const [name, status, vision] of cases) {
    test(`${name} -> ${status}`, async () => {
      const srv = await serve(createScanRouter({ requireAuth: fakeAuth, vision }));
      try {
        const res = await srv.post({ imageBase64: PNG });
        const body = await res.json();
        assert.equal(res.status, status);
        assert.equal(body.success, false);
        assert.ok(body.error.length > 0);
        assert.ok(!/boom|Bad image data/.test(body.error), 'internal details are not sent to the app');
      } finally {
        srv.server.close();
      }
    });
  }

  test('a photo with no text is a success with empty text (the app explains it)', async () => {
    const srv = await serve(createScanRouter({ requireAuth: fakeAuth, vision: fakeVision(() => ({ text: '', confidence: null, language: null })) }));
    try {
      const res = await srv.post({ imageBase64: PNG });
      assert.equal(res.status, 200);
      assert.equal((await res.json()).text, '');
    } finally {
      srv.server.close();
    }
  });
});

describe('readImage', () => {
  test('detects JPEG and PNG', () => {
    assert.equal(readImage(JPEG).type, 'jpeg');
    assert.equal(readImage(PNG).type, 'png');
  });
  test('rejects HEIC (Vision does not read it)', () => {
    const heic = Buffer.concat([Buffer.from([0, 0, 0, 0x18]), Buffer.from('ftypheic'), Buffer.alloc(200)]).toString('base64');
    assert.throws(() => readImage(heic), (e) => e.status === 415);
  });
});

describe('Vision client', () => {
  function recorder(status, body) {
    const calls = [];
    const fetchImpl = async (url, init) => { calls.push({ url, init }); return { ok: status < 300, status, json: async () => body }; };
    return { calls, fetchImpl };
  }

  test('parses a DOCUMENT_TEXT_DETECTION response (text, mean word confidence, language)', () => {
    const r = parseAnnotateResponse(fixture.responses[0]);
    assert.match(r.text, /^INGREDIENTS: Wheat flour/);
    assert.match(r.text, /May contain traces of peanuts\./);
    assert.equal(r.language, 'en');
    assert.ok(r.confidence > 0.8 && r.confidence <= 1, `confidence ${r.confidence}`);
  });

  test('API key goes in a header, never in the URL', async () => {
    const rec = recorder(200, fixture);
    const client = createVisionClient({ apiKey: 'secret-key', keyFile: null, fetchImpl: rec.fetchImpl });
    assert.equal(client.mode, 'api-key');
    await client.extractText(PNG);
    assert.ok(!rec.calls[0].url.includes('secret-key'));
    assert.equal(rec.calls[0].init.headers['X-Goog-Api-Key'], 'secret-key');
    const sent = JSON.parse(rec.calls[0].init.body);
    assert.equal(sent.requests[0].features[0].type, 'DOCUMENT_TEXT_DETECTION');
    assert.equal(sent.requests[0].image.content, PNG);
  });

  test('service account sends a bearer token and no API key', async () => {
    const rec = recorder(200, fixture);
    const client = createVisionClient({ apiKey: 'unused', keyFile: null, getAccessToken: async () => 'tok-123', fetchImpl: rec.fetchImpl });
    assert.equal(client.mode, 'service-account');
    await client.extractText(PNG);
    assert.equal(rec.calls[0].init.headers.Authorization, 'Bearer tok-123');
    assert.equal(rec.calls[0].init.headers['X-Goog-Api-Key'], undefined);
  });

  test('no credentials -> 503 without calling Google', async () => {
    const rec = recorder(200, fixture);
    const client = createVisionClient({ apiKey: '', keyFile: null, fetchImpl: rec.fetchImpl });
    assert.equal(client.isConfigured(), false);
    await assert.rejects(client.extractText(PNG), (e) => e.status === 503);
    assert.equal(rec.calls.length, 0);
  });

  test('error mapping: per-image error 422, quota 503, bad key/API disabled 502, network 502', async () => {
    const make = (status, body) => createVisionClient({ apiKey: 'k', keyFile: null, fetchImpl: recorder(status, body).fetchImpl });
    await assert.rejects(make(200, { responses: [{ error: { code: 3, message: 'Bad image data.' } }] }).extractText(PNG), (e) => e.status === 422);
    await assert.rejects(make(429, { error: { message: 'Quota exceeded' } }).extractText(PNG), (e) => e.status === 503);
    await assert.rejects(make(403, { error: { message: 'Cloud Vision API has not been used in project' } }).extractText(PNG), (e) => e.status === 502);
    const offline = createVisionClient({ apiKey: 'k', keyFile: null, fetchImpl: async () => { throw new TypeError('fetch failed'); } });
    await assert.rejects(offline.extractText(PNG), (e) => e.status === 502);
  });

  test('a slow Vision call times out with 504', async () => {
    const slow = createVisionClient({
      apiKey: 'k', keyFile: null, timeoutMs: 20,
      fetchImpl: (url, init) => new Promise((_, reject) => init.signal.addEventListener('abort', () => reject(init.signal.reason))),
    });
    await assert.rejects(slow.extractText(PNG), (e) => e.status === 504);
  });

  test('a photo without text gives empty text and null confidence', async () => {
    const client = createVisionClient({ apiKey: 'k', keyFile: null, fetchImpl: recorder(200, { responses: [{}] }).fetchImpl });
    assert.deepEqual(await client.extractText(PNG), { text: '', confidence: null, language: null });
  });
});
