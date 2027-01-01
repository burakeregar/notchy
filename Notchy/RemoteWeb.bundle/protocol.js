// Protocol helpers shared by the page and the Node test client. No DOM use here.
// Wire format: docs/remote-protocol.md (version 1).

export const PROTOCOL_VERSION = 1;
export const APP_VERSION = "web-1.0";
export const PLATFORM = "web";

const encoder = new TextEncoder();
const decoder = new TextDecoder();

export function utf8(text) {
  return encoder.encode(text);
}

export function fromUtf8(bytes) {
  return decoder.decode(bytes);
}

export function b64encode(buffer) {
  const bytes = buffer instanceof Uint8Array ? buffer : new Uint8Array(buffer);
  let binary = "";
  for (let i = 0; i < bytes.length; i += 0x8000) {
    binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
  }
  return btoa(binary);
}

export function b64decode(text) {
  const binary = atob(text);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

// Pairing codes: 10 Crockford base32 characters, shown as XXXXX-XXXXX.
// Same rules as RemoteProtocol.normalizePairingCode.
export function normalizePairingCode(raw) {
  let out = "";
  for (const ch of String(raw || "").toUpperCase()) {
    if (ch === "-" || ch === " " || ch === "_") continue;
    if (ch === "O") out += "0";
    else if (ch === "I" || ch === "L") out += "1";
    else if (/[0-9A-Z]/.test(ch)) out += ch;
  }
  return out;
}

export function formatPairingCode(code) {
  const c = normalizePairingCode(code);
  return c.length > 5 ? c.slice(0, 5) + "-" + c.slice(5, 10) : c;
}

// UUID string (any case) -> 16 bytes in string order, as Swift's UUID.uuid.
export function uuidToBytes(uuid) {
  const hex = String(uuid).replace(/-/g, "");
  if (!/^[0-9a-fA-F]{32}$/.test(hex)) throw new Error("bad uuid: " + uuid);
  const bytes = new Uint8Array(16);
  for (let i = 0; i < 16; i++) bytes[i] = parseInt(hex.substr(i * 2, 2), 16);
  return bytes;
}

export function bytesToUuid(bytes) {
  const hex = Array.from(bytes.subarray(0, 16), (b) => b.toString(16).padStart(2, "0")).join("").toUpperCase();
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

export function sameUuidBytes(a, b) {
  if (!a || !b || a.length < 16 || b.length < 16) return false;
  for (let i = 0; i < 16; i++) if (a[i] !== b[i]) return false;
  return true;
}

// Binary frame: 16 raw bytes of the tab UUID, then the payload.
export function makeBinaryFrame(tabBytes, payload) {
  const frame = new Uint8Array(16 + payload.length);
  frame.set(tabBytes.subarray(0, 16), 0);
  frame.set(payload, 16);
  return frame;
}

export function parseBinaryFrame(buffer) {
  const bytes = buffer instanceof Uint8Array ? buffer : new Uint8Array(buffer);
  if (bytes.length < 16) return null;
  return { tabBytes: bytes.subarray(0, 16), payload: bytes.subarray(16) };
}

export function challengeMessage(nonce, deviceId, host) {
  return utf8(`notchy-remote-v1\n${nonce}\n${deviceId}\n${host}`);
}

const ECDSA_KEY = { name: "ECDSA", namedCurve: "P-256" };
const ECDSA_SIGN = { name: "ECDSA", hash: "SHA-256" };

// The private key is not extractable; a CryptoKeyPair survives IndexedDB's
// structured clone with that property intact.
export function generateDeviceKey() {
  return crypto.subtle.generateKey(ECDSA_KEY, false, ["sign", "verify"]);
}

// X9.63 uncompressed point (65 bytes), base64.
export async function exportPublicKey(keyPair) {
  return b64encode(await crypto.subtle.exportKey("raw", keyPair.publicKey));
}

// WebCrypto ECDSA signatures are already raw r||s (64 bytes).
export async function signChallenge(privateKey, nonce, deviceId, host) {
  const sig = await crypto.subtle.sign(ECDSA_SIGN, privateKey, challengeMessage(nonce, deviceId, host));
  return b64encode(sig);
}

export class PairError extends Error {
  constructor(code, message, status) {
    super(message || code);
    this.code = code;
    this.status = status;
  }
}

// POST /v1/pair. Returns {deviceId, macName, ownerLogin}.
export async function pairDevice({ baseUrl = "", code, deviceName, keyPair, scope = "full", fetchImpl = fetch }) {
  const body = {
    code: normalizePairingCode(code),
    publicKey: await exportPublicKey(keyPair),
    deviceName,
    platform: PLATFORM,
    scope,
  };
  let response;
  try {
    response = await fetchImpl(baseUrl + "/v1/pair", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
      cache: "no-store",
    });
  } catch (err) {
    throw new PairError("network", "Couldn't reach the Mac. Check that Tailscale is connected and Remote access is on.");
  }
  let json = null;
  try {
    json = await response.json();
  } catch {
    json = null;
  }
  if (!response.ok || !json || typeof json.deviceId !== "string") {
    const code = (json && json.error) || (response.status === 403 ? "forbidden" : "bad_response");
    throw new PairError(code, (json && json.message) || pairErrorText(code, response.status), response.status);
  }
  return json;
}

function pairErrorText(code, status) {
  switch (code) {
    case "invalid_code": return "That code is wrong, used or expired. Make a new one on the Mac.";
    case "too_many_attempts": return "Too many wrong attempts. Make a new code on the Mac.";
    case "forbidden": return "The Mac refused this request (wrong Tailscale login?).";
    default: return `Pairing failed (HTTP ${status}).`;
  }
}
