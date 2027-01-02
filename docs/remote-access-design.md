# Remote access from the iPhone: design

Status: built, 2027-01-01 (all phases). The wire format is in [remote-protocol.md](remote-protocol.md). Where the build differs from the plan below, "As built" wins.

## As built

| Plan | What was built, and why |
|---|---|
| Privileged helper (`SMAppService.daemon` + XPC) for `pmset -a disablesleep` | A sudoers rule, `/etc/sudoers.d/notchy-pmset`, that allows exactly `pmset -a disablesleep 0` and `1` for this user. Installed once from Settings → Remote with the admin password prompt (checked with `visudo -c` first) and removable there. A helper daemon needs a separate signed target and notarized embedding for one command |
| Device registry in the Keychain | `~/Library/Application Support/Notchy/remote-devices.json`, mode 0600. It holds only public keys, and the Keychain would prompt whenever the signature changes (every unsigned build) |
| `NotchyRemoteKit` Swift package | One file, `Notchy/Remote/Shared/RemoteProtocol.swift`, compiled into both apps by path |
| `tabs.changed` diffs | The full `state` is re-sent, only when its JSON changed, checked every 0.75 s. A few KB; simpler and can't drift |
| iOS key with `.biometryCurrentSet` | `.userPresence` (Face ID or passcode). Re-enrolling a face would otherwise destroy the key, which is a lockout |
| Unlock window 15 min | 30 minutes, from the last Face ID check. The app keeps the evaluated `LAContext` and passes it to each Secure Enclave signature in that window; after it, the app shows a lock screen |
| Quick replies from Claude hooks | Parsed from the screen: consecutive numbered lines where one carries `❯`. No Claude configuration needed |
| Export method Ad Hoc | `debugging` (development signing) by default, `release-testing` with `NOTCHY_MOBILE_EXPORT_METHOD`. Both last as long as the profile (a year) |
| — | Terminal replies (DA, CPR, focus, OSC colors) sent by a client's emulator are dropped on the Mac, so they never reach the shell twice or count as typing |
| — | `notchy` command over a 0600 Unix socket (`pair`, `status`, `remote on/off`, `ready on/off`, `devices`, `revoke`), for SSH when the phone is locked out |
| — | `scripts/wake-relay.py`: the optional Wake-on-LAN relay, standard library only |
| — | Debug builds only: `NOTCHY_REMOTE_DEV_NO_TAILSCALE=1` serves plain loopback without identity checks or `tailscale serve`, and `NOTCHY_REMOTE_SUPPORT_DIR` moves the device file, socket and log, so a test copy never touches the real setup. The iOS Debug build takes `-autoPair http://127.0.0.1:<port>/pair#CODE` for the simulator |
| — | Security review fixes (2027-01-01): the Mac has an identity key that the iOS app pins at pairing and checks on each handshake; the serve entry is removed at quit; the scope is chosen on the Mac with the code; view devices can't start tabs; request, connection and message limits before authentication; exact `Host` check. A `unix:` serve target would have been better than a loopback port, but the Tailscale Mac app is sandboxed and answers 502 for any Unix socket (tested with 1.104.5) |
| Added later | Closing a tab from the iPhone app (swipe, long press, or the terminal's … menu, after a confirmation), for full-access devices only and logged in remote.log. Groups collapse on the phone, remembered per Mac and separate from the Mac's own collapse |
| Added later: screen | The iPhone app shows the Mac's main display and controls it (tap to click, hold and move to drag, two-finger drag to scroll, two-finger tap to right-click, pinch to zoom, keyboard with a key bar). `ScreenShare` captures with ScreenCaptureKit and encodes H.264 with VideoToolbox; `ScreenInput` posts events with CGEvent. It goes over the same authenticated WebSocket, for full-access devices only, and needs the Screen Recording and Accessibility permissions. It can't unlock a locked Mac (macOS ignores synthetic input on the lock screen); a viewer for macOS Screen Sharing, which can, is planned as a second step |
| Added later: window switcher | A bar under the screen has Windows, Mission Control, Desktop and Keyboard. Windows opens a searchable list of running apps (with their icons) and their windows, front app first; tapping one brings it to the front on the Mac, unminimizing or unhiding it, and an app with no window opens one as from the Dock. `WindowSwitcher` reads windows with the Accessibility API, so windows on other Spaces don't appear (their app still does, and tapping it switches there). Full access and watching only |
| Added later: Unlock Mac | The iPhone app has its own client for macOS Screen Sharing (RFB 3.8, `NotchyMobile/Sources/ScreenSharing/`), connecting straight to port 5900 on the Mac's Tailscale name, so it works when Notchy doesn't. macOS accepts Screen Sharing's keyboard on the lock screen, which Notchy's stream can't use. It signs in with the Mac account (Apple's type 30: Diffie-Hellman, then AES-128 with the MD5 of the shared secret; the legacy VNC password as a fallback), decodes ZRLE, Hextile, CopyRect and Raw, and has an Enter Password button that wakes the screen with Shift and types the password and Return after Face ID. The password can be kept in the iPhone's Keychain (this device only). RFB doesn't encrypt the picture; WireGuard does. Notchy sends the Mac account name (`accountName` in the Mac state) to fill in the form. Reached from Mac Controls and from the locked banner on the screen view |
| Added later: lid closed | With the lid closed and no external display, a Mac has no screen once it's unlocked: Screen Sharing's picture freezes and ScreenCaptureKit finds no display. `RemoteDisplay` then adds a 1920×1200 virtual display (`CGVirtualDisplay`, a private CoreGraphics API reached through the Objective-C runtime) while anyone watches the screen or uses Unlock Mac (`display.prepare`), and only when no other display is active. It is released once nobody wants it and the Mac is unlocked: while locked, WindowServer can't destroy a virtual display ("not found") and it lingers until WindowServer drops it on its own. A leftover one with the same identity is reused. macOS locks the Mac again when a Screen Sharing session that started on the lock screen ends (`RestoreMachineState`), and that stays as is: the iPhone app keeps the Unlock Mac connection open, without pictures, while the Mac's screen view is showing, with a banner and Lock Now; it disconnects when neither screen shows or the app goes to the background |
| Added later: reading and images | The phone's terminal keeps its place while output streams in when the user has scrolled up (the Mac's panel does the same), with a Jump to Bottom button; typing jumps back. A button in the key bar attaches a photo or a copied image to the prompt (`terminal.image`): the Mac saves it and pastes its path, which Claude Code attaches |
| Not built | Restarting a terminal from the phone, push notifications, a remote glyph in the notch pill (the status item menu and a banner over the controlled terminal show it instead) |

## Goal

Leave the MacBook running at home and, from the iPhone over Tailscale:

- see every Notchy tab, its group and whether Claude is working, waiting or done;
- open a tab's live terminal and type into it, the same session the Mac panel shows;
- start tabs, keep the Mac awake and check its power state;
- never be locked out by a forgotten setting, an expired pairing or an expired app build.

## Constraints and decisions already made

- **Local only.** No Notchy account, no relay, no third-party server. Traffic stays on the tailnet. Claude Code's Remote Control is ruled out for this reason.
- **Keep Notchy.** Tabs stay real `claude` terminal sessions. No switch to an SDK-driven chat UI (the T3 Code approach).
- **Security first**, but with a reliable way back in (see [Lockout](#lockout)).
- **No notifications in v1.** Any iPhone notification while the app is closed goes through Apple's push service; that is a later, separate decision.
- **No public App Store release.** The iOS app is for the owner's own devices.

## What we learned from other tools

| Tool | What it does | What we take | What we avoid |
|---|---|---|---|
| **Yaver** (omerfruk/yaver) | Go service on `127.0.0.1` behind `tailscale serve`, Safari client; screen, new shells, tmux/iTerm/Orca agents | `tailscale serve` for HTTPS; reject Funnel; check the Tailscale login; honest threat model; setup checklist page | Tailscale identity as the *only* gate (any device on the account gets a shell); trusting identity headers that any local process can forge |
| **T3 Code** (pingdotgg/t3code) | Server drives agents through SDKs, native mobile app, optional cloud relay | One-time QR pairing that gives each device its own credential; per-device revoke; scopes (read-only vs full); `tailscale serve` route | 30-day idle expiry of pairings (a lockout risk); needing their cloud for push |
| **tmux + SSH** | Attach to a shared session from any terminal | "Whoever typed last decides the size" resizing policy | Wrapping tabs in tmux: breaks conversation resuming (foreground process lookup), prompt editing and scrollback |

## Architecture

```
iPhone app (SwiftTerm iOS)  ─┐
                             ├─ HTTPS/WSS ── tailscale serve :8443 ── 127.0.0.1:<port> ── Notchy RemoteServer
Safari fallback (xterm.js)  ─┘   (tailnet only)                                             │
                                                                                            ├─ SessionStore (tabs, groups, status)
SSH / Screen Sharing (macOS's own services, independent of Notchy) ── break-glass           ├─ TerminalManager (PTYs, SwiftTerm buffers)
                                                                                            └─ KeepAwake / RemoteReady
```

The server lives **inside Notchy**, because Notchy owns the PTYs and the status detection. Notchy is not sandboxed (only the Apple Events entitlement), so it can listen on a socket.

### Components to add

| Component | Where | Job |
|---|---|---|
| `RemoteServer` | Notchy | `NWListener` on `127.0.0.1` (random free port, persisted), HTTP for static files and pairing, WebSocket for the live protocol |
| `RemoteAuth` | Notchy | Pairing codes, device registry (0600 file), challenge/response, audit log |
| `TerminalMirror` | Notchy | Per tab: subscribers, snapshot on attach, fan-out of PTY bytes, size control |
| `TailscaleBridge` | Notchy | Runs the `tailscale` CLI: status, `serve` on/off, key expiry check |
| `RemoteReady` | Notchy (+ privileged helper) | Keep the Mac reachable: no system sleep on power, optional lid-closed mode |
| `notchy` CLI + control socket | Notchy bundle | Local commands over a `0600` Unix socket: `notchy pair`, `notchy remote on/off`, `notchy devices` |
| `NotchyRemoteKit` | Swift package shared by Mac and iOS | Protocol types, encoding, signing helpers |
| `NotchyMobile` | New iOS target | The iPhone app |
| Web client | Notchy `Resources/remote-web/` | Static fallback page, vendored xterm.js, no build step |

## Networking

- `RemoteServer` listens on `127.0.0.1` only. Never on `0.0.0.0` and never on the LAN.
- `TailscaleBridge` publishes it with `tailscale serve --bg --https=8443 http://127.0.0.1:<port>` when remote access is turned on, and removes it (`tailscale serve --https=8443 off`) when it is turned off. Port 8443 is a setting, so it won't clash with the user's other `serve` entries on 443.
- This gives a real HTTPS certificate for `<mac>.<tailnet>.ts.net` (the tailnet needs MagicDNS and HTTPS certificates enabled). The machine name then appears in the public certificate log; note it in the setup page.
- Every request must carry `Tailscale-User-Login` equal to the owner login recorded at first pairing, and must not carry `Tailscale-Funnel-Request`. Requests without the header (direct local connections) are refused, except `/healthz`.
- These headers only prove the request came through `serve` on this Mac. Any local process can connect to `127.0.0.1` and forge them, so they are a filter, not the authentication. The device key ([Auth](#authentication-and-pairing)) is the authentication.
- Optional hardening, documented in the setup page: a tailnet access rule that allows port 8443 on the Mac only from the owner's phone.

## Authentication and pairing

### Device keys

- **iOS app:** a P-256 key created in the Secure Enclave with `.biometryCurrentSet` access control. It can't be exported and is useless without Face ID.
- **Web fallback:** a non-extractable WebCrypto ECDSA P-256 key in IndexedDB. No biometric gate, so the web client is a separate device entry and can be turned off entirely in settings (`Allow browser access`, default on, because it is the fallback when the app build expires).

The Mac stores each device as `{id, name, platform, publicKey, scope, pairedAt, lastSeenAt, ownerLogin}` in the Keychain. Scope is `full` or `view` (view = read terminals and status, no input, no tab or power actions).

### Pairing

1. On the Mac: Settings → Remote → **Pair a device**, or `notchy pair` over SSH. Notchy creates a code: 10 characters of Crockford base32 (50 bits), single use, valid 5 minutes, 5 wrong attempts and it is burned.
2. The Mac shows a QR code (`https://<host>:8443/pair#<code>`) and the code as text. Over SSH, `notchy pair` prints both (QR as block characters), so re-pairing works without being at the Mac and without scanning your own screen.
3. The phone sends `POST /v1/pair {code, publicKey, deviceName, platform, scope}`. The server checks the code and the Tailscale login, stores the device, and answers with `deviceId`.
4. The Mac shows a banner in the notch, "iPhone paired", and the Remote settings list the device.

### Connecting

1. The client opens `wss://<host>:8443/v1/ws` and sends `hello {deviceId, protocolVersion, appVersion}`.
2. The server answers `challenge {nonce, serverTime}`; the client signs `nonce ‖ deviceId ‖ host` and sends `auth {signature}`.
3. On success the socket is authenticated for its lifetime. On iOS, Face ID is asked at most once per **unlock window** (default 15 minutes, setting), by keeping an `LAContext` with `touchIDAuthenticationAllowableReuseDuration`.

### Expiry and revocation

- **No idle expiry.** `lastSeenAt` is shown, and devices unused for 90 days get a warning in Settings, but they keep working. This is the main difference from T3, because an expired pairing while away is a lockout.
- Revoke a device in Settings → Remote, with `notchy devices revoke <id>`, or by removing the phone from the tailnet in Tailscale's admin page (which cuts it off immediately, from any browser).
- **Kill switch:** the Remote access toggle in the status item menu stops the listener, drops every socket and runs `tailscale serve … off`.

### Visibility on the Mac

- While any remote client is connected, the notch pill shows a small "remote" glyph, and the tab it controls shows a banner ("Controlled from iPhone, click to take back").
- Audit log at `~/Library/Logs/Notchy/remote.log`: pairings, connections, auth failures, device, time, bytes in and out. Never keystrokes, terminal contents or codes.

## Live protocol

One WebSocket per client. JSON text frames for control; binary frames for terminal bytes (`[16-byte tab UUID][payload]`). `protocolVersion` starts at 1; the server supports the current and the previous version so an old app build keeps working after a Notchy update.

### Server → client

| Message | Contents |
|---|---|
| `state` | Full snapshot: groups, tabs (id, name, group, path, status, `workingStartedAt`, `lastUsedAt`, `hasUnseenUpdate`, `hasStarted`, last non-blank line), Keep Awake, Remote Ready, power (AC or battery, %), thermal state, Mac user idle time |
| `tabs.changed` | A diff of the same fields, coalesced to at most 4 per second |
| `terminal.snapshot` | After attach: cols, rows, cursor, screen and the last 1,000 scrollback lines as ANSI text |
| binary frame | PTY output for an attached tab |
| `terminal.size` | The PTY's size changed (someone else took control) |
| `terminal.exited` | The tab's process ended |
| `error` | Code and message |

### Client → server

| Message | Scope | Effect |
|---|---|---|
| `terminal.attach {tab, cols, rows, mode}` | view | Subscribe. `mode` is `view` or `control` (see [Size](#terminal-size)) |
| `terminal.detach {tab}` | view | Unsubscribe |
| `terminal.input {tab, data}` | full | Bytes to the PTY, exactly as `send(data:)` |
| `terminal.resize {tab, cols, rows}` | full | New phone size while in control |
| `terminal.takeControl {tab}` | full | Switch an attached tab from view to control |
| `tab.start {tab}` | full | Start a restored tab that hasn't started yet (it then resumes its Claude conversation as usual) |
| `tab.create {path?, group?}` | full | Same as the + button |
| `tab.select {tab}` | full | Select it on the Mac too (optional) |
| `keepAwake.set {mode, hours?}` | full | Same as the status item submenu |
| `remoteReady.set {on}` | full | See [Remote Ready](#remote-ready-mode) |
| `ping` | view | Keepalive every 20 s; the server drops silent sockets after 60 s |

Restarting a terminal is left out: it is rare from a phone and costly by mistake. Closing a tab was added after v1 (`tab.close`), behind a confirmation on the phone.

## Terminal mirroring

### Fan-out

- In `ClickThroughTerminalView.dataReceived` (main thread), after SwiftTerm has consumed the slice, copy it and hand it to `TerminalMirror`, which enqueues it on a serial network queue per client.
- Backpressure: each client has a 2 MB queue. If it overflows (slow cellular link), drop the queue and send a fresh `terminal.snapshot` instead of the backlog.
- Input from a client goes through the same path as a local paste (`send(data:)` on the main thread) and counts as use (`recordUse`), so `lastUsedAt` and the green tint stay correct.

### Snapshot

- Built on the main thread from SwiftTerm's public buffer API (`getLine(row:)`, `getCharData(col:row:)`), turned into text with SGR sequences for colors and attributes, plus cursor position and mode flags (alternate screen, bracketed paste, application cursor keys, mouse mode).
- Cap: screen plus the last 1,000 scrollback lines. The client can ask for more later (`terminal.history {tab, before}`, v2).
- Claude Code redraws its whole interface on a size change, so in control mode the resize itself also refreshes the screen.

### Terminal size

A PTY has one size. Policy, as in tmux's `window-size latest`:

- **View mode:** the phone renders at the Mac's size, fitted to width (landscape works best), pinch to zoom. The Mac is unaffected.
- **Control mode:** Notchy resizes the tab to the phone's grid (`TerminalView.resize(cols:rows:)`, which resizes SwiftTerm's model and, through `sizeChanged`, the PTY). The Mac panel draws the smaller grid top-left with the "Controlled from iPhone" banner, and `setFrameSize` must not resize it back while remote control is active.
- **Default mode on attach:** `control` if the Mac has had no local input for 2 minutes (`CGEventSource.secondsSinceLastEventType`), otherwise `view`, with a Take control button.
- **Giving it back:** any key or click in that tab on the Mac, or 10 seconds after the phone detaches or backgrounds, restores the size from the view's frame.

Status detection and `PromptEditor` read the same SwiftTerm buffer, so they keep working at the phone's width. Check `PromptEditor`'s prompt finding at narrow widths.

## Status: v1 and v2

- **v1** reuses `TerminalStatus` from the existing screen reading. The phone shows working (with elapsed time), waiting, interrupted, done (and unseen), idle, exactly as the tab bar does.
- **v2: structured events from Claude Code hooks.** Notchy starts `claude` itself, so it can add `--settings <Notchy's hooks file>` with `Notification`, `Stop` and `PermissionRequest` hooks that run a tiny command writing `{tab, event, message}` to the control socket. `NOTCHY_TAB_ID` is set in each shell's environment. This gives exact "waiting for permission to run X" text for the phone (and the notch), and quick-reply buttons (Yes / Yes, don't ask again / No) that send the matching keys. To check: that `--settings` adds hooks on top of the user's own settings rather than replacing them, and that it works in separate-login groups.

## Remote Ready mode

A status item toggle, also settable from the phone, that keeps the Mac reachable.

| Condition | Behavior |
|---|---|
| On charger, lid open | `caffeinate -s -w <pid>` (no system sleep; the display may sleep, which saves power and doesn't affect remote access) |
| On charger, lid closed | Also `pmset -a disablesleep 1` through a privileged helper, so closing the lid doesn't sleep the Mac. Undone when Remote Ready turns off, when Notchy quits, and at next launch if Notchy crashed |
| On battery | Lid-closed mode off (the Mac may sleep with the lid closed); `caffeinate -i` until the battery reaches 20 %, then release so it can sleep instead of dying |
| Thermal state serious or critical | Release lid-closed mode and tell the phone |

The helper is a launchd daemon registered with `SMAppService.daemon`, approved once by the user in System Settings. It exposes one XPC call, `setDisableSleep(Bool)`, and accepts only clients signed with Notchy's team ID and bundle ID. If the user declines the helper, Remote Ready still does the lid-open part and the setup page explains the lid.

Keep Awake stays as it is (it's the display-on version, for use at the desk).

## Lockout

The aim: a chain of independent ways in, and a setup page that catches the silent failures before the user leaves.

### Ways back in, each independent of the one before

1. **iOS app**: the normal path.
2. **Safari fallback** at the same address: works when the app build expired or the phone was replaced (pair it once ahead of time).
3. **SSH** (macOS Remote Login, key-only, from Termius or Blink over Tailscale): works when Notchy is down or not paired. `open /Applications/Notchy.app`, `notchy pair`, `notchy remote on`.
4. **Screen Sharing** over Tailscale: works when everything in Notchy is broken.

Only a Mac that is asleep, rebooted or out of battery stops all four.

### Setup page (Settings → Remote)

Rows with a status, the reason, and a button that opens the right place, in the spirit of Yaver's setup page. Notchy never changes these settings itself.

| Check | How it is detected | Why |
|---|---|---|
| Tailscale running and signed in | `tailscale status --json` | No tailnet, no access |
| **Key expiry disabled for this Mac** | `Self.KeyExpiry` in the same JSON | Tailscale signs a device out after 180 days by default: the quietest lockout |
| HTTPS certificates enabled | `tailscale serve` succeeds / `tailscale cert` check | Needed for the address and WebSockets |
| `serve` entry present | `tailscale serve status --json` | It can be removed by hand |
| Remote Login on | a connection to `127.0.0.1:22` succeeds | Break-glass |
| Screen Sharing on | a connection to `127.0.0.1:5900` succeeds | Break-glass |
| Notchy opens at login | `SMAppService.mainApp.status` | Survives a logout or restart with auto-login |
| On charger | IOKit power source | Battery sleep |
| Remote Ready helper approved | `SMAppService.daemon(...).status` | Lid closed |
| Automatic macOS update restarts off | read-only hint with a link to Software Update | A reboot with FileVault waits at the disk-unlock screen with no network |
| At least two devices or routes paired | device registry | A second way in exists |
| iOS build expiry | the IPA Notchy serves (see below) | Warn 30 days ahead |

A **Check before leaving** button runs everything and reports in one line ("Ready: app, Safari and SSH paired, on charger, lid-closed mode on").

### Waking a sleeping Mac (optional, v3)

A sleeping Mac is off the tailnet, so nothing over Tailscale can wake it. Wake-on-LAN needs a sender on the home network: an always-on device on the tailnet (Raspberry Pi, NAS, a router that supports it) running a small authenticated endpoint that sends the magic packet to the Mac's Wi-Fi MAC address. The app gets a "Wake Mac" button that calls it. "Wake for network access" is already on for power adapter. Waking a MacBook over Wi-Fi is unreliable, so this is a backup to Remote Ready, not a replacement. Test on this Mac before building it.

## iOS app (`NotchyMobile`)

- SwiftUI, iOS 18+, a target in `Notchy.xcodeproj` sharing `NotchyRemoteKit`.
- Terminal: SwiftTerm's iOS `TerminalView` (same emulator as the Mac, including its keyboard accessory row), extended with Esc, Tab, Ctrl, ⌥, arrows, `/`, paste and, in v2, quick replies.
- Screens:
  - **Macs**: one row per paired Mac (room for more than one later), reachable or not, power state.
  - **Tabs**: grouped like the tab bar, status and elapsed time, last line, unseen dot; swipe to start a tab that hasn't started.
  - **Terminal**: view/control switch, size banner, reconnecting indicator.
  - **Mac controls**: Keep Awake, Remote Ready, battery, thermal state.
  - **Pair**: QR scanner and manual code entry.
- Reconnects on foreground and on network change; state is rebuilt from `state` and `terminal.snapshot`, so nothing needs to survive in the background.

### Distribution

| Route | A build lasts | Choice |
|---|---|---|
| Development build from Xcode to a registered iPhone | 1 year | For development |
| **Ad Hoc build, installed over the air** | 1 year | **Default for daily use** |
| TestFlight internal | 90 days | No |
| Custom app through Apple Business Manager | No expiry, but Apple review for each update | Revisit if the yearly renewal becomes a burden |

- `scripts/build-mobile.sh` archives and exports an Ad Hoc IPA signed with the team's distribution profile.
- Notchy serves it at `https://<host>:8443/install` (an `itms-services://` manifest link, behind the same device auth for the page, with a one-time token in the manifest URL). Updating the phone app is a tap in Safari, with no cable or Xcode.
- The app reads `ExpirationDate` from its embedded provisioning profile and shows a banner from 30 days before expiry. Notchy reads the same date from the IPA it serves and adds it to the setup page.

## Web client

- Static files in the app bundle: one HTML page, vanilla JS modules, vendored xterm.js. No build step and no CDN.
- Same protocol and pairing as the app.
- Strict CSP (`default-src 'self'`, no inline script), `X-Frame-Options: DENY`, and the WebSocket upgrade checks `Origin` equals `https://<host>:8443`. Terminal text only ever goes into xterm.js, never into HTML.
- Works from Safari and from a Home Screen shortcut.

## Threat model

Asset: a shell with the user's permissions on the Mac, plus everything Claude can do there.

| Attacker | Protection |
|---|---|
| The internet | Listener on loopback; only `tailscale serve` exposes it; Funnel requests refused |
| Another device on the tailnet (own laptop stolen, a server with the same login, a shared-in user) | Login check, then a device key it doesn't have. Optional tailnet access rule limits the port to the phone |
| A web page open on the phone or on a tailnet machine | No cookies; auth is a signature over a server nonce; `Origin` check; CSP |
| Stolen phone, locked | Secure Enclave key needs Face ID or the phone's passcode (`.userPresence`, chosen so re-enrolling Face ID can't lock you out); the app asks again after 30 minutes |
| Another account or app on the Mac takes the local port while Notchy is down | Serve entry removed at quit; iOS app checks the Mac's identity signature and won't sign or drop its pairing for an impostor; a taken port at launch is logged and shown in Settings. Browser pairings can't be protected this way (an impostor page runs its own code), so remove them if that warning appears |
| Stolen phone, unlocked, within the unlock window | Revoke from the Mac, `notchy devices revoke` over SSH, or remove it from the tailnet from any browser. The notch's remote glyph shows when a client is connected |
| Guessing a pairing code | 50 bits, 5 minutes, 5 attempts, single use, and the Tailscale login check first |
| Another macOS user or a sandboxed app on this Mac | Can reach `127.0.0.1` and forge headers, but still needs a device key; pairing codes only appear on screen or over the owner's SSH |
| A program running as the user | Out of scope: it can already do everything the server can |
| Untrusted terminal output (a link, escape sequences) | Rendered by a terminal emulator only; links open only on an explicit tap, and show their address first |

Not protected: someone who fully controls the user's Tailscale account *and* a paired device. Recommend 2FA on the Tailscale account.

## Phases

| Phase | Delivers | Useful on its own because |
|---|---|---|
| **0** | Setup page, Remote Ready (with helper), status item toggle | Makes SSH and Screen Sharing dependable today |
| **1** | `RemoteServer`, pairing, control socket and `notchy` CLI, `TerminalMirror`, web client | Full remote use from Safari |
| **2** | iOS app, Ad Hoc over-the-air install, expiry warnings | Better keyboard, Face ID, no browser quirks |
| **3** | Hook-based status and quick replies; optional Wake-on-LAN relay; optional direct APNs push | Nicer, not needed |

## Open questions to settle before building

1. **SwiftTerm size control:** confirm `resize(cols:rows:)` plus suppressing the frame-driven resize in `ClickThroughTerminalView` keeps the Mac view stable and that the grid draws correctly when smaller than the view.
2. **Snapshot fidelity:** wide characters, combining marks and hyperlinks (OSC 8, which `FileNameLinks` writes) in the ANSI serializer.
3. **`claude --settings`:** does it merge hooks with the user's settings, including in separate-login groups?
4. **`tailscale serve`** with the Mac app's CLI: persistence across reboots and Tailscale updates, behavior when port 8443 is taken.
5. **Lid closed with `disablesleep`:** heat in a bag, and whether Wi-Fi stays up with the lid closed on this Mac.
6. **Web fallback default:** on (easier recovery) or off (smaller attack surface)? Current choice: on, with its own device entry.
7. **Unlock window length:** 15 minutes, or ask for Face ID on every connection?
