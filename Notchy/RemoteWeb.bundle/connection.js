// The live WebSocket: handshake, keepalive and reconnects. No DOM use, so the
// Node test client can drive it too.

import {
  APP_VERSION,
  PLATFORM,
  PROTOCOL_VERSION,
  parseBinaryFrame,
  signChallenge,
} from "./protocol.js";

const BACKOFF_SECONDS = [1, 2, 5, 10, 30];
const PING_INTERVAL_MS = 20000;
const SILENCE_LIMIT_MS = 50000; // the server answers every ping; nothing for this long means a dead socket
const HANDSHAKE_TIMEOUT_MS = 15000;
const NUDGE_TIMEOUT_MS = 5000;

// Errors that retrying won't fix.
const FATAL_CODES = new Set(["unknown_device", "unsupported_version", "no_key"]);

export class Connection {
  // getCredentials: async () => ({deviceId, privateKey}) or null.
  constructor({ url, host, getCredentials, WebSocketImpl = globalThis.WebSocket }) {
    this.url = url;
    this.host = host;
    this.getCredentials = getCredentials;
    this.WebSocketImpl = WebSocketImpl;
    this.listeners = new Map();
    this.ws = null;
    this.state = "idle"; // idle, connecting, authenticating, ready, waiting, stopped
    this.attempt = 0;
    this.retryTimer = null;
    this.pingTimer = null;
    this.handshakeTimer = null;
    this.nudgeTimer = null;
    this.lastReceived = 0;
    this.lastError = null;
    this.retryAt = 0;
    this.serverClockOffset = 0; // server ms minus local ms
    this.ready = null;
  }

  on(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, new Set());
    this.listeners.get(type).add(fn);
    return () => this.listeners.get(type).delete(fn);
  }

  emit(type, value) {
    for (const fn of this.listeners.get(type) || []) {
      try {
        fn(value);
      } catch (err) {
        console.error(err);
      }
    }
  }

  setState(state) {
    this.state = state;
    this.emit("status", { state, error: this.lastError, retryAt: this.retryAt, attempt: this.attempt });
  }

  get isReady() {
    return this.state === "ready";
  }

  start() {
    if (this.state !== "idle" && this.state !== "stopped") return;
    this.attempt = 0;
    this.lastError = null;
    this.connect();
  }

  stop() {
    this.clearTimers();
    this.dropSocket();
    this.setState("stopped");
  }

  // Called when the page becomes visible or the network comes back: reconnect
  // now instead of waiting out the backoff, or check a socket that may have
  // died while the page was suspended.
  nudge() {
    if (this.state === "waiting") {
      this.connect();
    } else if (this.state === "ready") {
      const sentAt = Date.now();
      this.send({ type: "ping" });
      clearTimeout(this.nudgeTimer);
      this.nudgeTimer = setTimeout(() => {
        if (this.state === "ready" && this.lastReceived < sentAt) this.fail("No answer from the Mac", true);
      }, NUDGE_TIMEOUT_MS);
    }
  }

  send(message) {
    if (!this.ws || this.state !== "ready") return false;
    try {
      this.ws.send(JSON.stringify(message));
      return true;
    } catch {
      return false;
    }
  }

  sendBinary(bytes) {
    if (!this.ws || this.state !== "ready") return false;
    try {
      this.ws.send(bytes);
      return true;
    } catch {
      return false;
    }
  }

  // Server time now, in ms, using the clock offset from the last challenge.
  serverNow() {
    return Date.now() + this.serverClockOffset;
  }

  clearTimers() {
    clearTimeout(this.retryTimer);
    clearInterval(this.pingTimer);
    clearTimeout(this.handshakeTimer);
    clearTimeout(this.nudgeTimer);
    this.retryTimer = this.pingTimer = this.handshakeTimer = this.nudgeTimer = null;
  }

  dropSocket() {
    const ws = this.ws;
    this.ws = null;
    if (!ws) return;
    ws.onopen = ws.onmessage = ws.onclose = ws.onerror = null;
    try {
      ws.close();
    } catch {
      // already closed
    }
  }

  connect() {
    this.clearTimers();
    this.dropSocket();
    this.ready = null;
    this.retryAt = 0;
    this.setState("connecting");
    let ws;
    try {
      ws = new this.WebSocketImpl(this.url);
    } catch (err) {
      this.fail("Couldn't open a connection: " + (err && err.message), false);
      return;
    }
    ws.binaryType = "arraybuffer";
    this.ws = ws;
    this.handshakeTimer = setTimeout(() => this.fail("The Mac didn't answer in time", false), HANDSHAKE_TIMEOUT_MS);

    ws.onopen = async () => {
      if (ws !== this.ws) return;
      const creds = await this.getCredentials();
      if (ws !== this.ws) return;
      if (!creds) {
        this.fatal("no_key", "This browser isn't paired.");
        return;
      }
      this.creds = creds;
      this.setState("authenticating");
      ws.send(JSON.stringify({
        type: "hello",
        deviceId: creds.deviceId,
        protocolVersion: PROTOCOL_VERSION,
        appVersion: APP_VERSION,
        platform: PLATFORM,
      }));
    };

    ws.onmessage = (event) => {
      if (ws !== this.ws) return;
      this.lastReceived = Date.now();
      if (typeof event.data === "string") {
        let message;
        try {
          message = JSON.parse(event.data);
        } catch {
          return;
        }
        if (message && typeof message.type === "string") this.handleMessage(ws, message);
      } else {
        const frame = parseBinaryFrame(event.data);
        if (frame && this.state === "ready") this.emit("binary", frame);
      }
    };

    ws.onerror = () => {
      // onclose follows and handles the retry.
    };

    ws.onclose = (event) => {
      if (ws !== this.ws) return;
      const reason = this.lastError || (this.state === "ready" ? "Connection lost" : "Couldn't connect to the Mac");
      this.fail(reason + (event && event.code && event.code !== 1000 && event.code !== 1005 ? ` (${event.code})` : ""), false);
    };
  }

  async handleMessage(ws, message) {
    switch (message.type) {
      case "challenge": {
        if (typeof message.serverTime === "number") this.serverClockOffset = message.serverTime * 1000 - Date.now();
        let signature;
        try {
          signature = await signChallenge(this.creds.privateKey, message.nonce, this.creds.deviceId, this.host);
        } catch (err) {
          this.fatal("no_key", "The device key is missing or unusable. Pair this browser again.");
          return;
        }
        if (ws !== this.ws) return;
        ws.send(JSON.stringify({ type: "auth", signature }));
        return;
      }
      case "ready":
        clearTimeout(this.handshakeTimer);
        this.ready = message;
        this.attempt = 0;
        this.lastError = null;
        this.setState("ready");
        this.pingTimer = setInterval(() => {
          if (Date.now() - this.lastReceived > SILENCE_LIMIT_MS) {
            this.fail("The Mac stopped answering", false);
            return;
          }
          this.send({ type: "ping" });
        }, PING_INTERVAL_MS);
        this.emit("ready", message);
        return;
      case "pong":
        return;
      case "error":
        if (this.state !== "ready") {
          if (FATAL_CODES.has(message.code)) {
            this.fatal(message.code, message.message);
          } else {
            // auth_failed and the like: the server closes the socket; retry with backoff.
            this.lastError = message.message || message.code;
          }
          return;
        }
        this.emit("message", message);
        return;
      default:
        if (this.state === "ready") this.emit("message", message);
    }
  }

  // Socket is gone or unusable: schedule a reconnect.
  fail(reason, immediate) {
    this.clearTimers();
    this.dropSocket();
    this.ready = null;
    this.lastError = reason;
    if (this.state === "stopped") return;
    const delay = immediate ? 0 : BACKOFF_SECONDS[Math.min(this.attempt, BACKOFF_SECONDS.length - 1)] * 1000;
    this.attempt++;
    this.retryAt = Date.now() + delay;
    this.setState("waiting");
    this.retryTimer = setTimeout(() => this.connect(), delay);
  }

  fatal(code, message) {
    this.clearTimers();
    this.dropSocket();
    this.ready = null;
    this.lastError = message || code;
    this.setState("stopped");
    this.emit("fatal", { code, message: message || code });
  }
}
