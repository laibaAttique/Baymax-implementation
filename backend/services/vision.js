const fs = require('fs');
const path = require('path');
const { GoogleAuth } = require('google-auth-library');

// Google Cloud Vision OCR for product-label photos (allergy scanner, report Module 10 / PROGRESS Module 8).
//
// Configuration (.env), either one:
//   GOOGLE_VISION_KEY_FILE  path to a service-account JSON key whose project has the Cloud Vision API enabled
//                           (preferred: no long-lived key travels in requests)
//   GOOGLE_VISION_API_KEY   an API key restricted to the Cloud Vision API
// Credentials stay on this server. The app only ever receives the recognised text.

const VISION_URL = 'https://vision.googleapis.com/v1/images:annotate';
const SCOPE = 'https://www.googleapis.com/auth/cloud-vision';
const DEFAULT_TIMEOUT_MS = 30_000;

/** An error that is safe to show to the app, with the HTTP status the route should answer with. */
class VisionError extends Error {
  constructor(status, message, detail) {
    super(message);
    this.status = status;
    this.detail = detail; // for the server log only
  }
}

/** Resolves a key-file setting relative to the backend folder; null when unset or missing. */
function resolveKeyFile(setting) {
  if (!setting) return null;
  const keyFile = path.resolve(__dirname, '..', setting);
  return fs.existsSync(keyFile) ? keyFile : null;
}

/** Mean word-level confidence (0..1) of a fullTextAnnotation, or null when Vision gave none. */
function meanConfidence(annotation) {
  const values = [];
  for (const page of annotation?.pages || []) {
    for (const block of page.blocks || []) {
      for (const paragraph of block.paragraphs || []) {
        for (const word of paragraph.words || []) {
          if (typeof word.confidence === 'number') values.push(word.confidence);
        }
      }
      // Older/partial responses carry confidence on the block only.
      if (!block.paragraphs && typeof block.confidence === 'number') values.push(block.confidence);
    }
  }
  if (!values.length) return null;
  return Math.round((values.reduce((a, b) => a + b, 0) / values.length) * 1000) / 1000;
}

/** Most confident language Vision detected on the first page (e.g. "en"), or null. */
function detectedLanguage(annotation) {
  const langs = annotation?.pages?.[0]?.property?.detectedLanguages || [];
  const best = [...langs].sort((a, b) => (b.confidence || 0) - (a.confidence || 0))[0];
  return best?.languageCode || null;
}

/** Turns one Vision `responses[i]` entry into { text, confidence, language }. */
function parseAnnotateResponse(response) {
  const annotation = response?.fullTextAnnotation;
  const text = annotation?.text || response?.textAnnotations?.[0]?.description || '';
  return { text, confidence: text ? meanConfidence(annotation) : null, language: text ? detectedLanguage(annotation) : null };
}

/**
 * Builds the OCR client. Everything is injectable so tests never reach Google:
 * [fetchImpl] replaces global fetch, [getAccessToken] replaces the service-account token lookup.
 */
function createVisionClient({
  apiKey = process.env.GOOGLE_VISION_API_KEY,
  keyFile = resolveKeyFile(process.env.GOOGLE_VISION_KEY_FILE),
  fetchImpl = (...args) => fetch(...args),
  getAccessToken,
  timeoutMs = DEFAULT_TIMEOUT_MS,
} = {}) {
  let auth = null;
  const tokenFor = getAccessToken || (async () => {
    auth = auth || new GoogleAuth({ keyFile, scopes: [SCOPE] });
    const client = await auth.getClient();
    const { token } = await client.getAccessToken();
    return token;
  });

  const mode = keyFile || getAccessToken ? 'service-account' : apiKey ? 'api-key' : null;

  async function authHeaders() {
    if (mode === 'service-account') return { Authorization: `Bearer ${await tokenFor()}` };
    return { 'X-Goog-Api-Key': apiKey }; // header, so the key never appears in a URL or access log
  }

  /** OCR of one base64-encoded image. Resolves { text, confidence, language }; rejects with VisionError. */
  async function extractText(imageBase64) {
    if (!mode) {
      throw new VisionError(503, 'Label scanning is not configured on the server. Set GOOGLE_VISION_KEY_FILE or GOOGLE_VISION_API_KEY.');
    }
    let response;
    try {
      response = await fetchImpl(VISION_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', ...(await authHeaders()) },
        body: JSON.stringify({
          requests: [{
            image: { content: imageBase64 },
            // DOCUMENT_TEXT_DETECTION is tuned for dense printed text such as ingredient panels.
            features: [{ type: 'DOCUMENT_TEXT_DETECTION' }],
          }],
        }),
        signal: AbortSignal.timeout(timeoutMs),
      });
    } catch (error) {
      if (error?.name === 'TimeoutError' || error?.name === 'AbortError') {
        throw new VisionError(504, 'Text recognition took too long. Please try again.', error.message);
      }
      throw new VisionError(502, 'Could not reach the text-recognition service. Please try again.', error?.message);
    }

    let data = null;
    try {
      data = await response.json();
    } catch (_) {
      data = null;
    }

    if (!response.ok) {
      const detail = data?.error?.message || `HTTP ${response.status}`;
      if (response.status === 429) throw new VisionError(503, 'The text-recognition service is busy. Please try again in a minute.', detail);
      // 400/401/403 here are server-side configuration problems (bad key, API not enabled, billing), not the user's fault.
      throw new VisionError(502, 'Text recognition failed. Please try again.', detail);
    }

    const first = data?.responses?.[0];
    if (!first) throw new VisionError(502, 'Text recognition failed. Please try again.', 'empty responses array');
    if (first.error) {
      // Per-image error, e.g. code 3 "Bad image data": the photo itself could not be processed.
      throw new VisionError(422, 'This image could not be processed. Try another photo of the label.', first.error.message);
    }
    return parseAnnotateResponse(first);
  }

  return { extractText, isConfigured: () => mode !== null, mode };
}

module.exports = { createVisionClient, parseAnnotateResponse, meanConfidence, VisionError };
