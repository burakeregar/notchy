# Notchy

A macOS menu bar app that puts Claude Code right in your MacBook's notch. Hover over the notch or click the menu bar icon to open a floating terminal panel with embedded sessions that automatically detect your open Xcode projects.

<!-- Add your screenshot here: ![Notchy](screenshot.png) -->

This is a fork of [adamlyttleapps/notchy](https://github.com/adamlyttleapps/notchy). What it adds and fixes is listed under [Changes in this fork](#changes-in-this-fork).

## Features

- **Notch integration** — hover over the MacBook notch to reveal the terminal panel
- **Xcode project detection** — automatically discovers open Xcode projects and `cd`s into them
- **Multi-session tabs** — run multiple Claude Code sessions side by side; drag tabs to reorder them, and the tab bar scrolls when there are more than fit
- **Tabs remember where you were** — restored tabs reopen in the directory you last `cd`'d into
- **Claude conversations resume** — if Claude Code was open in a tab when Notchy or the Mac restarted, opening the tab resumes that conversation, with `--dangerously-skip-permissions` if you had started it that way. Exit Claude first and the tab reopens as a plain terminal (or starts a new Claude session, for an Xcode project with a `CLAUDE.md`)
- **Tab groups with separate Claude logins** — group tabs under a colored label like browser tab groups (right-click a tab → Move to Group, or right-click +). A group can have its own Claude Code account: its tabs run with their own `CLAUDE_CONFIG_DIR` under `~/.claude-notchy/`, while settings, MCP servers, trusted folders, skills, plugins and conversation history stay shared with your main account. Click a group's label to collapse all its tabs into it; right-click it to rename, recolor, switch its login or ungroup
- **Finished-in-the-background dot** — a tab where Claude stopped working while you were on another tab shows a blue dot until you open it
- **Recently used tabs** — tabs you've typed into in the last 24 hours are tinted green, and the menu bar menu lists sessions by when you last used them (with a "Used 2 hours ago" note), so it's easy to pick up where you left off
- **Full size button** — the button next to + resizes the panel to nearly the full screen width and most of its height; press it again to go back. You can still resize the panel by hand
- **Live status in the notch** — animated pill shows whether Claude is working, waiting, or done
- **Keep Mac awake** — "Keep Mac Awake" in the menu bar menu runs `caffeinate -di` in the background until you stop it, or for 1, 3 or 5 hours. A cup icon in the panel shows while it's on, with the time left on a timed run (click it to stop), and it ends when Notchy quits
- **Git checkpoints** — Cmd+S to snapshot your project before Claude makes changes
- **Smart copy** — Claude Code hard-wraps its output to the terminal width, so copied paragraphs normally paste with line breaks mid-sentence. Cmd+C on such a selection copies a cleaned-up version instead and shows it in an editable card (switch between Cleaned and Original; Esc to close). The clipboard always holds whatever the card shows
- **Edit the prompt like a text field** — at the Claude Code and shell prompts, click to place the cursor, double-click a word, drag, or select everything with Cmd+A or a triple-click. Then type or paste to replace the selection, delete it, or cut it with Cmd+X. Cmd+Z undoes (a paste goes away in one press), Cmd+Backspace deletes to the start of the line, and Cmd+←/→ jump to its ends
- **Selections that stick** — text stays selected while Claude is printing output, so you can copy mid-response
- **Scrolling stays put** — scroll up to read and new output won't pull you back down; a "Jump to bottom" button appears until you return, and typing takes you back to the prompt. Scrollback holds 5,000 lines
- **Clickable paths and links** — click a file path in the terminal to open it (Cmd-click shows it in Finder; apps and scripts are always shown rather than run). File and folder names that Claude highlights work too, even without a full path, with spaces, or shortened with … in the middle, as long as Notchy can find them. Click a web link to open it in your default browser, or Cmd-click to choose the browser. In text you're still typing, a click places the cursor instead; Cmd-click works there too
- **Crash and activity logs** — an activity log and a report for every crash are written to `~/Library/Logs/Notchy/`; open them with "Open Logs Folder" in the menu bar menu

## Tab groups and Claude accounts

A tab group is a colored label followed by its tabs. Any group can have its own Claude Code login, so you can run two accounts side by side.

- **Create a group** — right-click a tab → Move to Group → New Group…, or right-click the + button → New Tab Group…. Choose "Separate Claude Login" or "Default Claude Login"
- **Sign in to the second account** — open a tab in the group and run `claude`; it asks you to sign in once for that group
- **What stays shared** — settings, commands, skills, plugins, and conversation history and memory are the same files as your main account's. MCP servers, trusted folders and the first-run setup are copied from your main account each time a tab in the group starts
- **What is per account** — the login itself, and the sign-ins of MCP servers that use their own OAuth. The copy is one-way: an MCP server added or a folder trusted inside the group does not flow back to your main account
- **Moving tabs** — use the tab's Move to Group menu. If the move changes the login and the tab has a running terminal, Notchy asks first and then restarts it. Dragging reorders tabs within their group
- **New tabs** — + and Cmd+T open the tab in the selected tab's group. Tabs for detected Xcode projects start ungrouped, on the default login
- **Group label** — click to collapse or expand (a white outline means the selected tab is inside); right-click to add a tab, rename, recolor, switch the login on or off, or ungroup

Each separate login lives in a folder under `~/.claude-notchy/`, which also works outside Notchy: `CLAUDE_CONFIG_DIR=~/.claude-notchy/work claude`. Ungrouping keeps the folder, so the login isn't lost.

## Changes in this fork

Added since forking: tab groups with separate Claude logins, clickable paths and links, prompt editing with the mouse and Cmd+Z, smart copy, the full size button, recently used tabs, the finished-in-the-background dot, draggable tabs and a scrolling tab bar, scroll position that holds while output streams, tabs that reopen in their last directory and resume their Claude conversation, crash and activity logs, the keep-awake menu, and the install script.

Fixed since forking:

- **Crashes while Claude was printing** — the status check read the terminal's buffer from a background thread while it was being written; it now runs on the main thread
- **App freezing when git stalled** — checkpoint git commands ran on the main thread; they now run in the background with a 15-second timeout and no interactive prompts
- **Terminals turning black after switching apps** — the terminal now repaints fully, and again when the panel comes back
- **Selection vanishing while Claude prints** — mouse reporting is only on while the running program asks for it
- **Restored tabs opening in the home folder** — the shell now reports its working directory at each prompt
- **"Transcript saving is off" and broken `claude --resume`** — when Notchy was started from inside a Claude Code session, its tabs inherited that session's variables; they are now removed
- **Many tabs pushing the panel off screen** — the tab bar scrolls instead, and a wide panel opened from the menu bar icon stays on screen
- **Clicking a file path showing "The application can't be opened. -50"** — paths are now opened by Notchy itself
- **Permissions lost after every install** — the install script now signs the app with a certificate instead of ad hoc
- **Closing a tab** — now ends its shell right away
- **A stale copy of the app in Spotlight** — the prebuilt app checked in upstream is gone; `scripts/install.sh` builds outside Spotlight's index and removes the previous build first

## Requirements

- macOS 26.0+
- MacBook with a notch (for notch features; menu bar still works without one)

## Building

Open `Notchy.xcodeproj` in Xcode and build (Cmd+B), or from the command line:

```bash
xcodebuild -project Notchy.xcodeproj -scheme Notchy -configuration Debug build
```

To build a Release copy, install it to `/Applications` and relaunch it:

```bash
scripts/install.sh              # add --no-launch to skip relaunching
```

Run it from a terminal outside Notchy, since it quits the running copy. The script signs the app with your Developer ID or Apple Development certificate if you have one, so folder, Automation and Accessibility permissions carry over to the next install. Without a certificate the app is ad-hoc signed and macOS asks again after every install.

## Dependencies

- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) — terminal emulator view (via Swift Package Manager)

## License

[MIT](LICENSE)
