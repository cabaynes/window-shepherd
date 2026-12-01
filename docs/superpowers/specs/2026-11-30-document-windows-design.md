# Document windows open where their app puts them: design

Short design (small change), 2026-11-30.

## Why

App spots send every new window to its app's most recently used spot. For Preview that went wrong:
one Preview window was maximized on 2026-11-24 at 10:40, and every new Preview window since (14 in
the log, through 2026-11-30) went to full screen on the Dell. Preview sizes each window to its
document (a tall PDF page opened at 1095×1618, a wide image at 2972×878), so the app's own choice is
usually the right one, and "where the last one was" isn't. Charles: "it's not always what I want."

## Goal

When a document app (Preview, TextEdit, QuickTime, Pages, Numbers, Keynote, Word, Excel, VLC, IINA,
Photoshop and the like) opens a new window, it stays exactly where and how the app put it.

## Non-goals

- Anything after a window's first appearance changes (Charles: "only … new windows"). These windows
  are still remembered, still put back after an unplug and replug, and still moved by shortcuts.
- No setting, switch or per-app list in the UI (option B was set aside; revisit only if a wrong
  guess shows up in daily use).
- Browsers, editors and Finder keep today's new-window placement (Safari and Chrome ⌘N, VS Code
  windows going to Full screen).

## Decided after the review (Charles, 2026-11-30)

- **A document opened while undocked stays where it is at replug.** It has no entry for the
  docked setup, so it would otherwise go to its app's spot (Preview's was full screen) or the
  undocked default. A document window remembered in the docked setup is still put back.
- **Xcode keeps placement.** It's built on the document framework but is an editor, like VS Code
  (`Shepherd.notDocumentApps`).

## Changed by the code review (2026-12-01)

- **Safari is never a document app** (`notDocumentApps`, with Xcode): a Safari window showing a
  local file is still a browser window and keeps its placement.
- **A second look before placing.** A document app's main window with no file at the first look
  is looked at once more (one tick, 2 s) before it's placed, in case the app attached the file
  late. An untitled document is placed 2 s later than before.
- **Too busy to answer:** a document app's window whose kind couldn't be read is left alone.
- **An unreadable Info.plist** is retried at most three times, then counts as "no".

## Anti-goals

- Safari or VS Code new windows stop being placed (both carry one of the two signs below).
- Anything that slows the Mac: no new Accessibility calls on the main thread, no extra calls for
  windows already known.

## Approaches

- **A. Automatic, no setting (chosen by Charles).** Recognise document windows from two signs plus a
  short built-in list; log each decision.
- B. A plus a per-app "Place new windows" switch in Customize Shortcuts: lets anyone fix a wrong
  guess, but more to build and explain for a v1 that may never need it.
- C. One on/off switch for all new-window placement: simple, but also turns off the Safari/Chrome
  placement Charles asked for on 2026-11-03.

## The rule

A new main window is a **document window**, and is left where its app put it, when either:

1. its app is built on Apple's document framework (any `CFBundleDocumentTypes` entry in its
   Info.plist has `NSDocumentClass`) **and** the window's `AXDocument` is a `file://` URL; or
2. its app is on a built-in list of document apps the signs miss: VLC (`org.videolan.vlc`), IINA
   (`com.colliderli.iina`), Photoshop (`com.adobe.Photoshop`). For these, every new main window
   counts.

Checked on Charles's Mac 2026-11-30: sign 1 holds for Preview, TextEdit, QuickTime, Pages, Numbers,
Keynote, Word, Excel and also Safari; it fails for VLC, Photoshop, Chrome, VS Code, Finder, Notes,
Messages. `AXDocument`: Safari's 4 browser windows had none, Chrome's carried `https://` addresses,
VS Code had `file://` on 7 of 15 windows. So both signs together leave Safari and VS Code out.
**Not yet confirmed live:** that Preview's windows report `AXDocument`, and that they report it by
the time the window is first checked.

Log line, once per window: `Preview window 14380 is a document: left where Preview put it`.

## How (for the builder)

- `Shepherd+Kinds.swift` `requestKinds` already reads each new window's traits off the main thread,
  once, with the 0.5 s timeout. Read `AXDocument` in the same pass (only for apps that pass sign 1)
  and remember which window ids are documents, forgotten with the kinds in `forgetKinds`.
- Sign 1 is read once per bundle from the app's Info.plist and cached.
- `Shepherd+AppSpots.swift` `placeNewWindows`: in the `case true?` branch, a document window gets
  the log line and `leaveFirstSeen`, like a dialog.
- Unit tests with the fake system: a Preview window with a `file://` document is left alone; a
  Safari window with no document and a VS Code window with a `file://` document are placed; a VLC
  window is left alone; a document window is still put back by a restore after a replug.

## Calls made by Claude (check these)

- **Untitled documents are placed as today.** A new blank TextEdit or Pages document has no file,
  so it has no shape of its own to respect and goes to the app's usual spot.
- **Listed apps (VLC, IINA, Photoshop) skip sign 2**, because they're on the list precisely because
  the signs don't work for them.
- **Spots are still learned from these apps' windows** when you move them; that does no harm, and a
  later "turn placement back on for this app" would have them ready.

## Live check (Charles)

1. Open a PDF in Preview: it opens at Preview's own size and place, and the log says "is a
   document". 2. ⌘N in Safari: still goes to its usual spot. 3. Unplug and replug with a Preview
   window open: it comes back where it was.
