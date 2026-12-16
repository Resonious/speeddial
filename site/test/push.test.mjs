import assert from 'node:assert/strict';
import { beforeEach, describe, it } from 'node:test';

import worker, { handlePushRequest, validatePushPayload } from '../src/index.js';
import {
  clearAccessTokenCache,
  createServiceAccountJwt,
  parseServiceAccount,
} from '../src/fcm.js';

async function makeTestServiceAccount() {
  const keyPair = await crypto.subtle.generateKey(
    {
      name: 'RSASSA-PKCS1-v1_5',
      modulusLength: 2048,
      publicExponent: new Uint8Array([1, 0, 1]),
      hash: 'SHA-256',
    },
    true,
    ['sign', 'verify'],
  );
  const pkcs8 = new Uint8Array(await crypto.subtle.exportKey('pkcs8', keyPair.privateKey));
  const b64 = Buffer.from(pkcs8).toString('base64');
  const lines = b64.match(/.{1,64}/g).join('\n');
  const pem = `-----BEGIN PRIVATE KEY-----\n${lines}\n-----END PRIVATE KEY-----\n`;
  const json = JSON.stringify({
    project_id: 'speeddial-test',
    client_email: 'fcm-relay@speeddial-test.iam.gserviceaccount.com',
    private_key_id: 'key-1',
    private_key: pem,
    token_uri: 'https://oauth2.googleapis.com/token',
  });
  return { json, publicKey: keyPair.publicKey };
}

function validBody(overrides = {}) {
  return {
    token: 'fcm_token_0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ',
    event: 'turn_complete',
    title: 'Fix login race',
    body: 'All tests are passing now.',
    sessionId: 'sess-123',
    projectId: 'proj-456',
    completionRevision: 3,
    senderName: 'Claude',
    daemonName: 'Workstation',
    ...overrides,
  };
}

describe('speeddial.sh push relay', () => {
  let serviceAccount;

  beforeEach(async () => {
    clearAccessTokenCache();
    serviceAccount = await makeTestServiceAccount();
  });

  it('signs valid RS256 JWTs for Google OAuth2', async () => {
    const sa = parseServiceAccount(serviceAccount.json);
    const jwt = await createServiceAccountJwt(sa, { nowMs: 1_700_000_000_000 });
    const parts = jwt.split('.');
    assert.equal(parts.length, 3);

    const header = JSON.parse(Buffer.from(parts[0], 'base64url').toString('utf8'));
    const claims = JSON.parse(Buffer.from(parts[1], 'base64url').toString('utf8'));
    assert.equal(header.alg, 'RS256');
    assert.equal(claims.iss, sa.clientEmail);
    assert.equal(claims.scope, 'https://www.googleapis.com/auth/firebase.messaging');
    assert.equal(claims.iat, 1_700_000_000);
    assert.equal(claims.exp, 1_700_003_600);

    const verified = await crypto.subtle.verify(
      'RSASSA-PKCS1-v1_5',
      serviceAccount.publicKey,
      Buffer.from(parts[2], 'base64url'),
      new TextEncoder().encode(`${parts[0]}.${parts[1]}`),
    );
    assert.equal(verified, true);
  });

  it('validates payloads and rejects malformed inputs', () => {
    assert.ok(validatePushPayload(validBody()).payload);
    assert.equal(
      validatePushPayload(validBody({ buddyId: 'buddy-1', buddyColor: '#3b82f6' })).payload
        .buddyColor,
      '#3B82F6',
    );
    assert.ok(validatePushPayload(validBody({ buddyColor: 'blue' })).error);
    assert.ok(validatePushPayload(validBody({ buddyColor: '#123' })).error);
    assert.ok(validatePushPayload(validBody({ token: 'short' })).error);
    assert.ok(validatePushPayload(validBody({ event: 'unknown' })).error);
    assert.ok(validatePushPayload(validBody({ title: '   ' })).error);
    assert.ok(validatePushPayload(validBody({ sessionId: '../bad' })).error);
  });

  it('reports health configured status without leaking secrets', async () => {
    const resOff = await handlePushRequest(
      new Request('https://speeddial.sh/api/push/health'),
      {},
    );
    assert.equal(resOff.status, 200);
    assert.deepEqual(await resOff.json(), { ok: true, configured: false });

    const resOn = await handlePushRequest(
      new Request('https://speeddial.sh/api/push/health'),
      { FCM_SERVICE_ACCOUNT: serviceAccount.json },
    );
    assert.equal(resOn.status, 200);
    assert.deepEqual(await resOn.json(), { ok: true, configured: true });
  });

  it('sends an FCM HTTP v1 data message and caches the OAuth token', async () => {
    let oauthCalls = 0;
    let fcmCalls = 0;
    let lastFcmBody = null;

    const fakeFetch = async (url, init) => {
      if (url === 'https://oauth2.googleapis.com/token') {
        oauthCalls += 1;
        return new Response(
          JSON.stringify({ access_token: 'ya29.test-token', expires_in: 3600 }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      if (url === 'https://fcm.googleapis.com/v1/projects/speeddial-test/messages:send') {
        fcmCalls += 1;
        assert.equal(init.headers.Authorization, 'Bearer ya29.test-token');
        lastFcmBody = JSON.parse(init.body);
        return new Response(
          JSON.stringify({ name: 'projects/speeddial-test/messages/msg-1' }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      throw new Error(`Unexpected fetch URL: ${url}`);
    };

    const env = { FCM_SERVICE_ACCOUNT: serviceAccount.json };
    const makeReq = () =>
      new Request('https://speeddial.sh/api/push/send', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(validBody({ buddyId: 'buddy-1', buddyColor: '#22b573' })),
      });

    const first = await handlePushRequest(makeReq(), env, {
      fetchImpl: fakeFetch,
      nowMs: 1_700_000_000_000,
    });
    assert.equal(first.status, 200);
    assert.deepEqual(await first.json(), {
      ok: true,
      messageId: 'projects/speeddial-test/messages/msg-1',
    });
    assert.equal(lastFcmBody.message.android.priority, 'HIGH');
    assert.equal(lastFcmBody.message.data.event, 'turn_complete');
    assert.equal(lastFcmBody.message.data.sessionId, 'sess-123');
    assert.equal(lastFcmBody.message.data.projectId, 'proj-456');
    assert.equal(lastFcmBody.message.data.buddyId, 'buddy-1');
    assert.equal(lastFcmBody.message.data.buddyColor, '#22B573');
    assert.equal(lastFcmBody.message.data.completionRevision, '3');
    assert.equal(lastFcmBody.message.data.senderName, 'Claude');
    assert.equal(lastFcmBody.message.notification, undefined);

    const second = await handlePushRequest(makeReq(), env, {
      fetchImpl: fakeFetch,
      nowMs: 1_700_000_010_000,
    });
    assert.equal(second.status, 200);
    assert.equal(oauthCalls, 1);
    assert.equal(fcmCalls, 2);
  });

  it('maps FCM UNREGISTERED to HTTP 410 so daemons prune dead tokens', async () => {
    const fakeFetch = async (url) => {
      if (url === 'https://oauth2.googleapis.com/token') {
        return new Response(JSON.stringify({ access_token: 'ya29.tok', expires_in: 3600 }), {
          status: 200,
        });
      }
      return new Response(
        JSON.stringify({
          error: {
            code: 404,
            message: 'Requested entity was not found.',
            status: 'NOT_FOUND',
            details: [{ errorCode: 'UNREGISTERED' }],
          },
        }),
        { status: 404 },
      );
    };

    const res = await handlePushRequest(
      new Request('https://speeddial.sh/api/push/send', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(validBody()),
      }),
      { FCM_SERVICE_ACCOUNT: serviceAccount.json },
      { fetchImpl: fakeFetch },
    );
    assert.equal(res.status, 410);
    assert.deepEqual(await res.json(), { ok: false, error: 'UNREGISTERED' });
  });

  it('refreshes the OAuth token once on FCM 401', async () => {
    let oauthCalls = 0;
    let fcmCalls = 0;
    const fakeFetch = async (url, init) => {
      if (url === 'https://oauth2.googleapis.com/token') {
        oauthCalls += 1;
        return new Response(
          JSON.stringify({ access_token: `ya29.tok-${oauthCalls}`, expires_in: 3600 }),
          { status: 200 },
        );
      }
      fcmCalls += 1;
      if (fcmCalls === 1) {
        return new Response(JSON.stringify({ error: { code: 401 } }), { status: 401 });
      }
      assert.equal(init.headers.Authorization, 'Bearer ya29.tok-2');
      return new Response(JSON.stringify({ name: 'projects/speeddial-test/messages/msg-2' }), {
        status: 200,
      });
    };

    const res = await handlePushRequest(
      new Request('https://speeddial.sh/api/push/send', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(validBody()),
      }),
      { FCM_SERVICE_ACCOUNT: serviceAccount.json },
      { fetchImpl: fakeFetch },
    );
    assert.equal(res.status, 200);
    assert.equal(oauthCalls, 2);
    assert.equal(fcmCalls, 2);
  });

  it('rejects oversized bodies and missing secrets', async () => {
    const huge = await handlePushRequest(
      new Request('https://speeddial.sh/api/push/send', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(validBody({ body: 'x'.repeat(20_000) })),
      }),
      { FCM_SERVICE_ACCOUNT: serviceAccount.json },
    );
    assert.equal(huge.status, 413);

    const unconfigured = await handlePushRequest(
      new Request('https://speeddial.sh/api/push/send', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(validBody()),
      }),
      {},
    );
    assert.equal(unconfigured.status, 503);
    assert.deepEqual(await unconfigured.json(), { ok: false, error: 'PUSH_NOT_CONFIGURED' });
  });

  it('forwards non-API routes to ASSETS', async () => {
    let forwarded = false;
    const res = await worker.fetch(new Request('https://speeddial.sh/'), {
      ASSETS: {
        async fetch() {
          forwarded = true;
          return new Response('<html>ok</html>', { status: 200 });
        },
      },
    });
    assert.equal(forwarded, true);
    assert.equal(res.status, 200);
  });
});
