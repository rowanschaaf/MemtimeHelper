# MemtimeHelper

Swift macOS menu-bar app (no Dock icon) that reads conversation/email titles from monitored apps via the macOS Accessibility API and writes them directly into Memtime's local SQLite database — so Memtime tracks time per *conversation* (Claude) or *thread* (Outlook), not per app.

User-facing overview lives in [README.md](README.md). This file is for working in the codebase.

## Commands

```bash
# Build
cd MemtimeHelper && xcodebuild -scheme MemtimeHelper -destination 'platform=macOS' build

# Test
cd MemtimeHelper && xcodebuild test -scheme MemtimeHelper -destination 'platform=macOS'

# One-time: sign with your own certificate (keeps the Accessibility grant across rebuilds)
cp MemtimeHelper/Signing.local.xcconfig.example MemtimeHelper/Signing.local.xcconfig

# Regenerate .xcodeproj after adding/removing source files
cd MemtimeHelper && xcodegen generate

# Open in Xcode
open MemtimeHelper/MemtimeHelper.xcodeproj

# Verify Claude.app bundle ID
osascript -e 'id of app "Claude"'

# Inspect Memtime's DB (rows are unix-seconds timestamps)
sqlite3 "$HOME/Library/Application Support/memtime/user/core.db" \
  "SELECT id, title, datetime(start,'unixepoch','localtime'), datetime(end,'unixepoch','localtime') \
   FROM TTracking WHERE program='com.anthropic.claudefordesktop' ORDER BY start DESC LIMIT 10;"
```

## Architecture

```
MemtimeHelper/                    ← Xcode project root
  project.yml                     ← xcodegen spec — edit this, NOT the .xcodeproj
  Signing.xcconfig                ← Default (ad-hoc) signing; optional-includes
                                    Signing.local.xcconfig (gitignored)
  MemtimeHelper/                  ← App source
    MemtimeHelperApp.swift        ← @main, MenuBarExtra scene
    AppDelegate.swift             ← Lifecycle, login item, starts WorkspaceObserver and CaptureEngine
    AccessibilityPermission.swift ← AXIsProcessTrusted wrapper
    LaunchEnvironment.swift       ← Detects the XCTest host (skips start-up)

    AppMonitor.swift              ← Protocol all monitored apps conform to
    ClaudeMonitor.swift           ← Reads Claude conversation title from AX tree
    OutlookMonitor.swift          ← Reads Outlook email subject from AX tree
    OutlookContext.swift          ← Outlook-specific helpers

    WorkspaceObserver.swift       ← NSWorkspace notifications + 1s poll loop;
                                    decides UPDATE vs splitSegment per app
    ConversationTracker.swift     ← Per-app change detection (menu bar UX)
    TitleHealth.swift             ← Silent-breakage detector (frontmost time
                                    without a title → alert)
    WindowTitleUpdater.swift      ← SQLite writer; UPDATE / atomic split / recency filter

    CaptureModels.swift           ← ActivitySample, CapturedSegment, SegmentType
    CaptureSchema.swift           ← Store schema text + migrations (must equal docs/capture-store-v1.sql)
    CaptureStore.swift            ← Owns ~/Library/Application Support/ActivityCapture/capture.db
    SingleWriterLock.swift        ← flock on capture.lock; one capture writer per store
    SegmentBuilder.swift          ← Pure segment rules 1–9 (see TimesheetHelper spec 2026-10-05)
    ActivitySampler.swift         ← Sampler protocol + live sampler (frontmost app, AX title, idle, lock)
    BrowserTab.swift              ← EdgeTab.parse: tab text -> BrowserTabResult (tab, privateWindow, unavailable)
    BrowserTabReader.swift        ← @MainActor Edge tab reader (compiled AppleScript, Automation grant)
    CaptureEngine.swift           ← 1 s timer, 30 s checkpoint, write queue, sleep/lock events
    CaptureHealth.swift           ← Pure state: Reason set + stopped reason -> Status (capturing / degraded / stopped)
    CaptureHealthMonitor.swift    ← @MainActor; feeds capture samples to TitleHealth, publishes Status

    AXTreeDumper.swift            ← Diagnostic; menu item dumps full AX tree to ~/Desktop

    AppState.swift                ← Observable status for menu bar
    MenuBarView.swift             ← Menu bar UI
  MemtimeHelperTests/             ← XCTest unit tests
docs/plans/                       ← Design + implementation notes
```

Data flow: every 1s, `WorkspaceObserver` first reconciles its tracked PIDs against the running apps, then polls each `AppMonitor.currentTitle(for:)`. If non-nil, it either `update`s the open `TTracking` row's title or — when the title differs from the last write — calls `splitSegment` to atomically close the open row and insert a fresh one with the new title.

## Gotchas

**xcodegen workflow:** Never edit `MemtimeHelper.xcodeproj` directly. Edit `project.yml`, then run `xcodegen generate`. The `.xcodeproj` is regenerated from the spec.

**No sandboxing:** The app must NOT be sandboxed. Sandboxing blocks cross-process Accessibility API access (`AXUIElement`), which is the core mechanism. Do not add `com.apple.security.app-sandbox` to the entitlements.

**Signing lives in xcconfig, not project.yml:** `Signing.xcconfig` (committed) defaults to ad-hoc signing and optional-includes `Signing.local.xcconfig` (gitignored) for a personal certificate. Do not add `CODE_SIGN_*` or `DEVELOPMENT_TEAM` to `project.yml` target settings. Target settings override the xcconfig, so they block the local file. The repo is public, so personal team IDs stay out of it.

**Pin the certificate by name, never by hash:** The Accessibility (TCC) grant follows the app's designated requirement, which matches on the certificate CN. A renewed certificate keeps the CN, so a name pin survives renewal. A SHA-1 hash pin does not: it broke the build once, when the pinned certificate expired. A build signed ad-hoc or by a different certificate loses the grant. Compare `codesign -d -r- <built.app>` with the installed app before you replace it.

**Test host skips start-up:** `MemtimeHelperTests` uses the app as its test host. With `Signing.local.xcconfig`, the Debug test host has the installed app's bundle ID and designated requirement, so it inherits the Accessibility grant. `AppDelegate` checks `LaunchEnvironment.isTestHost()` and returns before login-item registration, native capture, the permission prompt and the observer. Without this guard, every test run polls Claude and Outlook beside the installed app. It can then write to `capture.db` and to Memtime's `core.db`. `LaunchEnvironmentTests.test_isTestHost_inThisTestRun` fails if Xcode stops setting `XCTestConfigurationFilePath`.

**Accessibility permission:** Requires Privacy & Security → Accessibility permission. Without it, `AXIsProcessTrusted()` returns false and all AX calls silently fail — no errors, just `nil` results.

**CF ownership:** Use `takeUnretainedValue()` (not `takeRetainedValue()`) for `kAXTrustedCheckOptionPrompt` — it is a `+0` global constant.

**Bundle ID:** Claude.app bundle identifier is `com.anthropic.claudefordesktop` (NOT `com.anthropic.claude`).

**Enhanced AX every poll:** `ClaudeMonitor` re-sends `AXEnhancedUserInterface` and `AXManualAccessibility` on the application AX element on every call. Setting these once per pid (the previous approach) routinely produced stub trees and persistent nil reads when Claude backgrounded or window state churned. Don't reintroduce a one-shot guard.

**Observer follows relaunch:** `WorkspaceObserver` does not trust launch/terminate notifications alone. An auto-update relaunch of Claude on 2026-11-19 12:31 delivered no launch event, so the observer skipped Claude for hours and Memtime logged bare "Claude". Every poll calls `reconcileRunningApps()`, which adopts a new or changed PID and gives a vanished app the terminate side effects. The 1 s timer runs for the observer's lifetime, even with no monitored app running, so a launch with a missed notification is found within one poll. Do not stop the timer when `activeApps` is empty. The PID lookup is injected (`runningPID`) for tests.

**Don't write on nil:** `WorkspaceObserver` skips DB writes when a monitor returns nil. A nil read is almost always a transient AX hiccup (backgrounded window, mid-transition). Writing the bare app name as fallback overwrites the last good title and segments cleanly into garbage.

**Recency filter on every SQL:** Memtime's DB accumulates `end IS NULL` orphans from past crashes going back years. Every statement in `WindowTitleUpdater` filters open rows to `start > now - 3600`. Without this, polls silently mutate ancient rows. Do not remove.

**Atomic split + no phantom inserts:** `splitSegment` wraps close+insert in `BEGIN IMMEDIATE`. If the close affected zero rows (Memtime hasn't opened a recent row for this app), the insert is skipped — we never materialise tracking rows Memtime didn't authorise.

**AX anchor for Claude:** Each real conversation pane has exactly one anchor element. `ClaudeTitle.isAnchor` (in `AXNode.swift`) accepts five known shapes: `AXPopUpButton desc="Session actions"` (≤ 1.14271.0), `AXButton desc="{title}, rename session"` (2.19675.0), `AXToolbar desc="Session tools"` (5.1231.2+, Code), `AXButton desc="{title}, rename chat"` (Claude 5, Chat and Cowork) and `AXToolbar desc="{title} controls"` holding an `AXHeading` or `AXPopUpButton` titled "{title}", with a region named "{title}" as an ancestor or sibling (19.39161.4, thread panes). The `", rename project"` button names a project and is never an anchor. The launcher home pane has no anchor, so panes without a conversation are ignored. With multiple panes, the one containing `kAXFocusedUIElementAttribute` wins (`pickPane`). The sidebar session list has many `AXButton title="{status} {title}"` rows and `AXPopUpButton desc="More options for {title}"` popups. Neither shape is an anchor. The panes also have a "More options for" popup, so do not anchor on that string.

**Claude title — the layout changes between Claude versions.** It has broken tracking several times:
- ≤ Apr 2026: the title is a titled `AXButton`, a direct sibling of the anchor: `[AXPopUpButton title="{project}", AXButton title="{conversation}", AXPopUpButton desc="Session actions"]` under one AXGroup.
- 1.14271.0 (Jun 2026): the header split into two sibling groups: `[AXButton title="{conversation}", …toggles, AXPopUpButton title="{project}"]` and `[Terminal, Diff, Preview, AXPopUpButton desc="Session actions"]`. The old preceding-sibling logic returned nil, and Memtime logged bare "Claude" for ~11 days.
- 2.19675.0 (dumped 2026-10-04): "Session actions" is gone. The header is `[Remote Control, AXButton desc="{conversation}, rename session", AXPopUpButton desc="More options for {conversation}", AXPopUpButton title="{project}"]` and `[Terminal, Changes, Browser, View options, Close split view]`. The title button has no `title` attribute. Memtime logged bare "Claude" from 2026-09-07 to 2026-10-05 (46 h). The Claude version that first made this change is not known; no dump exists between June and October.
- 5.1231.2 (dumped 2026-11-12): the rename button is gone. The header is `AXToolbar desc="Session tools"` > `[AXHeading title="{conversation}", AXPopUpButton desc="More options for {conversation}"]` and `[Session rail, Terminal, Changes, Browser, Files, View options]`. The toolbar is the anchor; the title is the first `AXHeading` inside it. Memtime logged bare "Claude" from about 2026-11-12 17:55, after Claude installed the update on 2026-11-11.
- Chat and Cowork in Claude 5 (dumped 2026-11-25): the header is `AXToolbar desc="Page tools"` > `AXHeading title="{conversation}"` > `AXButton desc="{conversation}, rename chat"`. Before this fix, Chat and Cowork time recorded bare "Claude", or carried the last Code title for up to 60 s. An artifact page has no header at all.
- 19.39161.4 (dumped 2026-12-20): a conversation opened from a project page is a thread pane beside the "Primary pane". The pane is a region titled "{conversation}" with two `AXToolbar desc="{conversation} controls"`: the first holds the pane tabs, the second holds `AXHeading title="{conversation}"` > `AXButton title="{conversation}"` (no ", rename chat"), and a bare "More options" popup. The second toolbar is the anchor. The project page has `AXToolbar desc="Page tools"` > `AXHeading` > `AXButton desc="{project}, rename project"`, and the window and page web area are titled for the *project* ("{project} — Claude", "{project} - Claude Code"), so `pageTitle` reads nil when a rename-project button is present. An artifact panel also has a "{artifact} controls" toolbar with a heading, but its region is "Artifact panel: {artifact}", so it never anchors. Titles stopped being read at 11:02 on 2026-12-20, after Claude installed the update on 2026-12-19.
- 19.39161.4 with the Browser pane open and the sidebar collapsed (dumped 2026-12-22, no Claude update): the thread header moves into `AXGroup[AXApplicationDialog] "Browser"`, outside the main landmark. There is one `AXToolbar desc="{conversation} controls"`, holding `AXPopUpButton title="{conversation}"` (no heading), "More options" and "Close"; the region "{conversation}" (title only) is the toolbar's *sibling*. The window and page web area are titled with the bare project name (no " — Claude" suffix), and the project page has no "Page tools" or rename-project button, so `pageTitle` already reads nil. The PR 13 anchor needed a heading, so this view fell back to the window title from 2026-12-22.

`ClaudeTitle.extract` handles both anchors. For the rename button, the title is its `desc` without the ", rename session" suffix. For "Session actions", it walks *up* from the anchor and, at each ancestor, searches the subtree for the first titled `AXButton` (climb and descent are depth-bounded to stay inside the header). It is pure and unit-tested via the `AXNode` protocol: see `ClaudeTitleTests`. Add a case there when the tree shifts again. If it breaks again, run `AXTreeDumper` (menu bar → "Dump Claude AX Tree…", writes to ~/Desktop), diff against the dumps, and add the new shape to `isAnchor`/`extract`. Do not commit dumps: they contain real session titles. The `AXWebArea` title is a fallback only, through `ClaudeTitle.pageTitle(inWindow:)`, when the window has no anchor (an artifact page, for example). In Claude 5 the page web area is titled "{conversation} - Claude" (or " - Claude Code"). Before 2.19675.0 it was "Claude" in every dump, which has no suffix and reads as nil. View titles ("Settings", "New chat", "New task") also read as nil.

**Title health signal:** Title extraction broke silently twice, and both times nothing reported it for weeks. `TitleHealth` counts cumulative *frontmost* time with nil reads, and any successful read resets it. At 600 s, the title alert fires. `CaptureHealthMonitor` runs it, fed by capture samples (`ActivitySample.extractedTitle`), not by `WorkspaceObserver`. The `observer.onHealthEvent` callback is no longer wired in `AppDelegate`. The `WorkspaceObserver` and `AppState.degradedApps` code stays until M6 removes the Memtime writer. The alert notification repeats at most once per calendar day while the app stays degraded. Background time never counts, because a backgrounded Claude returns stub trees. A poll gap adds 5 s at most, so wake from sleep does not count. Only monitors with `expectsTitleWhenFrontmost == true` take part (Claude yes, Outlook no: Calendar and compose views have no reading pane). `TitleHealthThresholdSeconds` in the app's defaults overrides the 10-minute threshold. To test it live, run `defaults write com.memtimehelper.MemtimeHelper TitleHealthThresholdSeconds -int 20`, then relaunch. Delete the key afterwards.

**Menu bar states (`CaptureHealth`):** `AppState.refreshStatus` picks the menu bar state in this priority order: Stopped, then Degraded, then "Accessibility permission needed", then the active app titles. Stopped (octagon icon) means the capture engine did not start, for example a second instance owns `capture.lock` or the store could not start. Nothing stops the engine after it starts. "Accessibility permission needed" shows only before the first sample; after that Degraded reports the missing permission, and the title check is skipped while it is missing. Degraded (warning triangle) lists every active reason: Accessibility permission missing, Automation denied for a browser, titles not read for an app, or store writes failing. Capturing falls through to the app titles. `AppDelegate` posts two notifications: "Native capture has stopped" on the Stopped state, and "{app} titles are not being tracked" on the title alert. Only the title alert uses `TitleHealthThresholdSeconds`.

**Capture store is a cross-language contract:** TimesheetHelper reads `capture.db` in native mode. `docs/capture-store-v1.sql` is the canonical schema and `CaptureSchemaTests` fails if `CaptureSchema.v1` drifts from it. Migrations only add tables or columns — never rename or drop — so an older TimesheetHelper keeps working. After a schema change, copy the file to TimesheetHelper's `tests/fixtures/`.

**Two writers run until cutover:** `WorkspaceObserver` + `WindowTitleUpdater` still write extracted titles into Memtime's `core.db` (so Memtime stays a fair baseline for the side-by-side run). `CaptureEngine` writes only to `capture.db`. Never point new code at `core.db`.

**Closed segments only:** `segments.end` is never NULL. The open segment lives in `open_segment` (checkpointed every 30 s) and is recovered at launch. Do not reintroduce Memtime-style open rows.

**Bounded carry-forward:** a nil extractor read keeps the last good title for at most 60 s (rule 4), then falls back to the window title with `enricher` NULL (rule 5). Lengthening the limit hides extractor outages — the September 2026 Claude outage ran 28 days unnoticed.

**Interruptions close at the last input:** sleep, display sleep, screen lock, user switch, the first locked sample and a gap of more than 10 s all end an active segment at the last keyboard or mouse input (`SegmentBuilder.closeAtLastInput`), not at the event. Display sleep and auto-lock only fire after idle, so closing at the event books that idle as work. An open `offline` segment still ends at the event. Do not change these closes back to the event time.

**Segments from one engine never overlap:** `SegmentBuilder` keeps a monotone start floor, so a backwards clock or an interrupt stamped before the last sample can never start a segment before the previous one ended. Do not reset the floor to an earlier time; that reintroduces double-counted time.

**Single writer to capture.db:** `capture.lock` beside `capture.db` is flock'd (`O_CLOEXEC`) for the process lifetime. The test host does not start capture or the Memtime writer (see **Test host skips start-up**). A second writer would recover the live checkpoint at start and duplicate billable time.

**Checkpoint discipline:** `CaptureStore.insert` deletes the checkpoint row. The engine therefore re-checkpoints the open segment after every successful insert, and never writes `checkpoint(nil)` while segments are queued in `pending`. Dropping either breaks the "a crash loses 30 s at most" bound.

**`raw_title` lags on browser segments:** a segment records `raw_title` (the AX window title) from its first tick only. At a window switch AppleScript sees the new Edge window one tick before Accessibility does, so `raw_title` on an Edge segment often names the previous window. `title` and `path` come from one AppleScript call and are correct (probe 2026-11-17). Do not use `raw_title` for attribution.

**Browser URLs need Automation; private windows are never read:** `BrowserTabReader` is `@MainActor`. It runs one compiled AppleScript on the main thread inside the tick. The sampler is not isolated, so it calls the reader with `MainActor.assumeIsolated`. This is safe because `CaptureEngine` is `@MainActor` and calls `sample()` on the main thread. The reader returns `BrowserTabResult`: `.tab`, `.privateWindow` or `.unavailable`. Privacy rules, applied in `LiveActivitySampler.applyBrowserPrivacy` and `SegmentBuilder.describe`:
- **A.** A private window of any browser records only its time: no URL, no tab title and no window title. The segment has `title` "Private window", `raw_title` NULL and `path` NULL. Edge is detected by window mode; Edge InPrivate and Chrome Incognito are also detected by the title markers "(InPrivate)" and "(Incognito)". The markers are English only, so a localised browser can evade them.
- **B.** Safari records no titles. Every Safari segment has `title` "Safari", `raw_title` NULL and `path` NULL. AppleScript gives no way to tell a private Safari window from a normal one (checked 2026-11-17).
- **C.** In any app, an AX window title that contains "(InPrivate)" or "(Incognito)" is never stored and marks the sample private. The one exception is a normal Edge tab (`.tab` result): the AX title lags one tick at window switches, so only the title is cleared and the URL and tab title stay.

The script sets a 1 s AppleScript timeout per event (`with timeout of 1 second`). This does not bound the whole script: each Apple Event can take up to 1 s. After a timeout error (`-1712`) the reader skips the next 10 calls (back-off), then tries again. The script resolves `front window` once, so the mode check and the URL read see the same window. The reader first asks for the Automation grant with `AEDeterminePermissionToAutomateTarget` on a background queue. An Apple Event sent while the consent prompt is open blocks the main thread. A denial (`-1743`) stops Edge reads for the process lifetime. `-1744` maps to `.unavailable` and is asked again on the next call. Failures surface as `AppleScriptError`. See the M3 plan, Task 1.

**AX timeouts:** `AppDelegate` sets a global 1.0 s messaging timeout on the system-wide element at launch, so the Claude/Outlook extractors (which create their own elements) cannot hang on an unresponsive app. `LiveActivitySampler.focusedWindowTitle` sets 0.5 s on its own two reads. A hung app must not stall a 1 s tick past the 10 s gap rule, which would split the segment.

**App Nap opt-out:** `CaptureEngine.start()` holds a `ProcessInfo.beginActivity(.userInitiatedAllowingIdleSystemSleep)` token until `stop()`, and the timer has zero tolerance. A windowless menu-bar app is a prime App Nap candidate. Napped timers coalesce, gaps pass 10 s, and segments split. The option still lets the Mac sleep when idle.

**Reactive menu bar icon:** `AppDelegate` conforms to `ObservableObject` and forwards `appState.objectWillChange` via Combine so `MenuBarExtra`'s `systemImage` updates reactively.

## Status

Working end-to-end. Tracks Claude conversations and Outlook threads with per-segment time blocks in Memtime.

Plans: [docs/plans/2026-02-27-memtime-helper.md](docs/plans/2026-02-27-memtime-helper.md)
