import { parseServiceAccount, sendFcmDataMessage } from './fcm.js';
import { handleRelayRequest } from './relay_room_core.js';

export { handleRelayRequest } from './relay_room_core.js';

const MAX_REQUEST_BYTES = 16 * 1024;
const MAX_TITLE_CHARS = 256;
const MAX_BODY_CHARS = 1024;
const MAX_DAEMON_NAME_CHARS = 128;
const MAX_SENDER_NAME_CHARS = 128;
const ALLOWED_EVENTS = new Set([
  'turn_complete',
  'permission_request',
  'session_error',
  'buddy_reply',
  'test',
]);
const SAFE_ID_RE = /^[A-Za-z0-9._:-]{1,128}$/;
const SAFE_INT_RE = /^[0-9]{1,12}$/;
const SAFE_HEX_COLOR_RE = /^#[0-9A-Fa-f]{6}$/;

function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
    },
  });
}

function truncateText(text, maxChars) {
  if (text.length <= maxChars) return text;
  return `${text.slice(0, maxChars - 1)}…`;
}

async function readBoundedJson(request, maxBytes) {
  const contentLength = Number(request.headers.get('content-length') || '0');
  if (Number.isFinite(contentLength) && contentLength > maxBytes) {
    return { error: 'PAYLOAD_TOO_LARGE', status: 413 };
  }
  if (!request.body) {
    return { error: 'INVALID_JSON', status: 400 };
  }
  const reader = request.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel();
        return { error: 'PAYLOAD_TOO_LARGE', status: 413 };
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const combined = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    combined.set(chunk, offset);
    offset += chunk.byteLength;
  }
  try {
    const decoded = JSON.parse(new TextDecoder().decode(combined));
    if (!decoded || typeof decoded !== 'object' || Array.isArray(decoded)) {
      return { error: 'INVALID_JSON', status: 400 };
    }
    return { data: decoded };
  } catch {
    return { error: 'INVALID_JSON', status: 400 };
  }
}

export function validatePushPayload(data) {
  if (typeof data.token !== 'string') {
    return { error: 'token must be a string' };
  }
  const token = data.token.trim();
  if (token.length < 32 || token.length > 4096 || /\s/.test(token)) {
    return { error: 'token is invalid' };
  }
  if (typeof data.event !== 'string' || !ALLOWED_EVENTS.has(data.event)) {
    return { error: 'event must be one of turn_complete, permission_request, session_error, buddy_reply, test' };
  }
  if (typeof data.title !== 'string' || !data.title.trim()) {
    return { error: 'title must be a non-empty string' };
  }
  const body = typeof data.body === 'string' ? data.body.trim() : '';

  const optionalId = (field) => {
    const value = data[field];
    if (value === undefined || value === null || value === '') return null;
    if (typeof value !== 'string' || !SAFE_ID_RE.test(value)) {
      return { invalid: `${field} is invalid` };
    }
    return value;
  };

  const sessionId = optionalId('sessionId');
  if (sessionId && typeof sessionId === 'object') return { error: sessionId.invalid };
  const projectId = optionalId('projectId');
  if (projectId && typeof projectId === 'object') return { error: projectId.invalid };
  const buddyId = optionalId('buddyId');
  if (buddyId && typeof buddyId === 'object') return { error: buddyId.invalid };
  let buddyColor = null;
  if (data.buddyColor !== undefined && data.buddyColor !== null && data.buddyColor !== '') {
    if (typeof data.buddyColor !== 'string' || !SAFE_HEX_COLOR_RE.test(data.buddyColor.trim())) {
      return { error: 'buddyColor must be a #RRGGBB hex color' };
    }
    buddyColor = data.buddyColor.trim().toUpperCase();
  }
  const requestId = optionalId('requestId');
  if (requestId && typeof requestId === 'object') return { error: requestId.invalid };
  const allowOptionId = optionalId('allowOptionId');
  if (allowOptionId && typeof allowOptionId === 'object') return { error: allowOptionId.invalid };
  const rejectOptionId = optionalId('rejectOptionId');
  if (rejectOptionId && typeof rejectOptionId === 'object') return { error: rejectOptionId.invalid };

  let completionRevision = null;
  if (
    data.completionRevision !== undefined &&
    data.completionRevision !== null &&
    data.completionRevision !== ''
  ) {
    const revStr =
      typeof data.completionRevision === 'number' && Number.isInteger(data.completionRevision)
        ? String(data.completionRevision)
        : typeof data.completionRevision === 'string'
          ? data.completionRevision.trim()
          : null;
    if (!revStr || !SAFE_INT_RE.test(revStr)) {
      return { error: 'completionRevision must be a non-negative integer' };
    }
    completionRevision = revStr;
  }

  let senderName = null;
  if (data.senderName !== undefined && data.senderName !== null && data.senderName !== '') {
    if (typeof data.senderName !== 'string') {
      return { error: 'senderName must be a string' };
    }
    senderName = truncateText(data.senderName.trim(), MAX_SENDER_NAME_CHARS) || null;
  }

  let daemonName = null;
  if (data.daemonName !== undefined && data.daemonName !== null && data.daemonName !== '') {
    if (typeof data.daemonName !== 'string') {
      return { error: 'daemonName must be a string' };
    }
    daemonName = truncateText(data.daemonName.trim(), MAX_DAEMON_NAME_CHARS) || null;
  }

  return {
    payload: {
      token,
      event: data.event,
      title: truncateText(data.title.trim(), MAX_TITLE_CHARS),
      body: truncateText(body, MAX_BODY_CHARS),
      sessionId,
      projectId,
      buddyId,
      buddyColor,
      requestId,
      allowOptionId,
      rejectOptionId,
      completionRevision,
      senderName,
      daemonName,
    },
  };
}

export async function handlePushRequest(request, env, options = {}) {
  const url = new URL(request.url);

  if (url.pathname === '/api/push/health') {
    if (request.method !== 'GET') {
      return jsonResponse({ ok: false, error: 'METHOD_NOT_ALLOWED' }, 405);
    }
    let configured = false;
    try {
      configured = parseServiceAccount(env.FCM_SERVICE_ACCOUNT) !== null;
    } catch {
      configured = false;
    }
    return jsonResponse({ ok: true, configured });
  }

  if (url.pathname === '/api/push/send') {
    if (request.method !== 'POST') {
      return jsonResponse({ ok: false, error: 'METHOD_NOT_ALLOWED' }, 405);
    }
    const contentType = request.headers.get('content-type') || '';
    if (!contentType.toLowerCase().includes('application/json')) {
      return jsonResponse({ ok: false, error: 'UNSUPPORTED_MEDIA_TYPE' }, 415);
    }

    const parsedBody = await readBoundedJson(request, MAX_REQUEST_BYTES);
    if (parsedBody.error) {
      return jsonResponse({ ok: false, error: parsedBody.error }, parsedBody.status);
    }

    const validated = validatePushPayload(parsedBody.data);
    if (validated.error) {
      return jsonResponse(
        { ok: false, error: 'INVALID_PAYLOAD', message: validated.error },
        400,
      );
    }

    let serviceAccount;
    try {
      serviceAccount = parseServiceAccount(env.FCM_SERVICE_ACCOUNT);
    } catch (error) {
      console.error(
        JSON.stringify({
          message: 'push relay misconfigured',
          error: error instanceof Error ? error.message : String(error),
        }),
      );
      return jsonResponse({ ok: false, error: 'PUSH_NOT_CONFIGURED' }, 503);
    }
    if (!serviceAccount) {
      return jsonResponse({ ok: false, error: 'PUSH_NOT_CONFIGURED' }, 503);
    }

    const startedAt = Date.now();
    try {
      const result = await sendFcmDataMessage(serviceAccount, validated.payload, options);
      // Never log tokens, titles, or message bodies.
      console.log(
        JSON.stringify({
          message: 'push relay send',
          event: validated.payload.event,
          ok: result.ok,
          status: result.httpStatus,
          error: result.error ?? null,
          durationMs: Date.now() - startedAt,
        }),
      );
      if (result.ok) {
        return jsonResponse({ ok: true, messageId: result.messageId }, 200);
      }
      return jsonResponse({ ok: false, error: result.error }, result.httpStatus);
    } catch (error) {
      console.error(
        JSON.stringify({
          message: 'push relay error',
          event: validated.payload.event,
          error: error instanceof Error ? error.message : String(error),
          durationMs: Date.now() - startedAt,
        }),
      );
      return jsonResponse({ ok: false, error: 'FCM_DELIVERY_FAILED' }, 502);
    }
  }

  return jsonResponse({ ok: false, error: 'NOT_FOUND' }, 404);
}

const SAFE_RELEASE_KEY_RE = /^[A-Za-z0-9][A-Za-z0-9._/-]{0,255}$/;

function releaseContentType(key) {
  if (key.endsWith('.json')) return 'application/json; charset=utf-8';
  if (key.endsWith('.zst') || key.endsWith('.tar.zst')) return 'application/zstd';
  if (key.endsWith('.gz') || key.endsWith('.tgz')) return 'application/gzip';
  if (key.endsWith('.sha256') || key.endsWith('.txt')) return 'text/plain; charset=utf-8';
  return 'application/octet-stream';
}

export async function handleReleasesRequest(request, env) {
  if (request.method !== 'GET' && request.method !== 'HEAD') {
    return new Response('Method Not Allowed', {
      status: 405,
      headers: { Allow: 'GET, HEAD' },
    });
  }
  if (!env.RELEASES_BUCKET) {
    return new Response('Releases bucket not configured', { status: 503 });
  }

  const url = new URL(request.url);
  const rawKey = url.pathname.slice('/releases/'.length);
  if (
    !rawKey ||
    rawKey.includes('..') ||
    rawKey.includes('//') ||
    rawKey.endsWith('/') ||
    !SAFE_RELEASE_KEY_RE.test(rawKey)
  ) {
    return new Response('Not found', { status: 404 });
  }

  const isManifest = rawKey.endsWith('/latest.json') || rawKey === 'latest.json';
  const cacheControl = isManifest
    ? 'public, max-age=60'
    : 'public, max-age=31536000, immutable';

  if (request.method === 'HEAD') {
    const head = await env.RELEASES_BUCKET.head(rawKey);
    if (!head) {
      return new Response('Not found', { status: 404 });
    }
    const headers = new Headers();
    if (typeof head.writeHttpMetadata === 'function') {
      head.writeHttpMetadata(headers);
    }
    if (!headers.has('Content-Type')) {
      headers.set('Content-Type', releaseContentType(rawKey));
    }
    if (head.httpEtag) headers.set('ETag', head.httpEtag);
    if (Number.isFinite(head.size)) headers.set('Content-Length', String(head.size));
    headers.set('Accept-Ranges', 'bytes');
    headers.set('Cache-Control', cacheControl);
    return new Response(null, { status: 200, headers });
  }

  const rangeHeader = request.headers.get('range');
  const getOptions = {};
  if (rangeHeader) {
    getOptions.range = request.headers;
  }
  const object = await env.RELEASES_BUCKET.get(rawKey, getOptions);
  if (!object) {
    return new Response('Not found', { status: 404 });
  }

  const ifNoneMatch = request.headers.get('if-none-match');
  if (ifNoneMatch && object.httpEtag && ifNoneMatch.trim() === object.httpEtag) {
    return new Response(null, {
      status: 304,
      headers: {
        ETag: object.httpEtag,
        'Cache-Control': cacheControl,
      },
    });
  }

  const headers = new Headers();
  if (typeof object.writeHttpMetadata === 'function') {
    object.writeHttpMetadata(headers);
  }
  if (!headers.has('Content-Type')) {
    headers.set('Content-Type', releaseContentType(rawKey));
  }
  if (object.httpEtag) headers.set('ETag', object.httpEtag);
  headers.set('Accept-Ranges', 'bytes');
  headers.set('Cache-Control', cacheControl);

  let status = 200;
  if (rangeHeader && object.range && Number.isFinite(object.size)) {
    const start = object.range.offset ?? 0;
    const length = object.range.length ?? Math.max(0, object.size - start);
    const end = start + length - 1;
    if (length > 0 && end < object.size) {
      status = 206;
      headers.set('Content-Range', `bytes ${start}-${end}/${object.size}`);
      headers.set('Content-Length', String(length));
    }
  } else if (Number.isFinite(object.size)) {
    headers.set('Content-Length', String(object.size));
  }

  return new Response(object.body, { status, headers });
}

export default {
  async fetch(request, env) {
    try {
      const url = new URL(request.url);
      if (url.pathname.startsWith('/api/relay/')) {
        return await handleRelayRequest(request, env);
      }
      if (url.pathname.startsWith('/api/')) {
        return await handlePushRequest(request, env);
      }
      if (url.pathname.startsWith('/releases/')) {
        return await handleReleasesRequest(request, env);
      }
      if (env.ASSETS) {
        return await env.ASSETS.fetch(request);
      }
      return new Response('Not found', { status: 404 });
    } catch (error) {
      console.error(
        JSON.stringify({
          message: 'unhandled worker error',
          error: error instanceof Error ? error.message : String(error),
        }),
      );
      return jsonResponse({ ok: false, error: 'INTERNAL_ERROR' }, 500);
    }
  },
};
