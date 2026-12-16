const FCM_SCOPE = 'https://www.googleapis.com/auth/firebase.messaging';
const DEFAULT_TOKEN_URI = 'https://oauth2.googleapis.com/token';
const TOKEN_REFRESH_SKEW_MS = 5 * 60 * 1000;
const MAX_FCM_RESPONSE_BYTES = 16 * 1024;

// Application-wide (non-request-scoped) OAuth2 access token cache keyed by
// service account identity. Contains only strings and expiry timestamps.
const tokenCache = new Map();

export function clearAccessTokenCache() {
  tokenCache.clear();
}

export function parseServiceAccount(raw) {
  if (typeof raw !== 'string' || raw.trim() === '') {
    return null;
  }
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    throw new Error('FCM_SERVICE_ACCOUNT is not valid JSON');
  }
  if (
    !parsed ||
    typeof parsed !== 'object' ||
    typeof parsed.project_id !== 'string' ||
    !parsed.project_id.trim() ||
    typeof parsed.client_email !== 'string' ||
    !parsed.client_email.trim() ||
    typeof parsed.private_key !== 'string' ||
    !parsed.private_key.includes('BEGIN PRIVATE KEY')
  ) {
    throw new Error(
      'FCM_SERVICE_ACCOUNT must include project_id, client_email, and PKCS#8 private_key',
    );
  }
  return {
    projectId: parsed.project_id.trim(),
    clientEmail: parsed.client_email.trim(),
    privateKey: parsed.private_key,
    privateKeyId: typeof parsed.private_key_id === 'string' ? parsed.private_key_id : '',
    tokenUri:
      typeof parsed.token_uri === 'string' && parsed.token_uri.startsWith('https://')
        ? parsed.token_uri
        : DEFAULT_TOKEN_URI,
  };
}

function base64UrlEncodeBytes(bytes) {
  let binary = '';
  for (let i = 0; i < bytes.length; i += 1) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function base64UrlEncodeJson(value) {
  return base64UrlEncodeBytes(new TextEncoder().encode(JSON.stringify(value)));
}

function pemToDerBytes(pem) {
  const b64 = pem
    .replace(/-----BEGIN [A-Z0-9 ]+-----/g, '')
    .replace(/-----END [A-Z0-9 ]+-----/g, '')
    .replace(/\s+/g, '');
  const binary = atob(b64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

export async function createServiceAccountJwt(serviceAccount, { nowMs = Date.now() } = {}) {
  const nowSec = Math.floor(nowMs / 1000);
  const header = { alg: 'RS256', typ: 'JWT' };
  const payload = {
    iss: serviceAccount.clientEmail,
    scope: FCM_SCOPE,
    aud: serviceAccount.tokenUri,
    iat: nowSec,
    exp: nowSec + 3600,
  };
  const signingInput = `${base64UrlEncodeJson(header)}.${base64UrlEncodeJson(payload)}`;
  const key = await crypto.subtle.importKey(
    'pkcs8',
    pemToDerBytes(serviceAccount.privateKey),
    { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const signature = await crypto.subtle.sign(
    'RSASSA-PKCS1-v1_5',
    key,
    new TextEncoder().encode(signingInput),
  );
  return `${signingInput}.${base64UrlEncodeBytes(new Uint8Array(signature))}`;
}

async function readBoundedText(response, maxBytes) {
  if (!response.body) return '';
  const reader = response.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        const keep = value.subarray(0, value.byteLength - (total - maxBytes));
        if (keep.byteLength > 0) chunks.push(keep);
        await reader.cancel();
        break;
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const combined = new Uint8Array(Math.min(total, maxBytes));
  let offset = 0;
  for (const chunk of chunks) {
    combined.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder().decode(combined);
}

export async function getAccessToken(
  serviceAccount,
  { fetchImpl = fetch, nowMs = Date.now(), forceRefresh = false } = {},
) {
  const cacheKey = `${serviceAccount.projectId}:${serviceAccount.clientEmail}:${serviceAccount.privateKeyId}`;
  if (!forceRefresh) {
    const cached = tokenCache.get(cacheKey);
    if (cached && cached.expiresAtMs - TOKEN_REFRESH_SKEW_MS > nowMs) {
      return cached.accessToken;
    }
  }
  const assertion = await createServiceAccountJwt(serviceAccount, { nowMs });
  const body = new URLSearchParams({
    grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
    assertion,
  });
  const response = await fetchImpl(serviceAccount.tokenUri, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: body.toString(),
  });
  const text = await readBoundedText(response, MAX_FCM_RESPONSE_BYTES);
  if (!response.ok) {
    throw new Error(`OAuth token exchange failed with HTTP ${response.status}`);
  }
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw new Error('OAuth token response was not valid JSON');
  }
  if (typeof parsed.access_token !== 'string' || !parsed.access_token) {
    throw new Error('OAuth token response missing access_token');
  }
  const expiresInSec =
    typeof parsed.expires_in === 'number' && parsed.expires_in > 0 ? parsed.expires_in : 3600;
  tokenCache.set(cacheKey, {
    accessToken: parsed.access_token,
    expiresAtMs: nowMs + expiresInSec * 1000,
  });
  return parsed.access_token;
}

function extractFcmErrorCode(parsed) {
  const details = parsed?.error?.details;
  if (Array.isArray(details)) {
    for (const detail of details) {
      if (detail && typeof detail.errorCode === 'string' && detail.errorCode) {
        return detail.errorCode;
      }
    }
  }
  return typeof parsed?.error?.status === 'string' ? parsed.error.status : null;
}

export async function sendFcmDataMessage(
  serviceAccount,
  payload,
  { fetchImpl = fetch, nowMs = Date.now() } = {},
) {
  const url = `https://fcm.googleapis.com/v1/projects/${encodeURIComponent(
    serviceAccount.projectId,
  )}/messages:send`;

  const data = {
    event: payload.event,
    title: payload.title,
    body: payload.body,
  };
  if (payload.sessionId) data.sessionId = payload.sessionId;
  if (payload.projectId) data.projectId = payload.projectId;
  if (payload.buddyId) data.buddyId = payload.buddyId;
  if (payload.buddyColor) data.buddyColor = payload.buddyColor;
  if (payload.requestId) data.requestId = payload.requestId;
  if (payload.allowOptionId) data.allowOptionId = payload.allowOptionId;
  if (payload.rejectOptionId) data.rejectOptionId = payload.rejectOptionId;
  if (payload.completionRevision) data.completionRevision = payload.completionRevision;
  if (payload.senderName) data.senderName = payload.senderName;
  if (payload.daemonName) data.daemonName = payload.daemonName;

  const fcmBody = JSON.stringify({
    message: {
      token: payload.token,
      data,
      android: {
        priority: 'HIGH',
        ttl: '86400s',
      },
    },
  });

  const attempt = async (forceRefresh) => {
    const accessToken = await getAccessToken(serviceAccount, {
      fetchImpl,
      nowMs,
      forceRefresh,
    });
    const response = await fetchImpl(url, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${accessToken}`,
        'Content-Type': 'application/json',
      },
      body: fcmBody,
    });
    const text = await readBoundedText(response, MAX_FCM_RESPONSE_BYTES);
    let parsed = null;
    try {
      parsed = text ? JSON.parse(text) : null;
    } catch {
      parsed = null;
    }
    return { status: response.status, parsed };
  };

  let result = await attempt(false);
  if (result.status === 401) {
    result = await attempt(true);
  }

  if (result.status >= 200 && result.status < 300) {
    return {
      ok: true,
      httpStatus: 200,
      messageId: typeof result.parsed?.name === 'string' ? result.parsed.name : null,
    };
  }

  const fcmError = extractFcmErrorCode(result.parsed);
  const errorMessage =
    typeof result.parsed?.error?.message === 'string' ? result.parsed.error.message : '';

  if (result.status === 404 || fcmError === 'UNREGISTERED') {
    return { ok: false, httpStatus: 410, error: 'UNREGISTERED' };
  }
  if (fcmError === 'SENDER_ID_MISMATCH') {
    return { ok: false, httpStatus: 410, error: 'SENDER_ID_MISMATCH' };
  }
  if (
    result.status === 400 &&
    (fcmError === 'INVALID_ARGUMENT' ||
      errorMessage.toLowerCase().includes('registration token'))
  ) {
    return { ok: false, httpStatus: 410, error: 'INVALID_TOKEN' };
  }
  if (result.status === 429 || fcmError === 'QUOTA_EXCEEDED') {
    return { ok: false, httpStatus: 429, error: 'RATE_LIMITED' };
  }
  if (result.status === 401 || result.status === 403) {
    return { ok: false, httpStatus: 502, error: 'FCM_AUTH_ERROR' };
  }
  return { ok: false, httpStatus: 502, error: fcmError || 'FCM_ERROR' };
}
