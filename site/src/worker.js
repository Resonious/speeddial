import { DurableObject } from 'cloudflare:workers';

import worker from './index.js';
import { RelayRoomCore } from './relay_room_core.js';

export class RelayRoom extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this._core = new RelayRoomCore(ctx, env);
  }

  fetch(request) {
    return this._core.fetch(request);
  }

  webSocketMessage(ws, message) {
    return this._core.webSocketMessage(ws, message);
  }

  webSocketClose(ws, code, reason, wasClean) {
    return this._core.webSocketClose(ws, code, reason, wasClean);
  }

  webSocketError(ws, error) {
    return this._core.webSocketError(ws, error);
  }

  alarm() {
    return this._core.alarm();
  }
}

export default worker;
