const MAX_FRAME_BYTES = 128 * 1024;
const MAX_CLIENTS_PER_ROOM = 64;
const MUX_HEADER_BYTES = 5;
const ROOM_IDLE_CLEANUP_MS = 30 * 24 * 60 * 60 * 1000; // 30 days

export const RELAY_MUX = Object.freeze({
  CLIENT_OPEN: 0x01,
  CLIENT_DATA: 0x02,
  CLIENT_CLOSE: 0x03,
  PING: 0x04,
  PONG: 0x05,
  DAEMON_READY: 0x06,
});

export const RELAY_CLOSE = Object.freeze({
  DAEMON_OFFLINE: 4404,
  REJECTED: 4403,
  ROOM_FULL: 4429,
  REPLACED: 4409,
});

export const RELAY_ROOM_ID_RE = /^[A-Za-z0-9_-]{32,64}$/;
export const RELAY_HOST_SECRET_RE = /^[A-Za-z0-9_-]{32,64}$/;

export function encodeMuxFrame(type, connId, payload) {
  const payloadBytes = payload ? toUint8Array(payload) : null;
  const payloadLen = payloadBytes ? payloadBytes.byteLength : 0;
  const out = new Uint8Array(MUX_HEADER_BYTES + payloadLen);
  out[0] = type & 0xff;
  out[1] = (connId >>> 24) & 0xff;
  out[2] = (connId >>> 16) & 0xff;
  out[3] = (connId >>> 8) & 0xff;
  out[4] = connId & 0xff;
  if (payloadBytes && payloadLen > 0) {
    out.set(payloadBytes, MUX_HEADER_BYTES);
  }
  return out;
}

export function decodeMuxHeader(bytes) {
  const view = toUint8Array(bytes);
  if (view.byteLength < MUX_HEADER_BYTES) {
    return null;
  }
  const type = view[0];
  const connId =
    (((view[1] << 24) | (view[2] << 16) | (view[3] << 8) | view[4]) >>> 0);
  return { type, connId, payload: view.subarray(MUX_HEADER_BYTES) };
}

function toUint8Array(value) {
  if (value instanceof Uint8Array) return value;
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  if (ArrayBuffer.isView(value)) {
    return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
  }
  return null;
}

async function sha256Hex(text) {
  const data = new TextEncoder().encode(text);
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', data));
  let hex = '';
  for (let i = 0; i < digest.length; i++) {
    hex += digest[i].toString(16).padStart(2, '0');
  }
  return hex;
}

function constantTimeEqualHex(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || a.length !== b.length) {
    return false;
  }
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

function jsonError(error, status) {
  return new Response(JSON.stringify({ ok: false, error }), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
    },
  });
}

function safeClose(ws, code, reason) {
  try {
    ws.close(code, reason);
  } catch {
    // Already closed.
  }
}

function safeSend(ws, data) {
  try {
    ws.send(data);
    return true;
  } catch {
    return false;
  }
}

/**
 * Pure ESM core of the anonymous `RelayRoom` Durable Object.
 *
 * One Durable Object instance serves one opaque `roomId` (a one-way SHA-256
 * hash of the daemon's Noise static public key). The relay never sees the
 * daemon's public key, private key, or plaintext JSON-RPC frames — it only
 * multiplexes encrypted Noise messages between 1 daemon socket and up to 64
 * client sockets using Cloudflare WebSocket Hibernation.
 */
export class RelayRoomCore {
  constructor(ctx, env, options = {}) {
    this.ctx = ctx;
    this.env = env;
    this._createWebSocketPair =
      options.createWebSocketPair || (() => new WebSocketPair());
    this._createUpgradeResponse =
      options.createUpgradeResponse ||
      ((webSocket) => new Response(null, { status: 101, webSocket }));
    this._now = options.now || (() => Date.now());

    if (
      typeof WebSocketRequestResponsePair !== 'undefined' &&
      typeof this.ctx.setWebSocketAutoResponse === 'function'
    ) {
      this.ctx.setWebSocketAutoResponse(
        new WebSocketRequestResponsePair('ping', 'pong'),
      );
    }

    this.ctx.blockConcurrencyWhile(async () => {
      this.ctx.storage.sql.exec(`
        CREATE TABLE IF NOT EXISTS room_meta (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          host_proof_hash TEXT,
          next_conn_id INTEGER NOT NULL DEFAULT 1
        )
      `);
    });
  }

  _readMeta() {
    const rows = this.ctx.storage.sql
      .exec('SELECT host_proof_hash, next_conn_id FROM room_meta WHERE id = 1')
      .toArray();
    if (rows.length === 0) return null;
    return rows[0];
  }

  _writeHostProofHash(proofHash) {
    this.ctx.storage.sql.exec(
      `INSERT INTO room_meta (id, host_proof_hash, next_conn_id)
       VALUES (1, ?, 1)
       ON CONFLICT(id) DO UPDATE SET host_proof_hash = excluded.host_proof_hash`,
      proofHash,
    );
  }

  _allocateConnId() {
    const meta = this._readMeta();
    const current = meta ? Number(meta.next_conn_id) : 1;
    const next = current >= 0x7fffffff ? 1 : current + 1;
    this.ctx.storage.sql.exec(
      `INSERT INTO room_meta (id, host_proof_hash, next_conn_id)
       VALUES (1, NULL, ?)
       ON CONFLICT(id) DO UPDATE SET next_conn_id = excluded.next_conn_id`,
      next,
    );
    return current;
  }

  async fetch(request) {
    if (request.method !== 'GET') {
      return jsonError('METHOD_NOT_ALLOWED', 405);
    }
    const upgrade = request.headers.get('Upgrade') || '';
    if (upgrade.toLowerCase() !== 'websocket') {
      return jsonError('UPGRADE_REQUIRED', 426);
    }

    const url = new URL(request.url);
    const role = url.searchParams.get('role');
    if (role !== 'daemon' && role !== 'client') {
      return jsonError('INVALID_ROLE', 400);
    }

    if (role === 'daemon') {
      return await this._handleDaemonConnect(request);
    }
    return await this._handleClientConnect();
  }

  async _handleDaemonConnect(request) {
    const hostSecret = (request.headers.get('X-SpeedDial-Relay-Host') || '').trim();
    if (!RELAY_HOST_SECRET_RE.test(hostSecret)) {
      return jsonError('MISSING_HOST_PROOF', 401);
    }
    const proofHash = await sha256Hex(hostSecret);
    const meta = this._readMeta();
    if (meta && meta.host_proof_hash) {
      if (!constantTimeEqualHex(meta.host_proof_hash, proofHash)) {
        return jsonError('FORBIDDEN', 403);
      }
    } else {
      this._writeHostProofHash(proofHash);
    }

    if (typeof this.ctx.storage.deleteAlarm === 'function') {
      await this.ctx.storage.deleteAlarm();
    }

    // Replace any previous daemon socket and drop stale client streams so
    // clients establish fresh Noise sessions with the reconnected daemon.
    for (const oldDaemon of this.ctx.getWebSockets('daemon')) {
      safeClose(oldDaemon, RELAY_CLOSE.REPLACED, 'daemon replaced');
    }
    for (const oldClient of this.ctx.getWebSockets('client')) {
      safeClose(oldClient, RELAY_CLOSE.DAEMON_OFFLINE, 'daemon reconnected');
    }

    const pair = this._createWebSocketPair();
    const clientWs = pair[0];
    const serverWs = pair[1];
    this.ctx.acceptWebSocket(serverWs, ['daemon']);
    serverWs.serializeAttachment({ role: 'daemon' });
    safeSend(serverWs, encodeMuxFrame(RELAY_MUX.DAEMON_READY, 0));

    return this._createUpgradeResponse(clientWs);
  }

  async _handleClientConnect() {
    const pair = this._createWebSocketPair();
    const clientWs = pair[0];
    const serverWs = pair[1];

    const daemons = this.ctx.getWebSockets('daemon');
    if (daemons.length === 0) {
      serverWs.accept();
      safeClose(serverWs, RELAY_CLOSE.DAEMON_OFFLINE, 'daemon offline');
      return this._createUpgradeResponse(clientWs);
    }

    const existingClients = this.ctx.getWebSockets('client');
    if (existingClients.length >= MAX_CLIENTS_PER_ROOM) {
      serverWs.accept();
      safeClose(serverWs, RELAY_CLOSE.ROOM_FULL, 'room full');
      return this._createUpgradeResponse(clientWs);
    }

    const connId = this._allocateConnId();
    this.ctx.acceptWebSocket(serverWs, ['client', `c:${connId}`]);
    serverWs.serializeAttachment({ role: 'client', connId });

    const daemon = daemons[0];
    if (!safeSend(daemon, encodeMuxFrame(RELAY_MUX.CLIENT_OPEN, connId))) {
      safeClose(serverWs, RELAY_CLOSE.DAEMON_OFFLINE, 'daemon offline');
    }

    return this._createUpgradeResponse(clientWs);
  }

  async webSocketMessage(ws, message) {
    const attachment = ws.deserializeAttachment();
    if (!attachment || (attachment.role !== 'daemon' && attachment.role !== 'client')) {
      safeClose(ws, 1008, 'unknown socket role');
      return;
    }

    if (typeof message === 'string') {
      if (message === 'ping') {
        safeSend(ws, 'pong');
        return;
      }
      if (message === 'pong') {
        return;
      }
      safeClose(ws, 1003, 'binary frames required');
      return;
    }

    const bytes = toUint8Array(message);
    if (!bytes) {
      safeClose(ws, 1003, 'binary frames required');
      return;
    }
    if (bytes.byteLength > MAX_FRAME_BYTES) {
      safeClose(ws, 1009, 'frame too large');
      return;
    }

    if (attachment.role === 'client') {
      const daemons = this.ctx.getWebSockets('daemon');
      if (daemons.length === 0) {
        safeClose(ws, RELAY_CLOSE.DAEMON_OFFLINE, 'daemon offline');
        return;
      }
      const wrapped = encodeMuxFrame(RELAY_MUX.CLIENT_DATA, attachment.connId, bytes);
      if (!safeSend(daemons[0], wrapped)) {
        safeClose(ws, RELAY_CLOSE.DAEMON_OFFLINE, 'daemon offline');
      }
      return;
    }

    // role === 'daemon'
    const decoded = decodeMuxHeader(bytes);
    if (!decoded) {
      safeClose(ws, 1002, 'malformed mux header');
      return;
    }

    if (decoded.type === RELAY_MUX.PING) {
      safeSend(ws, encodeMuxFrame(RELAY_MUX.PONG, decoded.connId, decoded.payload));
      return;
    }
    if (decoded.type === RELAY_MUX.PONG) {
      return;
    }
    if (decoded.type === RELAY_MUX.CLIENT_DATA) {
      const targets = this.ctx.getWebSockets(`c:${decoded.connId}`);
      if (targets.length === 0) {
        safeSend(ws, encodeMuxFrame(RELAY_MUX.CLIENT_CLOSE, decoded.connId));
        return;
      }
      if (!safeSend(targets[0], decoded.payload)) {
        safeClose(targets[0], 1011, 'delivery failed');
        safeSend(ws, encodeMuxFrame(RELAY_MUX.CLIENT_CLOSE, decoded.connId));
      }
      return;
    }
    if (decoded.type === RELAY_MUX.CLIENT_CLOSE) {
      const targets = this.ctx.getWebSockets(`c:${decoded.connId}`);
      for (const target of targets) {
        safeClose(target, RELAY_CLOSE.REJECTED, 'closed by daemon');
      }
      return;
    }

    safeClose(ws, 1002, 'unknown mux frame type');
  }

  async webSocketClose(ws) {
    await this._handleSocketClosed(ws);
  }

  async webSocketError(ws) {
    await this._handleSocketClosed(ws);
  }

  async _handleSocketClosed(ws) {
    const attachment = ws.deserializeAttachment();
    if (!attachment) return;

    if (attachment.role === 'client') {
      const daemons = this.ctx.getWebSockets('daemon');
      if (daemons.length > 0) {
        safeSend(daemons[0], encodeMuxFrame(RELAY_MUX.CLIENT_CLOSE, attachment.connId));
      }
      return;
    }

    if (attachment.role === 'daemon') {
      // Only drop clients if no replacement daemon socket is active.
      const remainingDaemons = this.ctx
        .getWebSockets('daemon')
        .filter((socket) => socket !== ws);
      if (remainingDaemons.length === 0) {
        for (const client of this.ctx.getWebSockets('client')) {
          safeClose(client, RELAY_CLOSE.DAEMON_OFFLINE, 'daemon disconnected');
        }
        if (typeof this.ctx.storage.setAlarm === 'function') {
          await this.ctx.storage.setAlarm(this._now() + ROOM_IDLE_CLEANUP_MS);
        }
      }
    }
  }

  async alarm() {
    if (
      this.ctx.getWebSockets('daemon').length === 0 &&
      this.ctx.getWebSockets('client').length === 0
    ) {
      this.ctx.storage.sql.exec('DELETE FROM room_meta WHERE id = 1');
    }
  }
}

export async function handleRelayRequest(request, env) {
  const url = new URL(request.url);

  if (url.pathname === '/api/relay/health') {
    if (request.method !== 'GET') {
      return jsonError('METHOD_NOT_ALLOWED', 405);
    }
    return new Response(
      JSON.stringify({
        ok: true,
        protocol: 'noise-nk-v1',
        configured: Boolean(env && env.RELAY_ROOM),
      }),
      {
        status: 200,
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          'Cache-Control': 'no-store',
        },
      },
    );
  }

  const prefix = '/api/relay/v1/';
  if (url.pathname.startsWith(prefix)) {
    const roomId = url.pathname.slice(prefix.length);
    if (!RELAY_ROOM_ID_RE.test(roomId)) {
      return jsonError('INVALID_ROOM_ID', 400);
    }
    if (!env || !env.RELAY_ROOM) {
      return jsonError('RELAY_NOT_CONFIGURED', 503);
    }
    const stub = env.RELAY_ROOM.getByName(roomId);
    return await stub.fetch(request);
  }

  return jsonError('NOT_FOUND', 404);
}
