# MemtimeHelper

A small macOS menu-bar app that makes [Memtime](https://memtime.com) usefully track time per **Claude.app conversation** and per **Microsoft Outlook email** — instead of lumping everything under one big "Claude" or "Outlook" block.

## Why this exists

Memtime tracks time per *application*. If you spend three hours in Claude Desktop across four different conversations, you get one three-hour `Claude` block. Same with Outlook — every reply in every thread looks identical in your timeline.

MemtimeHelper bridges the gap by reading the active conversation/email title via the macOS Accessibility API and writing it directly into Memtime's local SQLite database. When you switch conversations or threads, it closes the current Memtime tracking row and inserts a fresh one — so your timeline shows distinct, named segments per conversation.

**Before:**
```
09:00 ─┬─────────────────────────────────────┐
       │ Claude (2h 45min)                   │
11:45 ─┴─────────────────────────────────────┘
```

**After:**
```
09:00 ─┬─ Replace D365 with Attio (32min)
09:32 ─┼─ Continue CRM migration (48min)
10:20 ─┼─ Review content strategy (15min)
10:35 ─┼─ Fix Claude Code tracking (1h 10min)
11:45 ─┘
```

MemtimeHelper also records its own activity timeline to `~/Library/Application Support/ActivityCapture/capture.db` (frontmost app, window title, idle). It records the URL and title of the active Microsoft Edge tab for normal windows. It records nothing but the time from private windows of any browser (Edge InPrivate, Chrome Incognito), which it detects by the English title markers "(InPrivate)" and "(Incognito)". For Safari it records only the time, with no titles or URLs. The data is stored only in `capture.db` on this Mac. This needs the Automation permission for Microsoft Edge. TimesheetHelper can read that store instead of Memtime. Both run side by side until the native store proves parity.

## How it works

1. A 1Hz polling loop reads the active conversation/email title from each monitored app's Accessibility (AX) tree.
2. When a new title is observed, it's written into Memtime's `TTracking` table by matching the most recent open row (`end IS NULL`) for the app's bundle ID.
3. When the title *changes* mid-session, the current row is closed and a new one inserted — atomically, in a `BEGIN IMMEDIATE` transaction so Memtime can't slip a row in between.
4. Nil reads (e.g., backgrounded apps with stub AX trees) deliberately *don't* overwrite — your last good title sticks.
5. A 1-hour recency filter ensures we never mutate Memtime's stale orphan rows from past crashes.
6. If Claude is frontmost for 10 minutes in total with no title read, the menu bar icon changes to a warning triangle and a notification appears, at most once a day. This usually means Claude changed its window layout. Use **Dump Claude AX Tree…** to capture the new layout. The capture engine runs this check from its own samples. Set `TitleHealthThresholdSeconds` in the app's defaults to change the 10-minute threshold.

### Menu bar states

The menu bar icon shows the health of native capture. If more than one state applies, the first in this list wins.

- **Stopped** (octagon icon): native capture did not start. For example, a second MemtimeHelper instance owns the capture store, or the store could not start. The menu shows the cause. A "Native capture has stopped" notification appears.
- **Degraded** (warning triangle): capture runs, but part of it is not working. The menu lists each cause: Accessibility permission missing, Automation denied for Microsoft Edge, titles not read for Claude, or segments not saved to the store. The title cause also posts a "titles are not being tracked" notification. While the Accessibility permission is missing, the title check does not run.
- **Accessibility permission needed**: the permission is not yet granted. This shows only until the first capture sample. After that, Degraded reports the missing permission.
- **App titles**: capture is healthy. The menu shows the title of each monitored app that is in use.

Each Claude conversation pane has one anchor element, and the title is read relative to it. Claude 5 anchors on the `Session tools` toolbar in Code, on the `{title}, rename chat` button in Chat and Cowork, and on the `{title} controls` toolbar of a thread pane opened from a project page. Older versions used the `{title}, rename session` button or a `Session actions` popup. A view with no anchor, such as an artifact page, falls back to the page title, "{title} - Claude", except on a project page, whose page title names the project. Claude changes this layout without notice. [CLAUDE.md](CLAUDE.md) records each layout and how to re-derive the anchor.

## Requirements

- macOS 13+ (Ventura)
- [Memtime](https://memtime.com) installed (the app reads/writes its local SQLite DB at `~/Library/Application Support/memtime/user/core.db`)
- Xcode 15+ and [xcodegen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- Accessibility permission granted to MemtimeHelper (System Settings → Privacy & Security → Accessibility)

## Build & run

```bash
# Generate the .xcodeproj from project.yml
cd MemtimeHelper && xcodegen generate

# Build
xcodebuild -scheme MemtimeHelper -destination 'platform=macOS' build

# Or open in Xcode
open MemtimeHelper.xcodeproj
```

The first run will prompt for Accessibility permission. Without it, all AX reads return `nil` silently, so no conversation or email titles are read and nothing is written to Memtime. Native capture still records the frontmost app and idle time, with NULL titles.

### Code signing

A fresh clone builds with ad-hoc signing. This needs no developer certificate. But macOS ties the Accessibility grant to the signature, so each ad-hoc rebuild needs a new grant.

To keep one grant across rebuilds, sign with your own Apple Development certificate. From the `MemtimeHelper/` directory:

```bash
cp Signing.local.xcconfig.example Signing.local.xcconfig
```

Then set `DEVELOPMENT_TEAM` and `CODE_SIGN_IDENTITY` in `Signing.local.xcconfig`. Git ignores this file. Use the certificate name, not its SHA-1 hash, so the configuration continues to work after you renew the certificate.

## Project structure

```
MemtimeHelper/
  project.yml                ← xcodegen spec — edit this, NOT the .xcodeproj
  Signing.xcconfig           ← Default (ad-hoc) signing; includes Signing.local.xcconfig if present
  MemtimeHelper/
    MemtimeHelperApp.swift   ← @main entry point, MenuBarExtra scene
    AppDelegate.swift        ← Lifecycle, login item, starts WorkspaceObserver
    AccessibilityPermission.swift  ← AXIsProcessTrusted wrapper

    AppMonitor.swift         ← Protocol all monitored apps conform to
    ClaudeMonitor.swift      ← Reads conversation title from Claude.app
    OutlookMonitor.swift     ← Reads email subject from Outlook
    OutlookContext.swift     ← Outlook-specific helpers

    WorkspaceObserver.swift  ← NSWorkspace + 1s poll loop
    ConversationTracker.swift ← Per-app change detection
    TitleHealth.swift        ← Detects silent title-extraction breakage
    CaptureHealth.swift      ← Native capture status: capturing / degraded / stopped
    CaptureHealthMonitor.swift ← Feeds capture samples to TitleHealth, publishes status
    WindowTitleUpdater.swift ← SQLite writer (UPDATE / split / atomic txn)
    AXTreeDumper.swift       ← Diagnostic — writes full AX tree to ~/Desktop

    AppState.swift           ← Observable status for menu bar
    MenuBarView.swift        ← Menu bar UI
docs/plans/                  ← Design + implementation notes
```

## Adding a new app to track

The architecture is per-app — each tracked app implements the [`AppMonitor`](MemtimeHelper/MemtimeHelper/AppMonitor.swift) protocol:

```swift
protocol AppMonitor {
    var bundleID: String { get }
    var appDisplayName: String { get }
    var expectsTitleWhenFrontmost: Bool { get }
    func currentTitle(for pid: pid_t) -> String?
}
```

Steps:

1. Use the included **Dump Claude AX Tree…** menu item as a model — adapt `AXTreeDumper` to your target bundle ID and run it to see the AX structure of the app you want to monitor.
2. Find a stable anchor (a unique `AXRole`/`AXSubrole`/`AXDescription` combo near the title you want).
3. Add a new `MyAppMonitor: AppMonitor` implementation. Set `expectsTitleWhenFrontmost` to `true` only if the frontmost app always shows a title. Otherwise the health signal raises false alerts.
4. Register it in [`AppDelegate`](MemtimeHelper/MemtimeHelper/AppDelegate.swift) where the monitor list is built.

## Gotchas

**No sandboxing.** The app is *not* sandboxed and must not be — sandboxing blocks cross-process Accessibility API access (`AXUIElement`), which is the entire mechanism. Don't add `com.apple.security.app-sandbox` to entitlements.

**xcodegen workflow.** Never edit `MemtimeHelper.xcodeproj` directly. Edit `project.yml`, then run `xcodegen generate`. The `.xcodeproj` is regenerated from the spec.

**CF ownership.** `kAXTrustedCheckOptionPrompt` is a `+0` global constant — use `takeUnretainedValue()`, not `takeRetainedValue()`.

**Bundle ID.** Claude.app's bundle identifier is `com.anthropic.claudefordesktop` (NOT `com.anthropic.claude`).

**Enhanced AX handshake.** Chromium/Electron apps (Claude Desktop is one) only expose a stub AX tree to background clients by default. We re-send `AXEnhancedUserInterface` and `AXManualAccessibility` on every poll because Claude collapses its tree under various conditions and one-shot prompts don't survive.

**Memtime's orphan rows.** Memtime's DB accumulates `end IS NULL` rows from past app crashes going back years. The updater filters every SQL statement with `start > now - 3600` so we never mutate ancient rows. Don't remove that filter.

**Race with Memtime.** Both this app and Memtime write to the same DB. Splits use `BEGIN IMMEDIATE` to acquire a write lock for the close+insert pair. Memtime can still open rows *between* our splits — that produces occasional zero-duration duplicate rows which the next split closes. They're benign.

## Limitations

- **Claude Desktop only** for now (Claude Code in the Web/CLI isn't covered).
- Only segments time when the conversation title *changes*. If you stay in one conversation for hours, that's still one block (correctly).
- Nothing is sent off-device. The app reads Claude/Outlook AX trees and writes titles into `~/Library/Application Support/memtime/user/core.db`. Its own capture also reads the frontmost app, the focused-window title of any frontmost app, idle time and screen-lock state, and stores them locally in `~/Library/Application Support/ActivityCapture/capture.db` (mode 0600). No analytics, no network calls.

## License

MIT — see [LICENSE](LICENSE).

## Status

Built for personal use. Sharing in case it's useful to others. Issues and PRs welcome but support is best-effort.
