// xterm.js wrapper: snapshots, view/control sizing, touch scrolling and pinch.
// Terminal and FitAddon come from the classic vendor scripts loaded before the
// modules (see index.html).

const BASE_FONT = 12;
const MIN_FONT = 6;
const MAX_VIEW_FONT = 16;
const SCROLLBAR = 14; // the fit addon reserves this much for xterm's scrollbar
const FONT_FAMILY = 'Menlo, "SF Mono", ui-monospace, "DejaVu Sans Mono", monospace';

const THEME = {
  background: "#0e0e10",
  foreground: "#e4e4e7",
  cursor: "#e4e4e7",
  cursorAccent: "#0e0e10",
  selectionBackground: "rgba(120, 160, 255, 0.35)",
  black: "#1d1d20",
  red: "#ff6b6b",
  green: "#5fd38d",
  yellow: "#f2c94c",
  blue: "#6ea8fe",
  magenta: "#d38cff",
  cyan: "#5ad4e6",
  white: "#d4d4d8",
  brightBlack: "#6b6b73",
  brightRed: "#ff8787",
  brightGreen: "#7ee2a8",
  brightYellow: "#ffe08a",
  brightBlue: "#9cc4ff",
  brightMagenta: "#e3b0ff",
  brightCyan: "#8ee6f2",
  brightWhite: "#fafafa",
};

export class TerminalPane {
  // onData(string), onBinary(string), onResize({cols, rows}) while in control.
  constructor({ scroller, host, onData, onBinary, onResize, onTap }) {
    this.scroller = scroller;
    this.host = host;
    this.onData = onData;
    this.onBinary = onBinary;
    this.onResize = onResize;
    this.onTap = onTap;
    this.mode = "view";
    this.fontSize = BASE_FONT;
    this.viewFontOverride = null;
    this.opened = false;
    this.inputEnabled = true;
    this.resizeTimer = null;
    this.lastProposed = null;
    this.touch = null;
    this.pinch = null;
    this.inertia = null;
    this.scrollRemainder = 0;

    this.term = new globalThis.Terminal({
      fontFamily: FONT_FAMILY,
      fontSize: BASE_FONT,
      theme: THEME,
      scrollback: 5000,
      cursorBlink: false,
      macOptionIsMeta: true,
      allowProposedApi: false,
      drawBoldTextInBrightColors: false,
      // OSC 8 links from terminal output: only web links, opened without access to this page.
      linkHandler: {
        allowNonHttpProtocols: false,
        activate: (_event, uri) => {
          let url;
          try { url = new URL(uri); } catch { return; }
          if (url.protocol !== "http:" && url.protocol !== "https:") return;
          window.open(url.href, "_blank", "noopener,noreferrer");
        },
      },
    });
    // The UMD build sets globalThis.FitAddon to the module ({FitAddon}).
    const Fit = (globalThis.FitAddon && globalThis.FitAddon.FitAddon) || globalThis.FitAddon;
    this.fit = new Fit();
    this.term.loadAddon(this.fit);
    this.silenceQueries();

    this.term.onData((data) => {
      // Focus reports: the Mac's own terminal answers the app, not us.
      if (data === "\x1b[I" || data === "\x1b[O") return;
      if (this.inputEnabled) this.onData(data);
    });
    this.term.onBinary((data) => {
      if (this.inputEnabled) this.onBinary(data);
    });
  }

  // The Mac's SwiftTerm already answers the app's queries (device attributes,
  // cursor position, colors, modes). Answers from this mirror would reach the
  // PTY as stray input, so swallow the queries here.
  silenceQueries() {
    const p = this.term.parser;
    const swallow = () => true;
    p.registerCsiHandler({ final: "c" }, swallow);
    p.registerCsiHandler({ prefix: ">", final: "c" }, swallow);
    p.registerCsiHandler({ final: "n" }, swallow);
    p.registerCsiHandler({ prefix: "?", final: "n" }, swallow);
    p.registerCsiHandler({ intermediates: "$", final: "p" }, swallow);
    p.registerCsiHandler({ prefix: "?", intermediates: "$", final: "p" }, swallow);
    p.registerCsiHandler({ final: "t" }, swallow);
    p.registerCsiHandler({ prefix: ">", final: "q" }, swallow);
    p.registerDcsHandler({ intermediates: "$", final: "q" }, swallow);
    for (const ident of [4, 10, 11, 12]) {
      p.registerOscHandler(ident, (data) => data.includes("?"));
    }
  }

  ensureOpen() {
    if (this.opened) return;
    this.opened = true;
    this.term.open(this.host);
    this.installTouch();
    if (globalThis.ResizeObserver) {
      new ResizeObserver(() => this.containerResized()).observe(this.scroller);
    }
    window.addEventListener("orientationchange", () => this.containerResized());
  }

  setInputEnabled(enabled) {
    this.inputEnabled = enabled;
    this.term.options.disableStdin = !enabled;
  }

  get applicationCursor() {
    try {
      return !!this.term.modes.applicationCursorKeysMode;
    } catch {
      return false;
    }
  }

  focus() {
    if (this.inputEnabled) this.term.focus();
  }

  blur() {
    this.term.blur();
  }

  cellSize() {
    try {
      const cell = this.term._core._renderService.dimensions.css.cell;
      if (cell && cell.width > 0 && cell.height > 0) return { width: cell.width, height: cell.height };
    } catch {
      // private API changed: measure ourselves
    }
    const canvas = (this.measureCanvas ||= document.createElement("canvas"));
    const ctx = canvas.getContext("2d");
    ctx.font = `${this.fontSize}px ${FONT_FAMILY}`;
    return { width: ctx.measureText("W").width, height: Math.ceil(this.fontSize * 1.2) };
  }

  setFont(size) {
    if (this.term.options.fontSize !== size) this.term.options.fontSize = size;
    this.fontSize = size;
  }

  setLayout(kind) {
    this.host.classList.toggle("fill", kind === "fill");
    this.scroller.classList.toggle("view", kind !== "fill");
    if (kind === "fill") {
      this.host.style.width = "";
      this.host.style.height = "";
      this.scroller.scrollLeft = 0;
      this.scroller.scrollTop = 0;
    }
  }

  // Grid that fits the screen at the base font: used for attach, takeControl
  // and resizes in control mode.
  proposeControlSize() {
    this.ensureOpen();
    this.setFont(BASE_FONT);
    this.setLayout("fill");
    const dims = this.fit.proposeDimensions();
    if (!dims || !Number.isFinite(dims.cols) || !Number.isFinite(dims.rows)) return { cols: 80, rows: 24 };
    return { cols: Math.max(20, dims.cols), rows: Math.max(5, dims.rows) };
  }

  // Before the first snapshot of a newly opened tab.
  showPlaceholder(text) {
    this.ensureOpen();
    this.mode = "pending"; // no resizes until the snapshot says view or control
    this.viewFontOverride = null;
    this.term.write("\x1bc\x1b[2m" + text + "\x1b[0m");
  }

  applySnapshot({ cols, rows, data, mode }) {
    this.ensureOpen();
    this.mode = mode === "control" ? "control" : "view";
    cols = Math.max(2, cols | 0);
    rows = Math.max(1, rows | 0);
    if (this.mode === "control") {
      this.viewFontOverride = null;
      this.setFont(BASE_FONT);
      this.setLayout("fill");
      this.term.resize(cols, rows);
    } else {
      this.term.resize(cols, rows);
      this.layoutView();
    }
    // ESC c (full reset) goes through the write queue, so output that arrived
    // before this snapshot is still drawn first and then wiped. term.reset()
    // would run before queued writes and let them land on top of the snapshot.
    this.term.write("\x1bc" + (data || ""));
    this.lastProposed = this.mode === "control" ? { cols, rows } : null;
  }

  write(bytes) {
    this.term.write(bytes);
  }

  // View mode: the Mac's grid, scaled so its columns fit the width, down to
  // MIN_FONT; beyond that the scroller scrolls sideways.
  layoutView() {
    this.setLayout("view");
    const cols = this.term.cols;
    const rows = this.term.rows;
    const avail = Math.max(50, this.scroller.clientWidth - SCROLLBAR - 6);
    let size;
    if (this.viewFontOverride) {
      size = this.viewFontOverride;
      this.setFont(size);
    } else {
      const ratio = this.cellSize().width / this.fontSize || 0.6;
      size = Math.floor((avail / (cols * ratio)) * 2) / 2;
      size = Math.min(MAX_VIEW_FONT, Math.max(MIN_FONT, size));
      this.setFont(size);
      while (size > MIN_FONT && cols * this.cellSize().width > avail) {
        size = Math.max(MIN_FONT, size - 0.5);
        this.setFont(size);
      }
    }
    const cell = this.cellSize();
    // + the .xterm padding from style.css (4px left, 2px top)
    this.host.style.width = Math.ceil(cols * cell.width + SCROLLBAR + 4) + "px";
    this.host.style.height = Math.ceil(rows * cell.height + 2) + "px";
  }

  containerResized() {
    if (!this.opened) return;
    clearTimeout(this.resizeTimer);
    this.resizeTimer = setTimeout(() => {
      if (this.scroller.clientWidth === 0 || this.mode === "pending") return; // hidden, or waiting for a snapshot
      if (this.mode === "view") {
        this.layoutView();
        return;
      }
      const dims = this.fit.proposeDimensions();
      if (!dims || !Number.isFinite(dims.cols) || !Number.isFinite(dims.rows)) return;
      const next = { cols: Math.max(20, dims.cols), rows: Math.max(5, dims.rows) };
      if (this.lastProposed && next.cols === this.lastProposed.cols && next.rows === this.lastProposed.rows) return;
      this.lastProposed = next;
      this.term.resize(next.cols, next.rows);
      this.onResize(next);
    }, 200);
  }

  // Touch: one finger scrolls (outer scroller first, then xterm's scrollback),
  // with a little inertia; two fingers pinch the font in view mode; a tap
  // focuses the terminal for typing.
  installTouch() {
    const el = this.scroller;
    el.addEventListener("touchstart", (e) => {
      this.stopInertia();
      if (e.touches.length === 1) {
        const t = e.touches[0];
        this.touch = { x0: t.clientX, y0: t.clientY, x: t.clientX, y: t.clientY, time: performance.now(), vx: 0, vy: 0, moved: false };
        this.pinch = null;
      } else if (e.touches.length === 2) {
        this.touch = null;
        this.pinch = this.mode === "view" ? { dist: touchDistance(e.touches), font: this.fontSize } : null;
      }
    }, { passive: true });

    el.addEventListener("touchmove", (e) => {
      if (this.pinch && e.touches.length === 2) {
        e.preventDefault();
        const scale = touchDistance(e.touches) / this.pinch.dist;
        const size = Math.round(Math.min(24, Math.max(MIN_FONT, this.pinch.font * scale)) * 2) / 2;
        if (size !== this.fontSize) {
          this.viewFontOverride = size;
          this.layoutView();
        }
        return;
      }
      const s = this.touch;
      if (!s || e.touches.length !== 1) return;
      const t = e.touches[0];
      if (!s.moved && Math.hypot(t.clientX - s.x0, t.clientY - s.y0) < 8) return;
      s.moved = true;
      e.preventDefault();
      const now = performance.now();
      const dx = t.clientX - s.x;
      const dy = t.clientY - s.y;
      const dt = Math.max(1, now - s.time);
      s.vx = 0.8 * (-dx / dt) + 0.2 * s.vx;
      s.vy = 0.8 * (-dy / dt) + 0.2 * s.vy;
      s.x = t.clientX;
      s.y = t.clientY;
      s.time = now;
      this.panBy(-dx, -dy);
    }, { passive: false });

    el.addEventListener("touchend", (e) => {
      const s = this.touch;
      if (e.touches.length > 0) return;
      this.touch = null;
      this.pinch = null;
      if (!s) return;
      if (!s.moved) {
        if (this.onTap) this.onTap();
        return;
      }
      if (performance.now() - s.time < 80 && Math.hypot(s.vx, s.vy) > 0.3) this.startInertia(s.vx, s.vy);
    });
    el.addEventListener("touchcancel", () => {
      this.touch = null;
      this.pinch = null;
    });
  }

  panBy(dx, dy) {
    const sc = this.scroller;
    if (dx) sc.scrollLeft += dx;
    if (!dy) return;
    const buf = this.term.buffer.active;
    if (dy < 0) {
      // Toward older output: the outer scroller first, then scrollback.
      const use = Math.min(sc.scrollTop, -dy);
      sc.scrollTop -= use;
      this.scrollTerminal(dy + use);
    } else if (buf.viewportY < buf.baseY) {
      this.scrollTerminal(dy);
    } else {
      sc.scrollTop += dy;
    }
  }

  scrollTerminal(px) {
    if (!px) return;
    const cellHeight = this.cellSize().height || 14;
    this.scrollRemainder += px;
    const lines = Math.trunc(this.scrollRemainder / cellHeight);
    if (lines) {
      this.scrollRemainder -= lines * cellHeight;
      this.term.scrollLines(lines);
    }
  }

  startInertia(vx, vy) {
    let last = performance.now();
    const step = (now) => {
      const dt = now - last;
      last = now;
      this.panBy(vx * dt, vy * dt);
      const decay = Math.pow(0.995, dt);
      vx *= decay;
      vy *= decay;
      if (Math.hypot(vx, vy) < 0.02) {
        this.inertia = null;
        return;
      }
      this.inertia = requestAnimationFrame(step);
    };
    this.inertia = requestAnimationFrame(step);
  }

  stopInertia() {
    if (this.inertia) cancelAnimationFrame(this.inertia);
    this.inertia = null;
  }
}

function touchDistance(touches) {
  return Math.hypot(touches[0].clientX - touches[1].clientX, touches[0].clientY - touches[1].clientY) || 1;
}
