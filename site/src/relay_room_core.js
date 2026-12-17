const MAX_FRAME_BYTES = 128 * 1024;
const MAX_CLIENTS_PER_ROOM = 64;
const MUX_HEADER_BYTES = 5;
const ROOM_IDLE_CLEANUP_MS = 30 * 24 * 60 * 60 * 1000; // 30 days
const WS_OPEN =
  typeof WebSocket !== 'undefined' && typeof WebSocket.OPEN === 'number'
    ? WebSocket.OPEN
    : 1;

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
  if (!isSocketOpen(ws)) return false;
  try {
    ws.send(data);
    return true;
  } catch {
    return false;
  }
}

function isSocketOpen(ws) {
  if (!ws) return false;
  if (typeof ws.readyState === 'number' && ws.readyState !== WS_OPEN) {
    return false;
  }
  return true;
}

function safeSerializeAttachment(ws, value) {
  try {
    ws.serializeAttachment(value);
  } catch {
    // Socket already closed or detached.
  }
}

function safeDeserializeAttachment(ws) {
  try {
    return ws.deserializeAttachment();
  } catch {
    return null;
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
    this._logFn =
      options.log ||
      ((level, payload) => {
        const line = JSON.stringify(payload);
        if (level === 'warn') {
          console.warn(line);
        } else {
          console.log(line);
        }
      });
    this._schemaReady = false;

    if (
      typeof WebSocketRequestResponsePair !== 'undefined' &&
      typeof this.ctx.setWebSocketAutoResponse === 'function'
    ) {
      this.ctx.setWebSocketAutoResponse(
        new WebSocketRequestResponsePair('ping', 'pong'),
      );
    }
  }

  _log(level, message, fields = {}) {
    this._logFn(level, { message, ...fields });
  }

  _ensureSchema() {
    if (this._schemaReady) return;
    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS room_meta (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        host_proof_hash TEXT,
        next_conn_id INTEGER NOT NULL DEFAULT 1
      )
    `);
    this._schemaReady = true;
  }

  _readMeta() {
    this._ensureSchema();
    const rows = this.ctx.storage.sql
      .exec('SELECT host_proof_hash, next_conn_id FROM room_meta WHERE id = 1')
      .toArray();
    if (rows.length === 0) return null;
    return rows[0];
  }

  _writeHostProofHash(proofHash) {
    this._ensureSchema();
    this.ctx.storage.sql.exec(
      `INSERT INTO room_meta (id, host_proof_hash, next_conn_id)
       VALUES (1, ?, 1)
       ON CONFLICT(id) DO UPDATE SET host_proof_hash = excluded.host_proof_hash`,
      proofHash,
    );
  }

  _allocateConnId() {
    const buf = new Uint32Array(1);
    for (let attempt = 0; attempt < 16; attempt++) {
      crypto.getRandomValues(buf);
      const connId = (buf[0] & 0x7fffffff) || 1;
      if (this.ctx.getWebSockets(`c:${connId}`).length === 0) {
        return connId;
      }
    }
    let fallback = 1;
    while (this.ctx.getWebSockets(`c:${fallback}`).length > 0) {
      fallback = fallback >= 0x7fffffff ? 1 : fallback + 1;
    }
    return fallback;
  }

  _getActiveDaemon(excludeWs = null) {
    const sockets = this.ctx.getWebSockets('daemon');
    for (let i = sockets.length - 1; i >= 0; i--) {
      const ws = sockets[i];
      if (ws === excludeWs || !isSocketOpen(ws)) continue;
      const attachment = safeDeserializeAttachment(ws);
      if (attachment && attachment.role === 'daemon') {
        return ws;
      }
    }
    return null;
  }

  _getActiveClients() {
    return this.ctx.getWebSockets('client').filter((ws) => {
      if (!isSocketOpen(ws)) return false;
      const attachment = safeDeserializeAttachment(ws);
      return Boolean(attachment && attachment.role === 'client');
    });
  }

  _getActiveClient(connId) {
    const sockets = this.ctx.getWebSockets(`c:${connId}`);
    for (let i = sockets.length - 1; i >= 0; i--) {
      const ws = sockets[i];
      if (!isSocketOpen(ws)) continue;
      const attachment = safeDeserializeAttachment(ws);
      if (attachment && attachment.role === 'client') {
        return ws;
      }
    }
    return null;
  }

  _rejectUpgrade(code, reason) {
    const pair = this._createWebSocketPair();
    const clientWs = pair[0];
    const serverWs = pair[1];
    this.ctx.acceptWebSocket(serverWs, ['rejected']);
    safeSerializeAttachment(serverWs, { role: 'closing' });
    safeClose(serverWs, code, reason);
    return this._createUpgradeResponse(clientWs);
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
    return this._handleClientConnect();
  }

  async _handleDaemonConnect(request) {
    const hostSecret = (request.headers.get('X-SpeedDial-Relay-Host') || '').trim();
    if (!RELAY_HOST_SECRET_RE.test(hostSecret)) {
      this._log('warn', 'relay daemon auth failed', { status: 401 });
      return jsonError('MISSING_HOST_PROOF', 401);
    }
    const proofHash = await sha256Hex(hostSecret);
    const meta = this._readMeta();
    if (meta && meta.host_proof_hash) {
      if (!constantTimeEqualHex(meta.host_proof_hash, proofHash)) {
        this._log('warn', 'relay daemon auth failed', { status: 403 });
        return jsonError('FORBIDDEN', 403);
      }
    } else {
      this._writeHostProofHash(proofHash);
    }

    if (typeof this.ctx.storage.deleteAlarm === 'function') {
      await this.ctx.storage.deleteAlarm();
    }

    // Mark and close previous daemon sockets and stale client streams before
    // accepting the replacement daemon. Marking attachments prevents lingering
    // CLOSING sockets from being picked as the active daemon or emitting
    // spurious CLIENT_CLOSE frames to the new daemon.
    let replacedDaemons = 0;
    for (const oldDaemon of this.ctx.getWebSockets('daemon')) {
      safeSerializeAttachment(oldDaemon, { role: 'replaced' });
      safeClose(oldDaemon, RELAY_CLOSE.REPLACED, 'daemon replaced');
      replacedDaemons++;
    }
    let droppedClients = 0;
    for (const oldClient of this.ctx.getWebSockets('client')) {
      safeSerializeAttachment(oldClient, { role: 'closing' });
      safeClose(oldClient, RELAY_CLOSE.DAEMON_OFFLINE, 'daemon reconnected');
      droppedClients++;
    }

    const pair = this._createWebSocketPair();
    const clientWs = pair[0];
    const serverWs = pair[1];
    this.ctx.acceptWebSocket(serverWs, ['daemon']);
    safeSerializeAttachment(serverWs, { role: 'daemon' });
    safeSend(serverWs, encodeMuxFrame(RELAY_MUX.DAEMON_READY, 0));

    this._log('info', 'relay daemon connected', {
      replacedDaemons,
      droppedClients,
    });

    return this._createUpgradeResponse(clientWs);
  }

  _handleClientConnect() {
    const daemon = this._getActiveDaemon();
    if (!daemon) {
      this._log('info', 'relay client rejected', { reason: 'daemon_offline' });
      return this._rejectUpgrade(RELAY_CLOSE.DAEMON_OFFLINE, 'daemon offline');
    }

    const existingClients = this._getActiveClients();
    if (existingClients.length >= MAX_CLIENTS_PER_ROOM) {
      this._log('warn', 'relay client rejected', {
        reason: 'room_full',
        activeClients: existingClients.length,
      });
      return this._rejectUpgrade(RELAY_CLOSE.ROOM_FULL, 'room full');
    }

    const pair = this._createWebSocketPair();
    const clientWs = pair[0];
    const serverWs = pair[1];
    const connId = this._allocateConnId();
    this.ctx.acceptWebSocket(serverWs, ['client', `c:${connId}`]);
    safeSerializeAttachment(serverWs, { role: 'client', connId });

    if (!safeSend(daemon, encodeMuxFrame(RELAY_MUX.CLIENT_OPEN, connId))) {
      this._log('warn', 'relay send failed', {
        direction: 'client_open',
        connId,
      });
      safeSerializeAttachment(serverWs, { role: 'closing' });
      safeClose(serverWs, RELAY_CLOSE.DAEMON_OFFLINE, 'daemon offline');
    } else {
      this._log('info', 'relay client connected', {
        connId,
        activeClients: existingClients.length + 1,
      });
    }

    return this._createUpgradeResponse(clientWs);
  }

  webSocketMessage(ws, message) {
    const attachment = safeDeserializeAttachment(ws);
    if (!attachment) {
      safeClose(ws, 1008, 'unknown socket role');
      return;
    }
    if (attachment.role === 'replaced' || attachment.role === 'closing') {
      return;
    }
    if (attachment.role !== 'daemon' && attachment.role !== 'client') {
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
      const daemon = this._getActiveDaemon();
      if (!daemon) {
        safeSerializeAttachment(ws, { role: 'closing' });
        safeClose(ws, RELAY_CLOSE.DAEMON_OFFLINE, 'daemon offline');
        return;
      }
      const wrapped = encodeMuxFrame(RELAY_MUX.CLIENT_DATA, attachment.connId, bytes);
      if (!safeSend(daemon, wrapped)) {
        this._log('warn', 'relay send failed', {
          direction: 'client_to_daemon',
          connId: attachment.connId,
        });
        safeSerializeAttachment(ws, { role: 'closing' });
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
      const target = this._getActiveClient(decoded.connId);
      if (!target) {
        safeSend(ws, encodeMuxFrame(RELAY_MUX.CLIENT_CLOSE, decoded.connId));
        return;
      }
      if (!safeSend(target, decoded.payload)) {
        this._log('warn', 'relay send failed', {
          direction: 'daemon_to_client',
          connId: decoded.connId,
        });
        safeSerializeAttachment(target, { role: 'closing' });
        safeClose(target, 1011, 'delivery failed');
        safeSend(ws, encodeMuxFrame(RELAY_MUX.CLIENT_CLOSE, decoded.connId));
      }
      return;
    }
    if (decoded.type === RELAY_MUX.CLIENT_CLOSE) {
      const targets = this.ctx.getWebSockets(`c:${decoded.connId}`);
      for (const target of targets) {
        safeSerializeAttachment(target, { role: 'closing' });
        safeClose(target, RELAY_CLOSE.REJECTED, 'closed by daemon');
      }
      return;
    }

    safeClose(ws, 1002, 'unknown mux frame type');
  }

  async webSocketClose(ws, code, reason, wasClean) {
    await this._handleSocketClosed(ws, { code, reason, wasClean });
  }

  async webSocketError(ws, error) {
    await this._handleSocketClosed(ws, {
      error: error instanceof Error ? error.message : String(error ?? 'socket error'),
    });
  }

  async _handleSocketClosed(ws, details = {}) {
    const attachment = safeDeserializeAttachment(ws);
    if (!attachment) return;
    if (attachment.role === 'replaced' || attachment.role === 'closing') {
      return;
    }

    this._log(details.error ? 'warn' : 'info', 'relay socket closed', {
      role: attachment.role,
      connId: attachment.connId ?? null,
      code: details.code ?? null,
      reason: details.reason || null,
      wasClean: details.wasClean ?? null,
      error: details.error ?? null,
    });

    if (attachment.role === 'client') {
      const daemon = this._getActiveDaemon();
      if (daemon) {
        safeSend(daemon, encodeMuxFrame(RELAY_MUX.CLIENT_CLOSE, attachment.connId));
      }
      return;
    }

    if (attachment.role === 'daemon') {
      // Only drop clients if no replacement daemon socket is active.
      if (!this._getActiveDaemon(ws)) {
        for (const client of this.ctx.getWebSockets('client')) {
          safeSerializeAttachment(client, { role: 'closing' });
          safeClose(client, RELAY_CLOSE.DAEMON_OFFLINE, 'daemon disconnected');
        }
        if (typeof this.ctx.storage.setAlarm === 'function') {
          await this.ctx.storage.setAlarm(this._now() + ROOM_IDLE_CLEANUP_MS);
        }
      }
    }
  }

  async alarm() {
    if (!this._getActiveDaemon() && this._getActiveClients().length === 0) {
      this._ensureSchema();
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
