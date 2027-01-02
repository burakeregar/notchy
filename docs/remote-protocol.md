# Notchy remote protocol, version 1

The Swift types live in `Notchy/Remote/Shared/RemoteProtocol.swift` (shared by the Mac app and the iOS app). The web client in `Notchy/RemoteWeb.bundle` speaks the same protocol. Background and security reasoning: [remote-access-design.md](remote-access-design.md).

## Transport

- Base URL: `https://<mac>.<tailnet>.ts.net:8443` (the port is a Notchy setting). Notchy listens on `127.0.0.1` and `tailscale serve` publishes it with a real certificate.
- Every request must arrive through `tailscale serve`: it carries `Tailscale-User-Login`, which must be the Mac owner's login, and no `Tailscale-Funnel-Request`. Other requests get `403`. `Host` must be exactly the Mac's public host (`<mac>.<tailnet>.ts.net:<port>`; serve passes it on and refuses other host names), else `421`. `X-Forwarded-Host` is ignored.
- Notchy removes the serve entry when it quits and adds it back at launch, so the address never forwards to a port nobody owns.
- All dates are seconds since 1970 as numbers. UUIDs are uppercase strings in JSON.

## HTTP endpoints

| Method and path | Auth | Purpose |
|---|---|---|
| `GET /` and `GET /pair` | tailnet login | The web client (`index.html`). `/pair#<code>` is what the pairing QR code opens |
| `GET /static/<file>` | tailnet login | Files from `RemoteWeb.bundle` |
| `GET /healthz` | none | `ok` |
| `POST /v1/pair` | tailnet login + pairing code | Register a device key (below) |
| `GET /v1/ws` | tailnet login, then device signature | The live WebSocket |
| `GET /install/<token>/manifest.plist`, `GET /install/<token>/NotchyMobile.ipa` | install token | Over-the-air install of the iOS app. A token works for 10 minutes and only while the device that asked for it is still paired |

### Pairing: `POST /v1/pair`

Request body (JSON, `PairRequest`), sent with `Content-Type: application/json` (anything else gets `415`; a cross-origin `Origin` gets `403`, so other web pages can't post here):

```json
{"code": "7K3QM-X9D2A", "publicKey": "<base64 X9.63, 65 bytes>", "deviceName": "Burak's iPhone", "platform": "ios", "scope": "full"}
```

- `code`: as shown on the Mac, in any case, with or without the dash. Look-alikes are accepted (O for 0, I or L for 1).
- `publicKey`: P-256 public key, uncompressed X9.63 (`0x04‖X‖Y`). WebCrypto: `exportKey("raw", publicKey)`. CryptoKit: `publicKey.x963Representation`.
- `platform`: `ios` or `web`. `scope`: `full` or `view`, but ignored: the scope is chosen on the Mac when the code is made (`notchy pair view`, or "View only" in the pairing sheet).

Success: `200 {"deviceId": "...", "macName": "...", "ownerLogin": "...", "macPublicKey": "<base64 X9.63>"}`. `macPublicKey` is the Mac's identity key: pin it and check the handshake with it (below). Failure: `400`/`403`/`429` with `{"error": "<code>", "message": "<text for people>"}`. Error codes: `invalid_code` (wrong, used or expired), `too_many_attempts`, `bad_request`, `forbidden`.

Codes are single-use, valid for 5 minutes, and burned after 5 wrong attempts.

## WebSocket: `GET /v1/ws`

Text frames are JSON objects with a `type`. Binary frames are terminal bytes: 16 raw bytes of the tab's UUID, then the payload.

### Handshake

1. Client → `{"type":"hello","deviceId":"…","protocolVersion":1,"appVersion":"1.0","platform":"ios","clientNonce":"<base64 32 random bytes>"}`
2. Server → `{"type":"challenge","nonce":"<base64 32 bytes>","serverTime":…,"serverSignature":"…"}`

   `serverSignature` (present when the hello had a `clientNonce`) is the Mac's identity key signing

   ```
   notchy-remote-v1-server\n<clientNonce>\n<host>\nchallenge:<nonce>
   ```

   (raw `r‖s`, base64). A client that pinned `macPublicKey` checks it and signs nothing if it doesn't verify: something else is answering at the Mac's address. The iOS app does this. The web client can't gain from it (a page served by an impostor runs the impostor's code), so it skips it.
3. Client signs the UTF-8 bytes of

   ```
   notchy-remote-v1\n<nonce>\n<deviceId>\n<host>
   ```

   where `<host>` is exactly the `Host` the client connected to (`location.host` in a browser, e.g. `mac.tail1234.ts.net:8443`). ECDSA P-256 with SHA-256. The signature is sent in raw `r‖s` form (64 bytes, which is what WebCrypto produces and CryptoKit's `rawRepresentation` gives), base64-encoded:

   Client → `{"type":"auth","signature":"…"}`
4. Server → `{"type":"ready","deviceId":"…","deviceName":"…","scope":"full","protocolVersion":1}` and right after it a `state` message.

On failure the server sends `{"type":"error","code":"auth_failed"|"unknown_device"|"unsupported_version","message":"…"}` and closes. `unknown_device` means the pairing was revoked: the client should offer to pair again. During the handshake it carries a `serverSignature` over `notchy-remote-v1-server\n<clientNonce>\n<host>\nunknown_device`; the iOS app only drops a pairing when that verifies (or when it arrives after `ready`). The web client keeps its stored key until it pairs again.

Before `ready`, the server accepts messages of at most 16 KB, closes the socket on anything but the expected `hello`/`auth` (or on invalid JSON), and drops it 15 seconds after connecting.

The server closes a socket that sends nothing for 60 seconds; clients send `{"type":"ping"}` every 20 seconds and get `{"type":"pong"}`.

### Server → client

| `type` | Fields | Meaning |
|---|---|---|
| `state` | `tabs: [RemoteTab]`, `groups: [RemoteGroup]`, `mac: RemoteMacState` | Full state. Sent after `ready` and whenever something changes, at most twice a second |
| `terminal.snapshot` | `tab`, `cols`, `rows`, `data`, `mode`, `controller`, `controllerName` | Recreates the terminal: the client resets its emulator, sets it to `cols`×`rows`, then writes `data` (ANSI text). `data` starts with `ESC c` and ends by restoring the cursor position and the modes that matter (alternate screen, bracketed paste, application cursor keys, hidden cursor). Sent after every `terminal.attach` (also on a tab that is already attached, so attaching again is how a client asks for a fresh copy), after any size change, and after output was dropped because the client was too slow |
| binary frame | tab UUID + bytes | Live output for an attached tab. Write it to the emulator as is |
| `terminal.exited` | `tab` | The tab's shell ended |
| `screen.started` | `screen` (`width`, `height` in video pixels; `pointWidth`, `pointHeight` of the display; `displayName`) | The screen stream (re)started or changed format. A binary parameter-sets payload follows, then frames from the next keyframe |
| `mac.state` note | `mac.accountName` | The Mac account's short name, for the iPhone app's Unlock Mac sign-in |
| `windows` | `apps`: `pid`, `name`, `bundleId`, `icon` (64×64 PNG, base64), `isActive`, `isHidden`, `windows` (`id`, `title`, `minimized`) | Reply to `windows.list`: the app in front first, then by the order of their windows on screen, then apps with windows elsewhere (another Space, minimized), then the rest. Window ids last until the next list |
| `screen.state` | `screenState` (`locked`, `canControl`, `viewers`) | Sent when it changes: the Mac is locked (synthetic input can't unlock it), Notchy lacks Accessibility (watching still works), who is watching |
| `screen.stopped` | `code`, `message` | The stream ended on the Mac's side: `screen_permission` (no Screen Recording), `mac_stopped` (Stop on the Mac), `screen_error` |
| `image.attached` | `tab` | Answer to `terminal.image`: the image was saved and its path pasted into the tab's prompt |
| `install` | `url`, `expiresAt` | Answer to `install.request`: an `itms-services://` link valid for 10 minutes |
| `error` | `code`, `message` | A request failed (`forbidden` for a `view` device, `no_such_tab`, `bad_request`, `no_build`, `image_invalid` or `image_failed` for `terminal.image`) |
| `pong` | | |

`RemoteTab` order is the Mac's tab order (groups contiguous, ungrouped first). `RemoteTab.status` is one of `idle`, `working`, `waitingForInput`, `interrupted`, `taskCompleted`. `controller` is `"mac"` or the device id of the client controlling the size, and `controllerName` is that device's name (absent when the Mac controls it).

Every non-optional field of `RemoteTab` and `RemoteMacState` is always present (`quickReplies` is `[]` when there are none), so a strict decoder can rely on them. `mobileBuildVersion` is `"<version> (<build>)"`.

### Client → server

| `type` | Fields | Scope | Meaning |
|---|---|---|---|
| `terminal.attach` | `tab`, `cols`, `rows`, `mode` | view | Start receiving a tab. `mode`: `view` (keep the Mac's size), `control` (resize the tab to `cols`×`rows`), `auto` (control if nobody has used the Mac for 2 minutes, otherwise view). Starts the tab's terminal if it hasn't started. A client can attach to several tabs |
| `terminal.detach` | `tab` | view | Stop receiving it. If this client controlled the size, the Mac gets it back 10 seconds later unless the client attaches again |
| `terminal.resize` | `tab`, `cols`, `rows` | full | New size while in control (rotation, keyboard shown or hidden) |
| `terminal.takeControl` | `tab`, `cols`, `rows` | full | Switch from view to control |
| `terminal.releaseControl` | `tab` | full | Give the size back to the Mac now |
| binary frame | tab UUID + bytes | full | Keyboard input for the tab, exactly as a terminal would send it (`\r` for Return, `\u{1b}` for Esc, `\u{3}` for Ctrl-C, `\u{1b}[A` for Up). Input from a client in view mode also takes control. A frame that holds nothing but terminal replies (device attributes `CSI … c`, cursor position `CSI … R`, status `CSI … n`, mode reports `CSI … $y`, focus `CSI I`/`CSI O`, OSC color replies, DCS strings) is dropped: the client's emulator answering the program's queries must neither reach the shell twice nor count as typing. Clients should still avoid sending them |
| `terminal.image` | `tab`, `image` (base64 JPEG or PNG; the whole message may be at most 8 MB) | full, attached to the tab | Attach an image to the prompt: the Mac checks the file type by its first bytes, saves it in `~/Library/Caches/Notchy/Images` (0600, removed after 7 days) and pastes its shell-escaped path into the tab (as a bracketed paste when the terminal has that mode on), which Claude Code turns into an image attachment. Doesn't take control of the tab's size. Answered with `image.attached`, or `image_invalid` / `image_failed`. Logged in remote.log. The iPhone app sends JPEG at most 2400 pixels on the long side |
| `tab.start` | `tab` | full | Start a restored tab's terminal (resumes its Claude conversation) |
| `tab.create` | `groupId` (optional) | full | New tab, like the + button |
| `tab.close` | `tab` | full | Close the tab like its close button on the Mac: ends its shell and whatever runs in it, and removes the tab. Clients attached to it get `terminal.exited`; the Claude conversation stays resumable with `claude --resume`. Logged in remote.log |
| `tab.select` | `tab` | full | Select the tab in the Mac panel too |
| `keepAwake.set` | `keepAwake`: `off`, `on`, `1`, `3`, `5` | full | Keep Awake from the status item menu (hours for the timed options) |
| `remoteReady.set` | `on` | full | Remote Ready mode |
| `screen.start` | `maxWidth` (480–3840, default 1920), `fps` (5–60, default 30), `bitrate` (kbit/s, 300–40000, default 6000) | full | Watch the main display. Sent again to change the settings |
| `screen.stop` | | full | Stop watching (also implied by disconnecting). Capture stops when nobody watches |
| `screen.keyframe` | | full | Ask for a keyframe (after a decoding error) |
| `screen.input` | `input`: `kind` (`move`, `down`, `up`, `click`, `scroll`, `key`, `text`), `x`, `y` (fractions of the display from its top-left), `button` (`left`/`right`), `clickCount`, `dx`/`dy` (scroll: finger movement in display points, content follows the finger), `key` (named key or one character), `modifiers` (`command`, `shift`, `option`, `control`), `text` | full, while watching | Pointer and keyboard on the Mac. Errors: `screen_accessibility` when Notchy lacks the Accessibility permission |
| `windows.list` | | full, while watching | Ask for the running apps and their windows; answered with `windows` |
| `windows.focus` | `windowId` (from the last `windows`) or `pid` | full, while watching | Bring that window, or that app, to the front (unminimizes and unhides; an app with no window opens one, as from the Dock). Errors: `screen_window_gone`, `screen_accessibility` |
| `screen.action` | `action`: `missionControl`, `showDesktop`, `appWindows` | full, while watching | Opens Mission Control in that mode |
| `display.prepare` | | full | The client is using macOS Screen Sharing (Unlock Mac). With the lid closed and no other display, Notchy adds a virtual display so the Mac has a screen to show once it's unlocked; watching the screen (`screen.start`) does the same. Per connection: send it again after reconnecting |
| `display.release` | | view | Done with Screen Sharing. The virtual display goes once no client wants one and the Mac is unlocked (while it is locked, macOS can't remove it) |
| `install.request` | | full | Ask for an install link for the iOS app |
| `ping` | | view | |

### Sizes

- In `view` mode the snapshot's `cols`×`rows` is the Mac's size; the client shows that grid as is (fit to width, scroll or zoom).
- In `control` mode the server resizes the tab to the client's size before the snapshot, so they match.
- When control moves (another client takes it, the Mac user presses a key in that tab, or the 10-second hand-back), every attached client gets a fresh `terminal.snapshot` with the new size, `mode` and `controller`.
- Claude Code redraws its whole screen after a size change, so the picture settles a moment after the snapshot.

## Screen stream

Binary frames whose 16-byte id is `5C2EE000-0000-4000-8000-000000000001` carry the screen instead of a tab's output. The payload after the id is:

| Bytes | Meaning |
|---|---|
| 1 | kind: `1` parameter sets, `2` frame |
| 1 | flags: bit 0 set on a keyframe |
| 8 | presentation time in microseconds, big-endian |
| rest | kind 1: H.264 SPS then PPS, each as a 2-byte big-endian length and its bytes. Kind 2: one H.264 access unit in AVCC form (4-byte big-endian length before each NAL unit) |

The Mac captures with ScreenCaptureKit only when the screen changes and encodes with VideoToolbox in low-latency mode (no frame reordering). A viewer gets a keyframe when it starts and whenever it asks; a viewer with more than 768 KB queued skips frames until the next keyframe, which the server then requests. Only full-access devices can watch or send input, and starting and stopping are logged in remote.log. While anyone watches, a bar on the Mac names the viewers and has a Stop button, and the display is kept awake.

## Install flow for the iOS app

1. A paired client sends `install.request`.
2. The server answers `install` with `itms-services://?action=download-manifest&url=https://<host>/install/<token>/manifest.plist`. The token is valid for 10 minutes and for any number of requests in that time (iOS fetches the manifest, then the IPA).
3. Opening the link in Safari on the iPhone installs the app (the iPhone must be in the build's provisioning profile).

The IPA comes from `~/Library/Application Support/Notchy/Mobile/NotchyMobile.ipa`, written by `scripts/build-mobile.sh`, with `NotchyMobile.json` next to it (`version`, `build`, `bundleId`, `expiresAt`).
