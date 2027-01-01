# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build

Open `Notchy.xcodeproj` in Xcode and build (Cmd+B). Or from the command line:

```bash
xcodebuild -project Notchy.xcodeproj -scheme Notchy -configuration Debug build
```

There are no tests or linting configured yet.

## Install / release

The app the user actually runs lives in `/Applications/Notchy.app`. After any change, rebuild and reinstall it with:

```bash
scripts/install.sh            # build Release, quit the running app, copy to /Applications, relaunch
scripts/install.sh --no-launch
```

It builds into `.build.noindex/` (gitignored; the `.noindex` suffix hides the intermediate bundle from Spotlight) so `/Applications/Notchy.app` is the only copy Spotlight lists. Avoid leaving Debug builds in DerivedData for the same reason; the script deletes its own build products after installing. Launch by path (`open /Applications/Notchy.app`), since `open -a Notchy` can pick another copy. The script re-signs the build with a certificate from the keychain (Developer ID, else Apple Development, or `NOTCHY_SIGN_IDENTITY`). macOS ties privacy permissions to the signature, and the ad-hoc signature Xcode produces differs per build, so installing an ad-hoc build loses every granted permission. Never copy a plain Xcode build into `/Applications`, and keep the bundle identifier as it is.

The script quits the running Notchy, so it can't be run from a terminal inside Notchy: it would be killed before it installs.

## Overview

Notchy is a macOS menu bar app that provides a floating terminal panel anchored to the MacBook notch, with automatic Xcode project detection. When the user hovers over the notch or clicks the menu bar icon, a floating panel appears with embedded terminal sessions (via SwiftTerm) that auto-`cd` into detected Xcode project directories and launch `claude`.

## Architecture

**App lifecycle**: `NotchyApp` uses `@NSApplicationDelegateAdaptor` to delegate to `AppDelegate`, which owns the `NSStatusItem` (menu bar icon), the `TerminalPanel`, and the `NotchWindow`. The SwiftUI `App` body is an empty `Settings` scene — all UI lives in the panel and notch window.

**Notch integration**: `NotchWindow` is an always-visible `NSPanel` positioned over the MacBook notch. It detects notch dimensions via `NSScreen.auxiliaryTopLeftArea`/`auxiliaryTopRightArea`, tracks mouse hover to trigger the main panel, and expands with a bounce animation (via `CVDisplayLinkWrapper`) when any session is working. `NotchPillContent` (SwiftUI) renders status icons (spinner, checkmark, warning) inside the pill. `NotchDisplayState` computes a priority-based aggregate status across all sessions.

**Session management**: `SessionStore` (singleton, `@Observable`) holds the list of `TerminalSession` values and the active selection. It coordinates with `XcodeDetector` to discover open Xcode projects via AppleScript (with a CGWindow title fallback). Sessions use lazy terminal startup — `hasStarted` is false until the user actually selects a tab. The store also manages sleep prevention (`IOPMAssertion`) while Claude is working, and polls for Xcode projects every 5 seconds when pinned.

**Terminal status detection**: `ClickThroughTerminalView` (subclass of `LocalProcessTerminalView`) reads the terminal buffer on every `dataReceived` (debounced 150ms, always on the main thread — SwiftTerm's line buffer is not thread-safe and reading it from a background queue caused use-after-free crashes) and classifies the output into `TerminalStatus` states: `.working` (spinner chars + token counter), `.waitingForInput` (user prompt `❯`), `.interrupted`, `.idle`. The `idle → taskCompleted` transition uses a 3-second delay to avoid false positives from brief working→idle flickers.

**Terminal embedding**: `TerminalManager` (singleton) owns a `[UUID: LocalProcessTerminalView]` dictionary. Terminals are created on demand, spawning the user's login shell, then sending `cd <project-dir> && clear && claude`. `TerminalSessionView` is an `NSViewRepresentable` that attaches/detaches the terminal view to a container based on the active session ID.

**Resuming Claude conversations**: every 5 seconds and on quit, `SessionStore.updateClaudeSessions` records which conversation is open in each running tab (`TerminalSession.claudeSession`, persisted). `ClaudeSessionTracker` finds it from the pty's foreground process group and the `<config dir>/sessions/<pid>.json` file each claude maintains (undocumented, checked with Claude Code 2.1.351; it follows `/clear` and `/resume`), and reads the process arguments for `--dangerously-skip-permissions`. When a tab's terminal starts and has a record, it runs `claude --resume <id>` with that flag if it was used, or a fresh `claude` if the conversation has no transcript. Exiting claude clears the record. Restored tabs start, and so resume, when they are first shown. A restart caused by a login change resumes too, since transcripts are shared between profiles.

**Links**: `TerminalLinkDelegate` replaces each terminal view's delegate so clicks on links reach `LinkOpener` (everything else is forwarded back to the view). SwiftTerm's default handler passes bare file paths to `URL(string:)`, which Finder rejects with error -50. `LinkOpener` opens URLs as before and resolves paths itself (`~`, relative to the tab's working directory, trailing `:line:col`, and names Claude shortened with `…`, `...` or `*`, which match the newest file in that folder with the same start and end). When no file matches, a lowercase host such as `example.app/r/x` opens as `https://` (`localhost` as `http://`). The view sets `linkHighlightMode = .hover` (SwiftTerm's default only activates links while Command is held) and `ClickThroughTerminalView.linkClicked` decides what a mouse-up over a link means: a plain single click without dragging, in an already-focused panel, opens it after a 0.25 s wait that a second click cancels (so drag-selecting and double-clicking a word don't open links), also in the prompt being edited, where Option-click places the cursor instead; a Command-click reveals a file in Finder instead of opening it and offers a browser menu (`BrowserMenu`) for a web link, and apps and scripts are always revealed rather than run.

**File names without a path**: SwiftTerm only finds URLs and paths by their shape, so `FileNameLinks` covers names like `Play release notes.txt`. When the pointer moves over or presses on a run of one non-default color (Claude colors inline code), it looks the text up on disk: in the tab's working directory, then in folders named nearby in the output, then in the home folder. If it exists, it writes OSC 8 style link data into those cells, and SwiftTerm treats it as any other link. Names wrapped over rows are joined, and so are same-colored words with a plain space between them: Claude colors the spaces in a name in a new reply but not when it reprints a resumed conversation.

**Editing the prompt**: `PromptEditor` (one per `ClickThroughTerminalView`) makes the Claude Code input box and the shell command line behave like a text field: click to place the cursor, Cmd+A or triple-click to select all, and Backspace, typing, paste or Cmd+X act on a selection. It finds the prompt on screen (Claude: the rows between the two `─` rules around the cursor; shell: the cursor's wrapped line, only while the shell is the foreground process), sends arrow keys, and checks where the cursor really landed before the next step, because the screen doesn't show what a wrapped line dropped. Its step counts must never be too high: presses past the end of the text do nothing but would be counted as characters to delete. `[Pasted text #1 …]` and `[Image #1]` placeholders count as one character. Keys typed during an edit are held and replayed. Cmd+Z sends Ctrl+_, which both prompts treat as undo. Selection ends and `isWrapped` are read from SwiftTerm by reflection, so check this after updating SwiftTerm.

**Panel**: `TerminalPanel` is an `NSPanel` (borderless, floating, non-activating) that shows/hides below the notch or status item. It hides on resign-key unless pinned. Supports Cmd+S for checkpoints. Cmd+F opens SwiftTerm's own find bar on the active terminal (it has no menu to open it from), and Cmd+G / Cmd+Shift+G go to the next / previous match. `PanelContentView` composes the tab bar and terminal area.

**Tab bar**: `SessionTabBar` renders tabs with a green/gray dot indicating whether the Xcode project is still open. Tabs support rename (via context menu) and close.

**Tab groups and Claude logins**: `SessionStore.groups` holds `TabGroup` values (name, color, collapsed, optional separate login); a session points at its group with `groupId`. `sessions` is kept ordered so each group's tabs are contiguous (ungrouped first, then group order; `normalizeSessionOrder`), and drag-reordering stays inside a group. A collapsed group hides all its tabs, the selected one included (its chip gets a white outline); picking a tab from the status item menu or creating one expands its group. A group with `usesSeparateLogin` starts its terminals with `CLAUDE_CONFIG_DIR` set to its profile directory under `~/.claude-notchy/` (`ClaudeProfiles`), which gives those tabs their own Claude Code account. `ClaudeProfiles.prepare` symlinks settings, commands, skills, plugins and `projects` (transcripts, memory) back to `~/.claude`, and `syncGlobalConfig` copies user and per-folder MCP servers, folder trust and onboarding state one-way from `~/.claude.json` into the profile's own `.claude.json` before each terminal start (that file also names the signed-in account, so it can't be linked), so only the account differs. The environment is fixed when a shell starts, so any change of a tab's effective config directory (moving groups, toggling the login, ungrouping) restarts its terminal after a confirmation.

**Checkpoints**: `CheckpointManager` creates git snapshots using custom refs (`refs/Notchy-snapshots/<project>/<timestamp>`). It uses a temporary `GIT_INDEX_FILE` to avoid disturbing the user's staging area. Checkpoints can be created (Cmd+S or menu), listed, and restored.

**Diagnostics**: `Diagnostics.swift` holds `Log` (unified log + rotating file at `~/Library/Logs/Notchy/notchy.log`) and `CrashReporter`. The reporter installs async-signal-safe handlers for fatal signals and an uncaught-exception handler that write a backtrace to `~/Library/Logs/Notchy/crashes/`, redirects stderr to `stderr.log` when no debugger is attached (captures Swift runtime trap messages), and keeps a `session.json` marker so the next launch can detect an unclean exit and copy the matching macOS `.ips` report into the crashes folder. "Open Logs Folder" in the status item menu reveals it. Use `Log.info/warning/error(_, category:)` for breadcrumbs.

**Keep awake**: `KeepAwake` (singleton, `@Observable`) runs `/usr/bin/caffeinate -di -w <Notchy pid>` as a background `Process`, with `-t` for the timed options (1, 3 and 5 hours); the status item menu's "Keep Mac Awake" submenu starts and stops it, and the panel's top bar shows a cup, with the time left on a timed run, while it runs. `-w` makes caffeinate exit with Notchy, so it never survives a quit or crash. This is separate from the automatic `SessionStore` sleep prevention while Claude works.

**Remote access** (`Notchy/Remote/`, design in `docs/remote-access-design.md`, wire format in `docs/remote-protocol.md`): lets the owner's iPhone (the `NotchyMobile/` app, or Safari) use the tabs over Tailscale. `RemoteAccess` (singleton) starts `RemoteServer`, a hand-written HTTP/WebSocket server (`HTTPServer.swift`) on 127.0.0.1 only, and publishes it with `tailscale serve` (`TailscaleBridge`). Every request must carry the owner's `Tailscale-User-Login` and no `Tailscale-Funnel-Request`. Devices pair with a one-time 10-character code (`RemoteAuth`) and then authenticate each connection by signing a nonce with a P-256 key (Secure Enclave on iOS); devices live in `~/Library/Application Support/Notchy/remote-devices.json` (0600) and actions go to `~/Library/Logs/Notchy/remote.log`. `NotchyRemoteHost` adapts `SessionStore`/`TerminalManager` to the server: tab state, snapshots serialized from SwiftTerm's buffer (`TerminalSnapshot`), input, and quick replies parsed from Claude's numbered menus. Output reaches the server from `ClickThroughTerminalView.dataReceived`. A phone in control resizes the real pty to its own grid (`remoteGrid`, with a banner over the Mac terminal to take it back); the Mac gets it back 10 s after the phone leaves or when someone types on the Mac. `RemoteReady` keeps the Mac awake for remote use (`caffeinate -is`/`-i`) and, with a sudoers rule installed from Settings, `pmset -a disablesleep 1` for lid-closed use. The iPhone app can also show and control the main display: `ScreenShare` (ScreenCaptureKit capture, VideoToolbox H.264, a floating Stop bar) and `ScreenInput` (CGEvent clicks, scrolls and keys) and `WindowSwitcher` (apps and windows through the Accessibility API, for the app's Windows sheet, plus Mission Control and Show Desktop) plug into the server as its `RemoteScreenSource`; frames use a reserved id in the binary frames, and it needs the Screen Recording and Accessibility permissions. Notchy's stream can't type on the lock screen, so the iPhone app's Unlock Mac is a separate client for macOS Screen Sharing (`NotchyMobile/Sources/ScreenSharing/`, RFB with Apple's account sign-in) that connects to port 5900 over Tailscale without Notchy. `ControlSocket` serves the `notchy` CLI (`notchy-cli.sh`, for SSH when locked out) over a 0600 Unix socket. `RemoteSetupChecks` and `RemoteSettingsView` are the Settings → Remote tab. `Notchy/Remote/Shared/RemoteProtocol.swift` is compiled into the iOS app too; change both sides together. The web client is plain JS in `Notchy/RemoteWeb.bundle/` (vendored xterm.js). `scripts/build-mobile.sh` builds and signs the iOS app into `~/Library/Application Support/Notchy/Mobile/`, which the server offers for over-the-air install. For testing, Debug builds accept `NOTCHY_REMOTE_DEV_NO_TAILSCALE=1` and `NOTCHY_REMOTE_SUPPORT_DIR` (run a copy with another bundle id so it doesn't share settings).

**Hover behavior**: `AppDelegate` manages a dual interaction model — notch hover opens the panel with mouse-tracking that auto-hides when the cursor leaves, while status item click opens normally with resign-key hiding. The backtick key (keyCode 50) is a global hotkey to toggle the panel.

## Dependencies

- **SwiftTerm** (`migueldeicaza/SwiftTerm`) — terminal emulator view (`LocalProcessTerminalView`); the iOS app pins the same version (1.12.0)
- **xterm.js** 6.0.0 and its fit addon, vendored in `Notchy/RemoteWeb.bundle/vendor/` for the web client
- **xcodegen** regenerates `NotchyMobile/NotchyMobile.xcodeproj` from `NotchyMobile/project.yml`

## Entitlements

The app requires `com.apple.security.automation.apple-events` for AppleScript communication with Xcode.
