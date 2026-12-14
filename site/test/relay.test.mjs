import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import worker, { handleRelayRequest } from '../src/index.js';
import {
  RELAY_CLOSE,
  RELAY_MUX,
  RelayRoomCore,
  decodeMuxHeader,
  encodeMuxFrame,
} from '../src/relay_room_core.js';

class FakeWebSocket {
  constructor() {
    this.sent = [];
    this.closed = null;
    this.accepted = false;
    this._attachment = null;
    this.peer = null;
  }

  accept() {
    this.accepted = true;
  }

  send(data) {
    if (this.closed) throw new Error('socket closed');
    const copy = data instanceof Uint8Array ? new Uint8Array(data) : data;
    this.sent.push(copy);
  }

  close(code = 1000, reason = '') {
    if (this.closed) return;
    this.closed = { code, reason };
    if (this._onClose) this._onClose(this);
  }

  serializeAttachment(value) {
    this._attachment = JSON.parse(JSON.stringify(value));
  }

  deserializeAttachment() {
    return this._attachment ? JSON.parse(JSON.stringify(this._attachment)) : null;
  }
}

function makeFakeRoom(options = {}) {
  const metaRow = { value: null };
  const sockets = [];
  let alarmAt = null;

  const ctx = {
    blockConcurrencyWhile(fn) {
      return fn();
    },
    acceptWebSocket(ws, tags = []) {
      ws.accepted = true;
      const entry = { ws, tags: [...tags] };
      ws._onClose = () => {
        const idx = sockets.indexOf(entry);
        if (idx >= 0) sockets.splice(idx, 1);
      };
      sockets.push(entry);
    },
    getWebSockets(tag) {
      return sockets
        .filter((e) => !e.ws.closed && (!tag || e.tags.includes(tag)))
        .map((e) => e.ws);
    },
    storage: {
      sql: {
        exec(query, ...params) {
          if (query.includes('CREATE TABLE')) {
            return { toArray: () => [] };
          }
          if (query.includes('SELECT host_proof_hash')) {
            return { toArray: () => (metaRow.value ? [{ ...metaRow.value }] : []) };
          }
          if (query.includes('SET host_proof_hash')) {
            metaRow.value = {
              host_proof_hash: params[0],
              next_conn_id: metaRow.value ? metaRow.value.next_conn_id : 1,
            };
            return { toArray: () => [] };
          }
          if (query.includes('SET next_conn_id')) {
            metaRow.value = {
              host_proof_hash: metaRow.value ? metaRow.value.host_proof_hash : null,
              next_conn_id: params[0],
            };
            return { toArray: () => [] };
          }
          if (query.includes('DELETE FROM room_meta')) {
            metaRow.value = null;
            return { toArray: () => [] };
          }
          throw new Error(`Unexpected SQL: ${query}`);
        },
      },
      async setAlarm(ts) {
        alarmAt = ts;
      },
      async deleteAlarm() {
        alarmAt = null;
      },
    },
  };

  let lastServerWs = null;
  const room = new RelayRoomCore(
    ctx,
    {},
    {
      createWebSocketPair() {
        const client = new FakeWebSocket();
        const server = new FakeWebSocket();
        client.peer = server;
        server.peer = client;
        lastServerWs = server;
        return [client, server];
      },
      createUpgradeResponse(webSocket) {
        return { status: 101, webSocket, serverWebSocket: lastServerWs };
      },
      now: options.now || (() => 1_700_000_000_000),
    },
  );

  return {
    room,
    ctx,
    getMeta: () => metaRow.value,
    getAlarm: () => alarmAt,
  };
}

const VALID_ROOM = 'abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG';
const HOST_SECRET_A = 'HostSecret_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const HOST_SECRET_B = 'HostSecret_BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';

function wsUpgradeRequest(path, headers = {}) {
  return new Request(`https://speeddial.sh${path}`, {
    method: 'GET',
    headers: {
      Upgrade: 'websocket',
      ...headers,
    },
  });
}

describe('speeddial.sh anonymous Noise relay', () => {
  it('answers health and validates room IDs on worker routes', async () => {
    const healthOff = await handleRelayRequest(
      new Request('https://speeddial.sh/api/relay/health'),
      {},
    );
    assert.equal(healthOff.status, 200);
    assert.deepEqual(await healthOff.json(), {
      ok: true,
      protocol: 'noise-nk-v1',
      configured: false,
    });

    const badRoom = await worker.fetch(
      wsUpgradeRequest('/api/relay/v1/short?role=client'),
      { RELAY_ROOM: { getByName: () => { throw new Error('should not route'); } } },
    );
    assert.equal(badRoom.status, 400);

    let routedRoom = null;
    const routed = await worker.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=client`),
      {
        RELAY_ROOM: {
          getByName(name) {
            routedRoom = name;
            return {
              async fetch() {
                return new Response('ok', { status: 200 });
              },
            };
          },
        },
      },
    );
    assert.equal(routed.status, 200);
    assert.equal(routedRoom, VALID_ROOM);
  });

  it('closes client immediately with 4404 when daemon is offline', async () => {
    const { room } = makeFakeRoom();
    const res = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=client`),
    );
    assert.equal(res.status, 101);
    assert.deepEqual(res.serverWebSocket.closed, {
      code: RELAY_CLOSE.DAEMON_OFFLINE,
      reason: 'daemon offline',
    });
  });

  it('pins daemon host proof hash and rejects hijackers with 403', async () => {
    const { room, getMeta } = makeFakeRoom();

    // Missing host secret -> 401.
    const missing = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=daemon`),
    );
    assert.equal(missing.status, 401);

    // First daemon claims the room and gets DAEMON_READY.
    const d1 = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=daemon`, {
        'X-SpeedDial-Relay-Host': HOST_SECRET_A,
      }),
    );
    assert.equal(d1.status, 101);
    assert.ok(getMeta().host_proof_hash);
    assert.equal(d1.serverWebSocket.sent.length, 1);
    assert.equal(decodeMuxHeader(d1.serverWebSocket.sent[0]).type, RELAY_MUX.DAEMON_READY);

    // Different host secret -> 403 Forbidden (cannot hijack daemon slot).
    const hijack = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=daemon`, {
        'X-SpeedDial-Relay-Host': HOST_SECRET_B,
      }),
    );
    assert.equal(hijack.status, 403);
    assert.equal(d1.serverWebSocket.closed, null);

    // Same daemon reconnecting replaces old socket cleanly.
    const d2 = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=daemon`, {
        'X-SpeedDial-Relay-Host': HOST_SECRET_A,
      }),
    );
    assert.equal(d2.status, 101);
    assert.equal(d1.serverWebSocket.closed.code, RELAY_CLOSE.REPLACED);
  });

  it('multiplexes opaque binary frames between daemon and multiple clients', async () => {
    const { room } = makeFakeRoom();
    const daemonRes = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=daemon`, {
        'X-SpeedDial-Relay-Host': HOST_SECRET_A,
      }),
    );
    const daemonWs = daemonRes.serverWebSocket;
    daemonWs.sent.length = 0;

    // Two concurrent clients connect.
    const c1Res = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=client`),
    );
    const c2Res = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=client`),
    );
    const c1Ws = c1Res.serverWebSocket;
    const c2Ws = c2Res.serverWebSocket;

    assert.equal(daemonWs.sent.length, 2);
    const open1 = decodeMuxHeader(daemonWs.sent[0]);
    const open2 = decodeMuxHeader(daemonWs.sent[1]);
    assert.equal(open1.type, RELAY_MUX.CLIENT_OPEN);
    assert.equal(open2.type, RELAY_MUX.CLIENT_OPEN);
    assert.notEqual(open1.connId, open2.connId);

    // Client 1 sends opaque Noise message 1 -> daemon receives muxed CLIENT_DATA.
    const msg1 = new Uint8Array([10, 20, 30, 40]);
    await room.webSocketMessage(c1Ws, msg1);
    const forwarded = decodeMuxHeader(daemonWs.sent[2]);
    assert.equal(forwarded.type, RELAY_MUX.CLIENT_DATA);
    assert.equal(forwarded.connId, open1.connId);
    assert.deepEqual(forwarded.payload, msg1);

    // Daemon replies to Client 2 -> only Client 2 receives unwrapped bytes.
    const reply2 = new Uint8Array([99, 98, 97]);
    await room.webSocketMessage(
      daemonWs,
      encodeMuxFrame(RELAY_MUX.CLIENT_DATA, open2.connId, reply2),
    );
    assert.equal(c1Ws.sent.length, 0);
    assert.equal(c2Ws.sent.length, 1);
    assert.deepEqual(c2Ws.sent[0], reply2);

    // Daemon rejects Client 1 (e.g. invalid Noise handshake tag).
    await room.webSocketMessage(
      daemonWs,
      encodeMuxFrame(RELAY_MUX.CLIENT_CLOSE, open1.connId),
    );
    assert.equal(c1Ws.closed.code, RELAY_CLOSE.REJECTED);
    assert.equal(c2Ws.closed, null);

    // Client 2 disconnects -> daemon receives CLIENT_CLOSE.
    c2Ws.close(1000, 'bye');
    await room.webSocketClose(c2Ws);
    const closeNotice = decodeMuxHeader(daemonWs.sent[3]);
    assert.equal(closeNotice.type, RELAY_MUX.CLIENT_CLOSE);
    assert.equal(closeNotice.connId, open2.connId);
  });

  it('closes clients and schedules idle room cleanup alarm when daemon disconnects', async () => {
    const { room, getMeta, getAlarm } = makeFakeRoom({ now: () => 1_000_000 });
    const daemonRes = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=daemon`, {
        'X-SpeedDial-Relay-Host': HOST_SECRET_A,
      }),
    );
    const clientRes = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=client`),
    );

    daemonRes.serverWebSocket.close(1001, 'going away');
    await room.webSocketClose(daemonRes.serverWebSocket);

    assert.equal(clientRes.serverWebSocket.closed.code, RELAY_CLOSE.DAEMON_OFFLINE);
    assert.ok(getAlarm() > 1_000_000);
    assert.ok(getMeta().host_proof_hash);

    // Alarm clears abandoned room metadata when idle.
    await room.alarm();
    assert.equal(getMeta(), null);
  });

  it('rejects oversized frames and non-ping text frames', async () => {
    const { room } = makeFakeRoom();
    const daemonRes = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=daemon`, {
        'X-SpeedDial-Relay-Host': HOST_SECRET_A,
      }),
    );
    const clientRes = await room.fetch(
      wsUpgradeRequest(`/api/relay/v1/${VALID_ROOM}?role=client`),
    );

    // Text ping gets pong.
    await room.webSocketMessage(clientRes.serverWebSocket, 'ping');
    assert.equal(clientRes.serverWebSocket.sent[0], 'pong');

    // Oversized binary frame -> 1009 close.
    await room.webSocketMessage(
      clientRes.serverWebSocket,
      new Uint8Array(129 * 1024),
    );
    assert.equal(clientRes.serverWebSocket.closed.code, 1009);

    // Arbitrary text frame on daemon -> 1003 close.
    await room.webSocketMessage(daemonRes.serverWebSocket, 'not-binary');
    assert.equal(daemonRes.serverWebSocket.closed.code, 1003);
  });
});
