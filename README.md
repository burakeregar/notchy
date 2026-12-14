# Notchy

A macOS menu bar app that puts Claude Code right in your MacBook's notch. Hover over the notch or click the menu bar icon to open a floating terminal panel with embedded sessions that automatically detect your open Xcode projects.

<!-- Add your screenshot here: ![Notchy](screenshot.png) -->

## Features

- **Notch integration** — hover over the MacBook notch to reveal the terminal panel
- **Xcode project detection** — automatically discovers open Xcode projects and `cd`s into them
- **Multi-session tabs** — run multiple Claude Code sessions side by side; drag tabs to reorder them, and the tab bar scrolls when there are more than fit
- **Tabs remember where you were** — restored tabs reopen in the directory you last `cd`'d into
- **Tab groups with separate Claude logins** — group tabs under a colored label like browser tab groups (right-click a tab → Move to Group, or right-click +). A group can have its own Claude Code account: its tabs run with their own `CLAUDE_CONFIG_DIR` under `~/.claude-notchy/`, while settings, MCP servers, trusted folders, skills, plugins and conversation history stay shared with your main account. Click a group's label to collapse it; right-click it to rename, recolor, switch its login or ungroup
- **Recently used tabs** — tabs you've typed into in the last 24 hours are tinted green, and the menu bar menu lists sessions by when you last used them (with a "Used 2 hours ago" note), so it's easy to pick up where you left off
- **Full size button** — the button next to + resizes the panel to nearly the full screen width and most of its height; press it again to go back. You can still resize the panel by hand
- **Live status in the notch** — animated pill shows whether Claude is working, waiting, or done
- **Git checkpoints** — Cmd+S to snapshot your project before Claude makes changes
- **Smart copy** — Claude Code hard-wraps its output to the terminal width, so copied paragraphs normally paste with line breaks mid-sentence. Cmd+C on such a selection copies a cleaned-up version instead and shows it in an editable card (switch between Cleaned and Original; Esc to close). The clipboard always holds whatever the card shows
- **Selections that stick** — text stays selected while Claude is printing output, so you can copy mid-response
- **Scrolling stays put** — scroll up to read and new output won't pull you back down; a "Jump to bottom" button appears until you return, and typing takes you back to the prompt
- **Clickable paths and links** — click a file path in the terminal to open it (Cmd-click shows it in Finder; apps and scripts are always shown rather than run). Click a web link to open it in your default browser, or Cmd-click to choose the browser
- **Crash and activity logs** — written to `~/Library/Logs/Notchy/`; open them with "Open Logs Folder" in the menu bar menu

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

The app is ad-hoc signed, so after a fresh install macOS may ask again for Automation (Xcode) and folder access.

## Dependencies

- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) — terminal emulator view (via Swift Package Manager)

## License

[MIT](LICENSE)
