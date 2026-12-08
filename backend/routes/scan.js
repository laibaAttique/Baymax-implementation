const express = require('express');
const { createVisionClient, VisionError } = require('../services/vision');

const MAX_IMAGE_BYTES = 8 * 1024 * 1024;
const MIN_IMAGE_BYTES = 100;

// Image types Cloud Vision accepts that a phone camera or gallery produces. HEIC is not accepted by Vision.
const SIGNATURES = [
  { type: 'jpeg', test: (b) => b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff },
  { type: 'png', test: (b) => b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4e && b[3] === 0x47 },
  { type: 'gif', test: (b) => b.toString('ascii', 0, 4) === 'GIF8' },
  { type: 'webp', test: (b) => b.toString('ascii', 0, 4) === 'RIFF' && b.toString('ascii', 8, 12) === 'WEBP' },
  { type: 'bmp', test: (b) => b[0] === 0x42 && b[1] === 0x4d },
  { type: 'tiff', test: (b) => (b[0] === 0x49 && b[1] === 0x49 && b[2] === 0x2a && b[3] === 0x00) || (b[0] === 0x4d && b[1] === 0x4d && b[2] === 0x00 && b[3] === 0x2a) },
];

/** Validates the uploaded base64 image. Returns { base64, type } or throws VisionError(400/413/415). */
function readImage(raw) {
  if (typeof raw !== 'string' || raw.trim().length === 0) throw new VisionError(400, 'imageBase64 is required');
  // Accept a data URL ("data:image/jpeg;base64,...") as well as bare base64; ignore line breaks.
  const base64 = raw.replace(/^data:[^;,]+;base64,/, '').replace(/\s+/g, '');
  if (base64.length * 0.75 > MAX_IMAGE_BYTES) throw new VisionError(413, 'The image is too large. Use a photo under 8 MB.');
  if (!/^[A-Za-z0-9+/]+={0,2}$/.test(base64)) throw new VisionError(400, 'imageBase64 is not valid base64');
  const bytes = Buffer.from(base64, 'base64');
  if (bytes.length < MIN_IMAGE_BYTES) throw new VisionError(400, 'The image is empty or damaged.');
  const kind = SIGNATURES.find((s) => s.test(bytes));
  if (!kind) throw new VisionError(415, 'Unsupported image type. Use a JPEG or PNG photo.');
  return { base64, type: kind.type };
}

/** Very small per-user limiter: each scan is a paid Vision call. */
function perUserLimiter({ limit, windowMs, now = Date.now }) {
  const hits = new Map();
  return (req, res, next) => {
    const t = now();
    const recent = (hits.get(req.uid) || []).filter((x) => t - x < windowMs);
    if (recent.length >= limit) {
      return res.status(429).json({ success: false, error: 'Too many scans in a short time. Please wait a few minutes.' });
    }
    recent.push(t);
    hits.set(req.uid, recent);
    next();
  };
}

/**
 * OCR for product labels (allergy scanner, report Module 10 FR-2).
 * POST /api/scan/ocr { imageBase64 } -> { success, text, confidence, language }
 *   text        everything Vision read ('' when the photo has no readable text)
 *   confidence  mean word confidence 0..1, or null when Vision gave none
 * The image and the recognised text are never logged or stored.
 */
function createScanRouter({
  requireAuth = require('../middleware/firebaseAuth'),
  vision = createVisionClient(),
  limit = Number(process.env.SCAN_RATE_LIMIT || 30),
  windowMs = 15 * 60 * 1000,
} = {}) {
  const router = express.Router();

  router.use((req, res, next) => {
    const started = Date.now();
    res.on('finish', () => {
      console.log(`[scan] ${new Date().toISOString()} ${req.method} ${req.path} -> ${res.statusCode} ${Date.now() - started}ms`);
    });
    next();
  });

  router.get('/status', requireAuth, (req, res) => {
    res.json({ success: true, ocrConfigured: vision.isConfigured() });
  });

  router.post('/ocr', requireAuth, perUserLimiter({ limit, windowMs }), async (req, res) => {
    try {
      if (!vision.isConfigured()) {
        throw new VisionError(503, 'Label scanning is not configured on the server. Set GOOGLE_VISION_KEY_FILE or GOOGLE_VISION_API_KEY.');
      }
      const { base64 } = readImage(req.body?.imageBase64);
      const result = await vision.extractText(base64);
      res.json({ success: true, text: result.text, confidence: result.confidence, language: result.language });
    } catch (error) {
      if (error instanceof VisionError) {
        if (error.detail) console.error(`[scan] Vision error (${error.status}): ${error.detail}`);
        return res.status(error.status).json({ success: false, error: error.message });
      }
      console.error('[scan] OCR request failed:', error?.message || error);
      res.status(502).json({ success: false, error: 'Text recognition failed. Please try again.' });
    }
  });

  return router;
}

// server.js mounts the default router; tests build their own with fakes.
let defaultRouter = null;
function scanRouter(req, res, next) {
  defaultRouter = defaultRouter || createScanRouter();
  return defaultRouter(req, res, next);
}

module.exports = scanRouter;
module.exports.createScanRouter = createScanRouter;
module.exports.readImage = readImage;
