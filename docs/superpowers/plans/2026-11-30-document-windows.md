# Document Windows Open Where Their App Puts Them — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** New windows from document apps (Preview, TextEdit, QuickTime, iWork, Office, VLC, IINA, Photoshop) are left where the app opened them instead of being sent to the app's last-used spot.

**Architecture:** The off-main-thread kind check (`Shepherd+Kinds.swift`), which already reads each new window's Accessibility traits once, also reads `AXDocument` for apps built on Apple's document framework and records which windows are documents. New-window placement (`Shepherd+AppSpots.swift`) leaves a document window alone, like a dialog. Restores, shortcuts and spot learning are untouched.

**Tech Stack:** Swift 5.9+, SwiftPM (`swift test`), Accessibility API, XcodeGen app.

**Spec:** `docs/superpowers/specs/2026-11-30-document-windows-design.md`

## Global Constraints

- Nothing may hang or slow the Mac: Accessibility is read only on the kind worker (0.5 s timeout), never on the main thread; no extra calls for windows whose kind is already known.
- Only new-window placement changes. Restores after a replug, shortcut moves and spot recording behave exactly as before.
- Built-in list: `org.videolan.vlc`, `com.colliderli.iina`, `com.adobe.Photoshop`. For these, every new main window is a document.
- Sign 1: any `CFBundleDocumentTypes` entry in the app's Info.plist has an `NSDocumentClass` key. Sign 2: the window's `AXDocument` starts with `file://`. A document window needs both (or a listed bundle).
- Log line, exact: `<App> window <id> is a document: left where <App> put it`
- Shortcuts in docs are written ⌃ ⌥ ⌘ key ⇧. Nothing the user reads is drawn faint grey. Public repo: no secrets.

## Review Focus

1. **`AXDocument` not set yet at the first kind read** (Preview may attach the file a moment after showing the window): the window would be placed. Task 1's live check answers whether this happens; if it does, Task 2 treats a standard window of a sign-1 app with no document yet as "kind not known" for up to `newKindWaitLimit` ticks. Test: `testDocumentAppWindowWithoutFileYetIsAskedAgain` (Task 2, only if Task 1 finds the delay).
2. **Safari's browser windows** (Safari passes sign 1): placed as today. Test `testSafariWindowWithoutDocumentIsPlaced`.
3. **VS Code windows showing a `file://`** (no `NSDocumentClass`): placed as today. Test `testFileWindowOfNonDocumentAppIsPlaced`.
4. **An untitled new document** (TextEdit ⌘N, no file): placed as today. Test `testUntitledDocumentIsPlaced`.
5. **A document window after unplug and replug**: put back where it was. Test `testDocumentWindowIsRestoredAfterReplug`.

---

### Task 1: Read a window's document, and confirm Preview reports it

**Files:**
- Modify: `Sources/WindowShepherdCore/Windows/WindowSystem.swift` (`WindowHandle`, `WindowSystem`)
- Modify: `Sources/WindowShepherdCore/Windows/LiveWindowSystem.swift` (the AX window class, ~line 97; `bundleID(pid:)` ~line 193)
- Modify: `Tests/WindowShepherdCoreTests/FakeWindowSystem.swift`
- Modify: `Sources/wsctl/main.swift:45` (`wsctl ax` columns)

**Interfaces:**
- Produces: `WindowHandle.document: String? { get }` (worker) — the window's `AXDocument` string, nil when none or unreadable.
- Produces: `WindowSystem.usesDocuments(pid: pid_t) -> Bool` (main) — sign 1, from `NSRunningApplication(processIdentifier:)?.bundleURL`'s Info.plist; false when unreadable.
- Produces (fake): `FakeWindowSystem.documents: [UInt32: String]`, `FakeWindowSystem.documentApps: Set<pid_t>`.

- [ ] **Step 1:** Add `document` to `WindowHandle` and `usesDocuments(pid:)` to `WindowSystem`; implement both in `LiveWindowSystem` (`kAXDocumentAttribute`; `Bundle(url:)?.infoDictionary?["CFBundleDocumentTypes"]` as `[[String: Any]]`, any entry with `"NSDocumentClass"`) and in the fake (read the two new fields under `locked`).
- [ ] **Step 2:** Add a `document` column to `wsctl ax` output (last column, `-` when nil).
- [ ] **Step 3:** Build and run the suite: `swift build && swift test 2>&1 | command grep -E "Executed [0-9]+ tests"` → same test count as before, `with 0 failures`.
- [ ] **Step 4 (live, needs Charles):** run `.build/debug/wsctl ax 8` in the background, ask Charles to open a PDF in Preview within 8 s and leave it in front. Expected: the Preview window row's `document` is `file:///…pdf`. Also ask him to note whether the window was already full screen by then (Window Shepherd still places it at this point). If `document` is `-`, rerun with Preview already open (to tell "never" from "not yet"); "not yet" activates Review Focus 1 in Task 2; "never" stops the plan and goes back to Charles.
- [ ] **Step 5:** Commit: `git add -A Sources Tests && git commit -m "Read a window's document (AXDocument) and whether its app is document-based"`

### Task 2: Leave new document windows where their app put them

**Files:**
- Modify: `Sources/WindowShepherdCore/Engine/Shepherd+Kinds.swift` (`requestKinds`, `forgetKinds`)
- Modify: `Sources/WindowShepherdCore/Engine/Shepherd.swift` (stored property next to `kinds`)
- Modify: `Sources/WindowShepherdCore/Engine/Shepherd+AppSpots.swift` (`placeNewWindows`, `case true?` branch)
- Test: `Tests/WindowShepherdCoreTests/NewWindowPlacementTests.swift`, `Tests/WindowShepherdCoreTests/ShepherdRestoreTests.swift`

**Interfaces:**
- Consumes: `WindowHandle.document`, `WindowSystem.usesDocuments(pid:)`, fake `documents` / `documentApps` (Task 1).
- Produces: `Shepherd.documentApps: Set<String>` (static, the three bundle IDs); `Shepherd.isDocumentWindow(_ id: String) -> Bool`; stored `documentWindows: Set<String>`, filtered in `forgetKinds`.

- [ ] **Step 1: Write the failing tests** in `NewWindowPlacementTests` (pattern: `testChromeProfilePickerIsNeverPlaced`):

```swift
static let preview = "com.apple.Preview"
func testPreviewDocumentIsLeftWhereItOpened() async {
    let s = make()
    seedFreeSpot(s, full, on: dell, bundle: Self.preview)
    sys.documentApps = [50]; sys.documents[5] = "file:///Users/x/a.pdf"
    addApp(50, "Preview", windows: [(5, rect(100))], bundle: Self.preview)
    await settle(s, 5); s.tick(); await waitUntil { !s.isBusy }
    XCTAssertEqual(sys.frameOf(5), rect(100)); XCTAssertEqual(sys.setCount(5), 0)
    XCTAssertTrue(s.isDocumentWindow("5"))
    XCTAssertTrue(log().contains("Preview window 5 is a document: left where Preview put it"))
}
// testSafariWindowWithoutDocumentIsPlaced: documentApps = [10], no documents[5] → frameOf(5) == dell90
// testFileWindowOfNonDocumentAppIsPlaced: "Code", documents[5] = "file:///x.md", pid not in documentApps → dell90
// testUntitledDocumentIsPlaced: TextEdit, documentApps = [60], no document → dell90
// testListedAppWindowIsLeftAlone: bundle "org.videolan.vlc", no document, not in documentApps → frameOf(5) == rect(100)
// testWebAddressIsNotADocument: documentApps = [10], documents[5] = "https://example.com" → dell90
```

And in `ShepherdRestoreTests` (pattern: `testUnplugReplugRestores`): `testDocumentWindowIsRestoredAfterReplug` — a Preview window with a `file://` document on the Dell is recorded, unplug, replug → back at its Dell frame.

- [ ] **Step 2:** `swift test --filter "NewWindowPlacementTests|ShepherdRestoreTests" 2>&1 | command grep -E "error:|Executed"` → compile error (`isDocumentWindow`, `documentApps` not defined).
- [ ] **Step 3: Implement.** In `requestKinds`, per app on the main thread: `let docs = bundle.map(Self.documentApps.contains) == true ? .all : (system.usesDocuments(pid: pid) ? .file : .none)` (a small private enum is fine); in the worker, for a window answered as a main window, return whether it's a document (`.all` → true; `.file` → `h.document?.hasPrefix("file://") == true`; `.none` → false, and don't read `document` at all). On the main thread, insert ids answered as documents into `documentWindows`. In `placeNewWindows`' `case true?`, if `isDocumentWindow(id)`: log the exact line (app name from `w.app`), `leaveFirstSeen(id)`, `continue`. Cache `usesDocuments` per bundle in a `[String: Bool]` on `Shepherd` so the Info.plist is read once per app.
- [ ] **Step 3b (only if Task 1 step 4 found "not yet"):** for `.file` apps, a main window with no document yet stays unknown (`kinds` unset) up to `newKindWaitLimit` ticks, then counts as not a document; add `testDocumentAppWindowWithoutFileYetIsAskedAgain` (pattern: `testChromeWindowWithNoTitleYetIsAskedAgain`). Note: this would delay Safari's ⌘N placement by those ticks, so prefer it only if the live check demands it.
- [ ] **Step 4:** `swift test 2>&1 | command grep -E "Executed [0-9]+ tests, with [0-9]+ failures"` → `with 0 failures`, count up by 7 (8 with step 3b).
- [ ] **Step 5:** Commit: `git commit -am "New document windows open where their app puts them (Preview, iWork, Office, VLC…)"`

### Task 3: Record it, build, and check live

**Files:**
- Modify: `CLAUDE.md` (the "Windows Window Shepherd leaves alone" note)
- Modify: `docs/app-spots-live-check.md` (add the spec's three live-check lines)

- [ ] **Step 1:** CLAUDE.md: add to the "leaves alone" note, one sentence: new windows of document apps (an `NSDocumentClass` app whose window's `AXDocument` is a file, or VLC/IINA/Photoshop) are left where the app opened them; only placement, never restores (`Shepherd.documentApps`). Check budget: `python3 ~/CLAUDE/scripts/claudemd_budget.py --project . --quiet` exits 0.
- [ ] **Step 2:** `scripts/build.sh Debug` → `BUILD SUCCEEDED`.
- [ ] **Step 3 (Charles):** quit the running Window Shepherd, open the new Debug build, then: open a PDF in Preview → stays at Preview's size, log says "is a document"; ⌘N in Safari → goes to its usual spot; with a Preview window open, unplug and replug the Dell → it comes back.
- [ ] **Step 4:** Commit and push: `git commit -am "Document windows: CLAUDE.md note and live-check lines" && git push`
