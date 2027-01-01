// Notchy remote web client: screens, state and wiring.

import { $, h, clear, setText, keepFocus, toast, formatDuration, formatClock, formatDate } from "./dom.js";
import {
  PairError,
  formatPairingCode,
  generateDeviceKey,
  makeBinaryFrame,
  normalizePairingCode,
  pairDevice,
  sameUuidBytes,
  utf8,
  uuidToBytes,
} from "./protocol.js";
import { Connection } from "./connection.js";
import { clearPairing, getPref, loadPairing, savePairing, setPref } from "./storage.js";
import { TerminalPane } from "./terminal.js";

const GROUP_COLORS = {
  blue: "#0a84ff",
  purple: "#bf5af2",
  pink: "#ff375f",
  red: "#ff453a",
  orange: "#ff9f0a",
  yellow: "#ffd60a",
  cyan: "#64d2ff",
};

const app = {
  pairing: null,
  conn: null,
  ready: null, // the server's ready message
  state: { tabs: [], groups: [], mac: null },
  openTabId: null,
  openTabBytes: null,
  termMode: null, // "view" / "control" from the last snapshot, null before it
  termController: null,
  userReleased: false,
  exited: false,
  pane: null,
  ctrlArmed: false,
  pendingCreateAt: 0,
  knownTabIds: new Set(),
  pushedHistory: false,
};

// ---------------------------------------------------------------- startup

async function main() {
  installViewportTracking();
  wireStaticControls();
  const code = codeFromLocation();
  app.pairing = await loadPairing();
  if (code || !app.pairing) {
    showPairScreen(code);
  } else {
    startSession();
  }
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible" && app.conn) app.conn.nudge();
  });
  window.addEventListener("online", () => app.conn && app.conn.nudge());
  window.addEventListener("pageshow", (e) => {
    if (e.persisted && app.conn) app.conn.nudge();
  });
  setInterval(tick, 1000);
}

function codeFromLocation() {
  const hash = decodeURIComponent(location.hash.replace(/^#/, ""));
  const code = normalizePairingCode(hash);
  return code.length >= 8 ? code : "";
}

function showScreen(id) {
  for (const s of document.querySelectorAll(".screen")) s.hidden = s.id !== id;
}

// iOS Safari doesn't shrink the layout viewport for the keyboard; size the app
// to the visual viewport instead so the key bar sits right above the keyboard.
function installViewportTracking() {
  const root = document.documentElement;
  const vv = window.visualViewport;
  const update = () => {
    const height = vv ? vv.height : window.innerHeight;
    const top = vv ? vv.offsetTop : 0;
    root.style.setProperty("--app-height", height + "px");
    root.style.setProperty("--app-top", top + "px");
    root.classList.toggle("keyboard", !!vv && window.innerHeight - vv.height > 120);
    if (window.scrollY !== 0 && !vv) window.scrollTo(0, 0);
  };
  update();
  if (vv) {
    vv.addEventListener("resize", update);
    vv.addEventListener("scroll", update);
  }
  window.addEventListener("resize", update);
  window.addEventListener("orientationchange", () => setTimeout(update, 300));
}

// ---------------------------------------------------------------- pairing

function defaultDeviceName() {
  const ua = navigator.userAgent;
  const browser = /CriOS|Chrome/.test(ua) ? "Chrome" : /FxiOS|Firefox/.test(ua) ? "Firefox" : /Safari/.test(ua) ? "Safari" : "Browser";
  let device = "Mac";
  if (/iPhone/.test(ua)) device = "iPhone";
  else if (/iPad/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1)) device = "iPad";
  else if (/Android/.test(ua)) device = "Android";
  else if (/Windows/.test(ua)) device = "Windows";
  else if (/Linux/.test(ua)) device = "Linux";
  const standalone = navigator.standalone || matchMedia("(display-mode: standalone)").matches;
  return `${browser} on ${device}${standalone ? " (Home Screen)" : ""}`;
}

function showPairScreen(code, reason) {
  if (app.conn) {
    app.conn.stop();
    app.conn = null;
  }
  closeTerminal(false);
  hideMacSheet();
  const codeInput = $("#pair-code");
  const nameInput = $("#pair-name");
  codeInput.value = code ? formatPairingCode(code) : "";
  if (!nameInput.value) nameInput.value = (app.pairing && app.pairing.deviceName) || defaultDeviceName();
  const err = $("#pair-error");
  err.hidden = !reason;
  err.textContent = reason || "";
  const notes = [];
  if (app.pairing) notes.push(`This browser is paired with ${app.pairing.macName || "a Mac"}. Pairing again replaces that pairing.`);
  if (navigator.standalone) notes.push("The Home Screen app keeps its own pairing, separate from Safari.");
  const note = $("#pair-note");
  note.textContent = notes.join(" ");
  note.hidden = notes.length === 0;
  $("#pair-cancel").hidden = !app.pairing;
  showScreen("screen-pair");
  if (!code) setTimeout(() => codeInput.focus(), 50);
}

async function submitPairing(event) {
  event.preventDefault();
  const button = $("#pair-submit");
  const err = $("#pair-error");
  const code = normalizePairingCode($("#pair-code").value);
  const deviceName = $("#pair-name").value.trim() || defaultDeviceName();
  err.hidden = true;
  if (code.length !== 10) {
    err.textContent = "The code has 10 letters and digits, like 7K3QM-X9D2A.";
    err.hidden = false;
    return;
  }
  if (!globalThis.crypto || !crypto.subtle) {
    err.textContent = "This page needs a secure (https) connection to create a device key.";
    err.hidden = false;
    return;
  }
  button.disabled = true;
  button.textContent = "Pairing…";
  try {
    const keyPair = await generateDeviceKey();
    const result = await pairDevice({ code, deviceName, keyPair, scope: "full" });
    const record = {
      deviceId: result.deviceId,
      macName: result.macName || "Mac",
      ownerLogin: result.ownerLogin || null,
      deviceName,
      host: location.host,
      pairedAt: Date.now(),
      keyPair,
    };
    try {
      await savePairing(record);
    } catch (e) {
      throw new PairError("storage", "Paired, but this browser couldn't store the device key (private browsing?). Use a normal window and pair again.");
    }
    app.pairing = record;
    history.replaceState(null, "", "/");
    toast(`Paired with ${record.macName}`);
    startSession();
  } catch (e) {
    err.textContent = e instanceof PairError ? e.message : "Pairing failed: " + (e && e.message ? e.message : String(e));
    err.hidden = false;
  } finally {
    button.disabled = false;
    button.textContent = "Pair";
  }
}

async function forgetPairing() {
  if (!confirm("Forget this pairing? You'll need a new code from the Mac to connect again.")) return;
  await clearPairing();
  app.pairing = null;
  showPairScreen("");
}

// ---------------------------------------------------------------- session

function startSession() {
  setText($("#mac-name"), app.pairing.macName || "Notchy");
  showScreen("screen-tabs");
  renderTabs();
  if (app.conn) app.conn.stop();
  const conn = new Connection({
    url: (location.protocol === "https:" ? "wss://" : "ws://") + location.host + "/v1/ws",
    host: location.host,
    getCredentials: async () => {
      const p = app.pairing;
      return p ? { deviceId: p.deviceId, privateKey: p.keyPair.privateKey } : null;
    },
  });
  app.conn = conn;
  conn.on("status", renderConnection);
  conn.on("ready", onReady);
  conn.on("message", onMessage);
  conn.on("binary", onBinary);
  conn.on("fatal", onFatal);
  conn.start();
}

function onReady(ready) {
  app.ready = ready;
  const viewOnly = ready.scope === "view";
  document.body.classList.toggle("view-only", viewOnly);
  if (app.pane) app.pane.setInputEnabled(!viewOnly);
  if (app.openTabId) attachOpenTab(true);
}

function onFatal({ code, message }) {
  if (code === "no_key") {
    clearPairing().then(() => {
      app.pairing = null;
      showPairScreen("", message);
    });
    return;
  }
  if (code === "unknown_device") {
    // The stored key is kept: pairing again replaces it, and if this answer didn't come
    // from the real Mac, reloading later reconnects with it.
    app.pairing = null;
    showPairScreen("", "This browser's pairing was removed on the Mac. Pair it again.");
    return;
  }
  renderConnection({ state: "stopped", error: message });
}

function onMessage(msg) {
  switch (msg.type) {
    case "state":
      app.state = {
        tabs: Array.isArray(msg.tabs) ? msg.tabs : [],
        groups: Array.isArray(msg.groups) ? msg.groups : [],
        mac: msg.mac || null,
      };
      onState();
      break;
    case "terminal.snapshot":
      if (msg.tab && app.openTabId && msg.tab.toUpperCase() === app.openTabId) onSnapshot(msg);
      break;
    case "terminal.exited":
      if (msg.tab && app.openTabId && msg.tab.toUpperCase() === app.openTabId) {
        app.exited = true;
        showTermNotice("The shell in this tab ended.");
      }
      break;
    case "install":
      if (msg.url) {
        toast("Opening the installer…");
        location.href = msg.url;
      }
      break;
    case "error":
      onServerError(msg);
      break;
  }
}

function onServerError(msg) {
  const text = msg.message || msg.code || "Request failed";
  switch (msg.code) {
    case "no_build": {
      const hint = $("#install-hint");
      hint.textContent = "The Mac has no iPhone build to serve. On the Mac, run scripts/build-mobile.sh, then try again.";
      hint.hidden = false;
      toast("No iPhone build on the Mac", "error");
      break;
    }
    case "forbidden":
      toast("This device is view-only: " + text, "error");
      break;
    case "no_such_tab":
      if (app.openTabId) {
        closeTerminal(true);
        toast("That tab no longer exists", "error");
      } else {
        toast(text, "error");
      }
      break;
    default:
      toast(text, "error");
  }
}

function onState() {
  const tabs = app.state.tabs;
  // Open the tab that a + press created.
  if (app.pendingCreateAt && Date.now() - app.pendingCreateAt < 8000) {
    const fresh = tabs.find((t) => !app.knownTabIds.has(String(t.id).toUpperCase()));
    if (fresh) {
      app.pendingCreateAt = 0;
      app.knownTabIds = new Set(tabs.map((t) => String(t.id).toUpperCase()));
      renderTabs();
      renderMac();
      openTerminal(String(fresh.id).toUpperCase());
      return;
    }
  }
  app.knownTabIds = new Set(tabs.map((t) => String(t.id).toUpperCase()));
  renderTabs();
  renderMac();
  if (app.openTabId) {
    const tab = findTab(app.openTabId);
    if (!tab) {
      closeTerminal(true);
      toast("The tab was closed on the Mac");
    } else {
      renderTermHeader(tab);
      renderQuickReplies(tab);
    }
  }
}

function onBinary({ tabBytes, payload }) {
  if (!app.openTabBytes || !app.pane || !sameUuidBytes(tabBytes, app.openTabBytes)) return;
  app.pane.write(payload);
}

function findTab(id) {
  return app.state.tabs.find((t) => String(t.id).toUpperCase() === id) || null;
}

function send(message) {
  if (!app.conn || !app.conn.send(message)) {
    toast("Not connected to the Mac", "error");
    return false;
  }
  return true;
}

// ---------------------------------------------------------------- connection indicator

function renderConnection(status) {
  const { state, error, retryAt } = status;
  let cls = "connecting";
  let text = "Connecting…";
  if (state === "ready") {
    cls = "ok";
    text = "Connected";
  } else if (state === "waiting") {
    cls = "bad";
    const secs = Math.max(0, Math.round((retryAt - Date.now()) / 1000));
    text = secs > 0 ? `Offline · retry in ${secs}s` : "Reconnecting…";
  } else if (state === "authenticating") {
    text = "Signing in…";
  } else if (state === "stopped") {
    cls = "bad";
    text = "Disconnected";
  }
  for (const el of document.querySelectorAll(".conn")) {
    el.className = el.className.replace(/\b(ok|bad|connecting)\b/g, "").trim() + " " + cls;
    const t = el.querySelector(".conn-text");
    if (t) setText(t, text);
    el.title = error && state !== "ready" ? `${text}: ${error}` : text;
  }
  const banner = $("#tabs-banner");
  clear(banner);
  if (state === "ready" || state === "connecting" || state === "authenticating") {
    banner.hidden = true;
  } else {
    banner.hidden = false;
    banner.appendChild(h("span", null, error || "Not connected to the Mac."));
    banner.appendChild(h("button", { type: "button", class: "link-btn", onclick: () => reconnectNow() }, "Retry now"));
  }
  if (app.openTabId) {
    if (state === "ready") {
      if (!app.exited) hideTermNotice();
    } else {
      showTermNotice(state === "waiting" || state === "stopped" ? `Not connected${error ? ": " + error : ""}. Reconnecting…` : "Connecting…");
    }
  }
  app.lastStatus = status;
}

function reconnectNow() {
  if (!app.conn) return;
  if (app.conn.state === "stopped") app.conn.start();
  else app.conn.nudge();
}

// ---------------------------------------------------------------- tab list

function statusInfo(tab) {
  if (!tab.hasStarted) return { cls: "not-started", text: "Not started" };
  switch (tab.status) {
    case "working": {
      const started = tab.workingStartedAt ? tab.workingStartedAt * 1000 : null;
      return { cls: "working", text: "Working", started };
    }
    case "waitingForInput":
      return { cls: "waiting", text: "Waiting for input" };
    case "interrupted":
      return { cls: "interrupted", text: "Interrupted" };
    case "taskCompleted":
      return { cls: "done", text: "Done" };
    default:
      return { cls: "idle", text: "Idle" };
  }
}

function statusText(info) {
  if (info.cls === "working" && info.started) {
    const now = app.conn ? app.conn.serverNow() : Date.now();
    return `Working · ${formatDuration((now - info.started) / 1000)}`;
  }
  return info.text;
}

function renderTabs() {
  const list = $("#tab-list");
  clear(list);
  const { tabs, groups } = app.state;
  if (!app.conn || !app.conn.isReady) {
    if (tabs.length === 0) {
      list.appendChild(h("p", { class: "empty muted" }, "Connecting to the Mac…"));
      return;
    }
  } else if (tabs.length === 0) {
    list.appendChild(h("p", { class: "empty muted" }, "No tabs yet. Press + to open one."));
    return;
  }
  const groupById = new Map(groups.map((g) => [String(g.id).toUpperCase(), g]));
  const sections = [];
  let current = null;
  for (const tab of tabs) {
    const gid = tab.groupId ? String(tab.groupId).toUpperCase() : null;
    if (!current || current.gid !== gid) {
      current = { gid, group: gid ? groupById.get(gid) : null, tabs: [] };
      sections.push(current);
    }
    current.tabs.push(tab);
  }
  // Ungrouped tabs first, then groups in the Mac's order.
  sections.sort((a, b) => (a.gid ? 1 : 0) - (b.gid ? 1 : 0));
  const viewOnly = app.ready && app.ready.scope === "view";
  for (const section of sections) {
    const container = h("section", { class: "group" });
    if (section.gid) {
      const g = section.group || { name: "Group", color: "blue" };
      const color = GROUP_COLORS[g.color] || GROUP_COLORS.blue;
      container.appendChild(h("div", { class: "group-head" },
        h("span", { class: "group-chip", style: { background: color } }),
        h("span", { class: "group-name", style: { color } }, g.name || "Group"),
        g.usesSeparateLogin ? h("span", { class: "badge" }, "separate login") : null,
        viewOnly ? null : h("button", {
          type: "button",
          class: "link-btn group-add",
          "aria-label": `New tab in ${g.name || "group"}`,
          onclick: () => createTab(section.gid),
        }, "+"),
      ));
    }
    for (const tab of section.tabs) container.appendChild(renderTabRow(tab, viewOnly));
    list.appendChild(container);
  }
}

function renderTabRow(tab, viewOnly) {
  const id = String(tab.id).toUpperCase();
  const info = statusInfo(tab);
  const statusEl = h("span", { class: "status-text" }, statusText(info));
  if (info.cls === "working" && info.started) {
    statusEl.dataset.started = String(info.started);
  }
  const mine = app.ready && tab.controller && tab.controller !== "mac" && tab.controller === app.ready.deviceId;
  const row = h("div", {
    class: `tab-row ${info.cls}${tab.isSelected ? " selected" : ""}`,
    role: "button",
    tabindex: "0",
    onclick: () => openTerminal(id),
    onkeydown: (e) => {
      if (e.key === "Enter" || e.key === " ") {
        e.preventDefault();
        openTerminal(id);
      }
    },
  },
    h("span", { class: "status-icon", "aria-hidden": "true" }),
    h("div", { class: "tab-main" },
      h("div", { class: "tab-line1" },
        h("span", { class: "tab-name" }, tab.name || "Tab"),
        tab.hasUnseenUpdate ? h("span", { class: "unseen", title: "New since you last looked" }) : null,
        tab.isSelected ? h("span", { class: "badge" }, "on Mac") : null,
        tab.controller && tab.controller !== "mac" ? h("span", { class: "badge remote" }, mine ? "you control" : "remote") : null,
      ),
      h("div", { class: "tab-line2" }, statusEl),
      tab.lastLine ? h("div", { class: "tab-last" }, tab.lastLine) : null,
    ),
    !tab.hasStarted && !viewOnly
      ? h("button", {
          type: "button",
          class: "small-btn",
          onclick: (e) => {
            e.stopPropagation();
            send({ type: "tab.start", tab: id });
          },
        }, "Start")
      : null,
  );
  return row;
}

function createTab(groupId) {
  const msg = { type: "tab.create" };
  if (groupId) msg.groupId = groupId;
  if (send(msg)) app.pendingCreateAt = Date.now();
}

function tick() {
  const now = app.conn ? app.conn.serverNow() : Date.now();
  for (const el of document.querySelectorAll("[data-started]")) {
    setText(el, `Working · ${formatDuration((now - Number(el.dataset.started)) / 1000)}`);
  }
  if (app.lastStatus && app.lastStatus.state === "waiting") renderConnection(app.lastStatus);
  if (!$("#sheet-mac").hidden) renderKeepAwakeNote();
}

// ---------------------------------------------------------------- terminal

function ensurePane() {
  if (app.pane) return app.pane;
  if (!globalThis.Terminal || !globalThis.FitAddon) {
    toast("The terminal failed to load", "error");
    return null;
  }
  try {
    app.pane = createPane();
  } catch (e) {
    console.error(e);
    toast("The terminal failed to start: " + (e && e.message), "error");
    return null;
  }
  app.pane.setInputEnabled(!(app.ready && app.ready.scope === "view"));
  return app.pane;
}

function createPane() {
  return new TerminalPane({
    scroller: $("#term-scroller"),
    host: $("#term-host"),
    onData: (data) => sendInput(data),
    onBinary: (data) => {
      const bytes = new Uint8Array(data.length);
      for (let i = 0; i < data.length; i++) bytes[i] = data.charCodeAt(i) & 0xff;
      sendBytes(bytes);
    },
    onResize: ({ cols, rows }) => {
      if (app.termMode === "control" && app.openTabId) send({ type: "terminal.resize", tab: app.openTabId, cols, rows });
    },
    onTap: () => {
      if (!(app.ready && app.ready.scope === "view")) app.pane.focus();
    },
  });
}

function openTerminal(id) {
  const tab = findTab(id);
  if (!tab) return;
  const pane = ensurePane();
  if (!pane) return;
  if (app.openTabId && app.openTabId !== id) detachOpenTab();
  app.openTabId = id;
  app.openTabBytes = uuidToBytes(id);
  app.termMode = null;
  app.termController = null;
  app.userReleased = false;
  app.exited = false;
  setCtrl(false);
  hideTermNotice();
  showScreen("screen-term");
  if (!app.pushedHistory) {
    history.pushState({ terminal: true }, "", location.pathname);
    app.pushedHistory = true;
  }
  renderTermHeader(tab);
  renderQuickReplies(tab);
  renderComposeVisibility();
  pane.showPlaceholder(tab.hasStarted ? "Loading…" : "Starting…");
  attachOpenTab(false);
}

function attachOpenTab(reconnect) {
  if (!app.openTabId || !app.pane) return;
  const { cols, rows } = app.pane.proposeControlSize();
  let mode = "auto";
  if (reconnect) mode = app.termMode === "control" ? "control" : app.userReleased ? "view" : "auto";
  send({ type: "terminal.attach", tab: app.openTabId, cols, rows, mode });
}

function detachOpenTab() {
  if (app.openTabId && app.conn && app.conn.isReady) app.conn.send({ type: "terminal.detach", tab: app.openTabId });
}

// showTabs: switch to the tab list. fromHistory: the browser already went back
// (popstate), so don't pop the entry we pushed when opening the terminal.
function closeTerminal(showTabs, fromHistory = false) {
  if (!app.openTabId) return;
  detachOpenTab();
  app.openTabId = null;
  app.openTabBytes = null;
  app.termMode = null;
  if (app.pane) app.pane.blur();
  $("#compose").blur();
  if (app.pushedHistory) {
    app.pushedHistory = false;
    if (!fromHistory) history.back();
  }
  if (showTabs) {
    showScreen("screen-tabs");
    renderTabs();
  }
}

function onSnapshot(msg) {
  app.termMode = msg.mode === "control" ? "control" : "view";
  app.termController = msg.controller || null;
  app.pane.applySnapshot({ cols: msg.cols, rows: msg.rows, data: msg.data, mode: app.termMode });
  const tab = findTab(app.openTabId);
  if (tab) renderTermHeader(tab);
  if (!app.exited && app.conn && app.conn.isReady) hideTermNotice();
}

function renderTermHeader(tab) {
  setText($("#term-name"), tab.name || "Tab");
  const info = statusInfo(tab);
  const status = $("#term-status");
  status.className = "sub " + info.cls;
  setText(status, statusText(info));
  if (info.cls === "working" && info.started) status.dataset.started = String(info.started);
  else delete status.dataset.started;

  const viewOnly = app.ready && app.ready.scope === "view";
  const modeText = $("#mode-text");
  const modeBtn = $("#mode-btn");
  modeBtn.hidden = viewOnly || app.termMode === null;
  if (app.termMode === null) {
    setText(modeText, "Connecting to the terminal…");
  } else if (app.termMode === "control") {
    setText(modeText, "In control: the tab uses this screen's size");
    setText(modeBtn, "Give back");
  } else {
    const other = app.termController && app.termController !== "mac" && (!app.ready || app.termController !== app.ready.deviceId);
    setText(modeText, other ? "Viewing · another device controls the size" : "Viewing at Mac size");
    setText(modeBtn, "Take control");
  }
}

function toggleControl() {
  if (!app.openTabId || !app.pane) return;
  if (app.termMode === "control") {
    app.userReleased = true;
    send({ type: "terminal.releaseControl", tab: app.openTabId });
  } else {
    app.userReleased = false;
    const { cols, rows } = app.pane.proposeControlSize();
    send({ type: "terminal.takeControl", tab: app.openTabId, cols, rows });
  }
}

function showTermNotice(text) {
  const el = $("#term-notice");
  el.textContent = text;
  el.hidden = false;
}

function hideTermNotice() {
  $("#term-notice").hidden = true;
}

function renderQuickReplies(tab) {
  const box = $("#quick");
  const replies = Array.isArray(tab.quickReplies) ? tab.quickReplies : [];
  const viewOnly = app.ready && app.ready.scope === "view";
  const signature = JSON.stringify(replies);
  if (box.dataset.sig === signature && !box.hidden === (replies.length > 0 && !viewOnly)) return;
  box.dataset.sig = signature;
  clear(box);
  if (replies.length === 0 || viewOnly) {
    box.hidden = true;
    return;
  }
  for (const r of replies) {
    box.appendChild(keepFocus(h("button", {
      type: "button",
      class: r.isDefault ? "primary" : "",
      onclick: () => sendInput(String(r.key), { raw: true }),
    }, r.label || r.key)));
  }
  box.hidden = false;
}

// ---------------------------------------------------------------- input

function sendBytes(bytes) {
  if (!app.openTabBytes) return false;
  if (!app.conn || !app.conn.sendBinary(makeBinaryFrame(app.openTabBytes, bytes))) {
    toast("Not connected to the Mac", "error");
    return false;
  }
  return true;
}

// Applies a pending Ctrl to the next key, then sends it.
function sendInput(data, { raw = false } = {}) {
  if (!data) return;
  if (app.ctrlArmed && !raw) {
    data = applyCtrl(data);
    setCtrl(false);
  }
  sendBytes(utf8(data));
}

function applyCtrl(data) {
  const arrow = /^\x1b[\[O]([ABCD])$/.exec(data);
  if (arrow) return `\x1b[1;5${arrow[1]}`;
  if (data.length !== 1) return data;
  const c = data.toUpperCase().charCodeAt(0);
  if (c >= 64 && c <= 95) return String.fromCharCode(c - 64); // @ A-Z [ \ ] ^ _
  if (data === " " || data === "2") return "\x00";
  if (data === "/" || data === "-") return "\x1f";
  if (data === "?") return "\x7f";
  return data;
}

function setCtrl(on) {
  app.ctrlArmed = on;
  const btn = document.querySelector('#keybar [data-key="ctrl"]');
  if (btn) btn.classList.toggle("active", on);
}

function arrow(letter) {
  return (app.pane && app.pane.applicationCursor ? "\x1bO" : "\x1b[") + letter;
}

async function pasteFromClipboard() {
  let text = "";
  try {
    text = await navigator.clipboard.readText();
  } catch {
    toast("Clipboard access was blocked. Paste into the compose field instead.", "error");
    showCompose(true);
    $("#compose").focus();
    return;
  }
  if (!text) {
    toast("The clipboard is empty");
    return;
  }
  sendBytes(utf8(bracketedPaste(text)));
}

function bracketedPaste(text) {
  return "\x1b[200~" + text.replace(/\r?\n/g, "\r") + "\x1b[201~";
}

function onKeybar(key) {
  switch (key) {
    case "esc": sendInput("\x1b", { raw: true }); setCtrl(false); break;
    case "tab": sendInput("\t"); break;
    case "stab": sendInput("\x1b[Z", { raw: true }); break;
    case "ctrl": setCtrl(!app.ctrlArmed); break;
    case "left": sendInput(arrow("D")); break;
    case "up": sendInput(arrow("A")); break;
    case "down": sendInput(arrow("B")); break;
    case "right": sendInput(arrow("C")); break;
    case "slash": sendInput("/"); break;
    case "ctrlc": sendInput("\x03", { raw: true }); setCtrl(false); break;
    case "enter": sendInput("\r", { raw: true }); setCtrl(false); break;
    case "paste": pasteFromClipboard(); break;
    case "kbd": {
      const focused = document.activeElement && document.activeElement.classList.contains("xterm-helper-textarea");
      if (focused) app.pane.blur();
      else app.pane.focus();
      break;
    }
    case "compose": showCompose(!getPref("compose", true)); break;
  }
}

function showCompose(on) {
  setPref("compose", on);
  renderComposeVisibility();
}

function renderComposeVisibility() {
  const on = getPref("compose", true);
  $("#compose-row").hidden = !on;
  const btn = document.querySelector('#keybar [data-key="compose"]');
  if (btn) btn.classList.toggle("active", on);
}

// Text first, Return as a separate write a moment later: Claude Code treats a
// chunk that ends in Return as pasted text and would insert a newline instead.
function submitCompose(event) {
  if (event) event.preventDefault();
  const box = $("#compose");
  const text = box.value;
  const withReturn = $("#send-return").checked;
  if (!text && !withReturn) return;
  if (!app.openTabBytes) return;
  let ok = true;
  if (text) {
    let data = text;
    if (/[\r\n]/.test(text)) data = bracketedPaste(text);
    else if (app.ctrlArmed && text.length === 1) data = applyCtrl(text);
    setCtrl(false);
    ok = sendBytes(utf8(data));
  }
  if (!ok) return;
  if (withReturn) {
    if (text) setTimeout(() => sendBytes(utf8("\r")), 60);
    else sendBytes(utf8("\r"));
  }
  box.value = "";
  autoGrow(box);
}

function autoGrow(box) {
  box.style.height = "auto";
  box.style.height = Math.min(box.scrollHeight, 110) + "px";
}

// ---------------------------------------------------------------- Mac sheet

function showMacSheet() {
  $("#install-hint").hidden = true;
  $("#sheet-mac").hidden = false;
  renderMac();
}

function hideMacSheet() {
  $("#sheet-mac").hidden = true;
}

function renderMac() {
  const mac = app.state.mac;
  const sheetOpen = !$("#sheet-mac").hidden;
  if (mac && mac.name) setText($("#mac-name"), mac.name);
  if (!sheetOpen && mac) return;
  setText($("#mac-title"), (mac && mac.name) || (app.pairing && app.pairing.macName) || "Mac");
  const facts = $("#mac-facts");
  clear(facts);
  const viewOnly = app.ready && app.ready.scope === "view";
  for (const el of document.querySelectorAll("#keep-awake button, #remote-ready, #btn-install")) el.disabled = !mac || viewOnly;
  if (!mac) {
    facts.appendChild(h("dt", null, "Status"));
    facts.appendChild(h("dd", null, "Not connected"));
    return;
  }
  const fact = (label, value, cls) => {
    facts.appendChild(h("dt", null, label));
    facts.appendChild(h("dd", cls ? { class: cls } : null, value));
  };
  let power = "Unknown";
  if (mac.onACPower === true) power = "Power adapter";
  else if (mac.onACPower === false) power = "Battery";
  if (typeof mac.batteryPercent === "number") power += ` · ${mac.batteryPercent}%`;
  if (mac.charging) power += " · charging";
  fact("Power", power, mac.onACPower === false && mac.batteryPercent !== null && mac.batteryPercent <= 20 ? "warn" : null);
  if (typeof mac.lidClosed === "boolean") fact("Lid", mac.lidClosed ? "Closed" : "Open");
  const thermal = mac.thermalState || "nominal";
  fact("Thermal", thermal.charAt(0).toUpperCase() + thermal.slice(1), thermal === "serious" || thermal === "critical" ? "warn" : null);
  if (typeof mac.userIdleSeconds === "number") fact("Mac idle", formatDuration(mac.userIdleSeconds));
  if (mac.notchyVersion) fact("Notchy", mac.notchyVersion);

  // Keep Awake
  const current = !mac.keepAwake ? "off" : mac.keepAwake.endsAt ? "timed" : "on";
  for (const b of document.querySelectorAll("#keep-awake button")) {
    b.classList.toggle("active", b.dataset.mode === current);
  }
  renderKeepAwakeNote();

  // Remote Ready
  $("#remote-ready").checked = !!mac.remoteReady;
  let lid = mac.lidClosedModeActive ? "Lid-closed mode is on: closing the lid won't sleep the Mac." : "Lid-closed mode is off.";
  if (!mac.lidHelperInstalled) lid += " The lid helper isn't installed, so closing the lid sleeps the Mac.";
  setText($("#lid-note"), lid);

  const others = $("#other-clients");
  clear(others);
  const list = Array.isArray(mac.otherClients) ? mac.otherClients : [];
  if (list.length === 0) others.appendChild(h("li", { class: "muted" }, "None"));
  for (const name of list) others.appendChild(h("li", null, name));

  const info = [];
  if (mac.mobileBuildVersion) info.push(`Build ${mac.mobileBuildVersion}`);
  if (mac.mobileBuildExpiresAt) {
    const ms = mac.mobileBuildExpiresAt * 1000;
    const days = Math.floor((ms - app.conn.serverNow()) / 86400000);
    info.push(days < 0 ? `expired ${formatDate(ms)}` : `expires ${formatDate(ms)} (${days} days)`);
  }
  setText($("#install-info"), info.length ? info.join(", ") : "Install or update the Notchy iPhone app over the air. The iPhone must be in the build's provisioning profile.");
  const p = app.pairing;
  setText($("#device-info"), p ? `${p.deviceName || "This browser"} · paired ${formatDate(p.pairedAt || Date.now())}${app.ready && app.ready.scope === "view" ? " · view only" : ""}` : "");
}

function renderKeepAwakeNote() {
  const mac = app.state.mac;
  const note = $("#keep-awake-note");
  if (!mac || !mac.keepAwake) return setText(note, mac ? "Off. The Mac sleeps as usual." : "");
  if (!mac.keepAwake.endsAt) return setText(note, "On until stopped. Keeps the display on too.");
  const ends = mac.keepAwake.endsAt * 1000;
  const left = (ends - app.conn.serverNow()) / 1000;
  setText(note, `On until ${formatClock(ends)} (${formatDuration(left)} left).`);
}

// ---------------------------------------------------------------- static wiring

function wireStaticControls() {
  $("#pair-form").addEventListener("submit", submitPairing);
  $("#pair-cancel").addEventListener("click", () => {
    history.replaceState(null, "", "/");
    if (app.pairing) startSession();
  });
  $("#pair-code").addEventListener("input", (e) => {
    const el = e.target;
    const formatted = formatPairingCode(el.value);
    if (formatted !== el.value && !el.value.endsWith("-")) el.value = formatted;
  });

  $("#btn-new").addEventListener("click", () => createTab(null));
  $("#btn-mac").addEventListener("click", showMacSheet);
  $("#btn-mac-close").addEventListener("click", hideMacSheet);
  $("#sheet-mac").addEventListener("click", (e) => {
    if (e.target.id === "sheet-mac") hideMacSheet();
  });
  for (const b of document.querySelectorAll("#keep-awake button")) {
    b.addEventListener("click", () => send({ type: "keepAwake.set", keepAwake: b.dataset.mode }));
  }
  $("#remote-ready").addEventListener("change", (e) => {
    const on = e.target.checked;
    if (!send({ type: "remoteReady.set", on })) e.target.checked = !on;
  });
  $("#btn-install").addEventListener("click", () => {
    $("#install-hint").hidden = true;
    send({ type: "install.request" });
  });
  $("#btn-forget").addEventListener("click", forgetPairing);

  $("#btn-back").addEventListener("click", () => closeTerminal(true));
  window.addEventListener("popstate", () => {
    if (app.openTabId) closeTerminal(true, true);
  });
  $("#mode-btn").addEventListener("click", toggleControl);

  for (const b of document.querySelectorAll("#keybar button")) {
    keepFocus(b);
    b.addEventListener("click", () => onKeybar(b.dataset.key));
  }
  const compose = $("#compose");
  $("#compose-row").addEventListener("submit", submitCompose);
  compose.addEventListener("keydown", (e) => {
    if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      submitCompose();
    }
  });
  compose.addEventListener("input", () => autoGrow(compose));
  keepFocus($("#compose-send"));
  const ret = $("#send-return");
  ret.checked = getPref("sendReturn", true);
  ret.addEventListener("change", () => setPref("sendReturn", ret.checked));

  window.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && !$("#sheet-mac").hidden) hideMacSheet();
  });
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", () => main());
} else {
  main();
}
