# Window Shepherd

Free, open-source Swift menu-bar Mac app: the standalone version of the Hammerspoon window mover in `~/CLAUDE/window-mover`. Public repo `cabaynes/window-shepherd`; website windowshepherd.com.

## About the user
Who Charles is and how to work with him: universal `user_profile.md` — the one source; don't restate it here.

## Project goals
- A free gift to Mac users who keep many windows from the same app across many apps and plug/unplug external monitors often — pitched as *different from* Rectangle, not better — and a portfolio piece for Charles (polish matters).
- v1 = **100% parity** with the Hammerspoon window mover (Charles), plus what a stranger needs: Accessibility onboarding, launch at login, About / Check for Updates / Quit.
- **Hard rule (inherited): nothing may hang or slow the Mac.**
- Published under Charles's own name (individual Apple Developer enrollment — pending). Buy Me a Coffee tip link on the website and at the bottom of Customize Shortcuts.

Design docs (private, out of repo) in `~/.claude/putdowns/window-shepherd/reference/`: the approved design `2026-10-19-window-shepherd-app-design.md`; background, APIs and hard-won lessons `window-mover-app-idea.md`; the Customize Shortcuts design and plan. Reference implementation: `~/CLAUDE/window-mover/hammerspoon/`.

**All work happens here.** The window-mover folder is frozen (2026-10-21) and retired (2026-10-23: parity passed, Hammerspoon no longer loads it), kept only for reference; don't open or change it.

## Repo layout
- `Sources/WindowShepherdCore/` — everything testable without a screen (shortcut model, clash rules, geometry, job runner, move engine `Engine/Shepherd*.swift`, auto-restore `Restore/`, menu model, clash scanner). `swift test` runs its tests. App spots (windows return to their app's usual spots after a relaunch, restart or screen change): `Restore/AppSpots.swift` (AppSpotBook, AppSpotStore → `layouts-app-spots.json` beside `layouts.json`, one-time seed), `Engine/Shepherd+AppSpots.swift` (recording rules, guessing period, new-window placement), `Engine/Shepherd+Kinds.swift` (main-window check off the main thread), `Engine/Landing.swift` (landing check). Live check list: `docs/app-spots-live-check.md`.
- `App/` — the menu-bar app (XcodeGen `project.yml`; `App/*.xcodeproj` is generated, never committed). `scripts/build.sh [Debug|Release]` builds (Release is universal, x86_64 + arm64, via a generic macOS destination); `scripts/run-dev.sh` builds and opens.
- `Sources/wsctl`, `Sources/TestWindows` — dev tools (`wsctl` is `.build/debug/wsctl`, not on PATH: give Charles the full path); `scripts/e2e.sh` presses real keys on test windows (run from Terminal, not Claude's shell). `wsctl front 10` (Terminal): the front app's windows in on-screen order vs. the focused one. `wsctl cg "<app>"`: every CoreGraphics window of an app (layer, on screen, alpha, frame); needs no permission, Claude's shell can run it. `wsctl ax [seconds]` waits, then prints the front app's windows' AX traits (standard, green button, resizable, frame, title); run it in the background while Charles fronts the window (a hook blocks commands naming Chrome). `TestWindows <n> --freeze-button` adds a "Freeze for 60 s" button.
- Debug launch flags: `open -n "<Debug app>" --args -WSOpenSettings YES -WSSnapshotSettings <png>` draws Customize Shortcuts to a 2× PNG Claude can Read; quit that copy afterwards. It shows real menu items, which can name the user's files, so crop before publishing.
- `vendor/Sparkle` — fetched by `scripts/fetch-sparkle.sh` (pinned version + SHA-256), gitignored.
- `docs/superpowers/specs/` and `docs/superpowers/plans/` — designs and plans; `docs/parity-checklist.md` — the 37 lines checked live before v1 merged.
- `site/` — windowshepherd.com itself: one static page (`index.html`, `styles.css`), the playable replug demo (`demo-model.js` tested by `node --test site/tests/*.test.mjs`; `demo.js` draws it), self-hosted Bungee Shade. `node site/tests/check-page.cjs` checks the page in Chromium (layout at 1440 and 360 px, no outside requests but the Analytics loader, which the checks stub so they never count as visits; no unverified claims, the demo, robots.txt / sitemap.xml / structured data); `python3 -I scripts/site-icons.py` + `node site/tests/render-og.cjs` rebuild the icons and link-preview card. `.github/workflows/pages.yml` publishes `site/` on push to main; the Sparkle feed lives at `site/appcast.xml`. Design: `docs/superpowers/specs/2026-11-24-website-design.md`.
- `docs/website/content.md` — source of truth for windowshepherd.com: the pitch (Charles's three points), page outline, copy, fact-checked claims, Rectangle/competitor facts, FAQ, never-claim list.

## Conventions
- Shortcuts are always written in keyboard order ⌃ ⌥ ⌘ key ⇧ (e.g. ⌥⌘F, ⌃⌥⌘2⇧).
- Nothing the user reads is drawn faint/disabled grey.
- This repo is **public**: no secrets (signing certificates, notarization credentials, Sparkle private key), no private notes. Putdowns and OPEN-THREADS.md live out of repo at `~/.claude/putdowns/window-shepherd/`.

## External references
- Hammerspoon reference: `~/CLAUDE/window-mover` (repo cabaynes/window-mover, private)
- Domain: windowshepherd.com (Squarespace DNS)
- Google Search Console: Domain property, verified by a `google-site-verification` TXT record in Squarespace DNS — removing it unverifies the site
- Google Analytics: property "Window Shepherd", G-BNHH7JQSHD, in its own account (not an SBG brand's); set in `site/index.html`. Gotchas: memory `reference_site_search_analytics.md`

## Notes
- Claude's shell on this Mac can't drive real windows: AX *reads* work (`wsctl ax`), but synthetic keystrokes are dropped and screenshots fail (even via Hammerspoon). Live checks need the app's own Accessibility grant and `scripts/e2e.sh` run from Terminal.
- Dev builds are signed with the identity in `Config/Local.xcconfig` (gitignored) so the Accessibility grant survives rebuilds; Debug carries `disable-library-validation` for the embedded Sparkle (Release won't).
- Rectangle: no code copied; only its two default key tables, as data (credited in `Scan/BackgroundShortcuts.swift`). While it runs, Window Shepherd turns off just the keys Rectangle holds; Carbon gives a key to whoever registers first, so that happens at Rectangle's willLaunch.
- Never run `NSMenu.popUp` or `NSAlert.runModal` inside a `DispatchQueue.main` block: they block until closed, and no other main-queue work runs meanwhile (⌃⌥⌘M row clicks waited for the menu to close). Use `RunLoop.main.perform`.
- Menu-bar apps (Rectangle) aren't `.regular` activation policy: check `NSWorkspace.runningApplications` without that filter.
- Moves switch off an app's `AXEnhancedUserInterface` for the move (Rectangle's workaround): with it on, Chrome kept new sizes but dropped new positions. Never re-send a position. Bulk moves and restores switch it once per app (`appStep`), and a `JobContext.onEnd` hook switches it back on however the job ends: anything that can cut a job short must still run `ctx.end()`.
- Windows Window Shepherd leaves alone: native full screen (`AXFullScreen`, its own Space; skipped in `appStep`, a key pressed on one says so), and in Finder only, windows with no green full-screen button (Get Info panels: Finder calls them standard windows). Photoshop documents also lack the button, so that rule is Finder-only. In Chrome only, windows whose title lacks "Google Chrome" (the profile picker "Who's using Chrome?", undocked DevTools): the picker is otherwise identical to a browser window (`mainWindowTitleMarks`; an empty title is asked again).
- New document windows (Preview, Pages, Word: an `NSDocumentClass` app whose window's `AXDocument` is a `file://`; or VLC/IINA/Photoshop, `Shepherd.documentApps`; never Xcode or Safari, `notDocumentApps`) stay where their app opened them: the app sizes them to the document. No file at the first look → looked at once more before placing. One with no entry for the setup (opened while undocked) stays put at replug; a remembered one is still restored, and shortcuts still move them.
- Swapping in a new dev build: quit by bundle id (`osascript -e 'tell application id "com.windowshepherd.WindowShepherd" to quit'`), wait for the process to exit, then `open` the app; LSOpen error -600 means the old copy was still quitting — retry.
- One copy at a time: a second launch (a stale build somewhere, Spotlight picking the wrong one) waits ~3 s for a terminating copy, then logs "another copy is already running" and quits without posting the off notice (`AppDelegate`).
- macOS 26 credits a menu bar icon to the app that launched the program: launched from Claude in VS Code, Window Shepherd's ⧉ hid until "Visual Studio Code" was allowed in System Settings → Menu Bar.
- Finder tabs are separate CoreGraphics windows stacked at one spot; only the front tab is on screen. A tab switch looks like a hidden window "appearing" — never treat it as a window coming back (`LayoutBook.dropTabSwitches`).
- Diagnose restores from `~/Library/Logs/Window Shepherd/window-shepherd.log`: each pass logs "restore plan: …" and, per app that didn't fully move, "<App>: N to move, M in its window list, K moved…". Frozen copies live in `layouts-frozen.json` beside `layouts.json`.
- Claude's shell *can* read the CoreGraphics window list (every app's window ids and frames, no titles): a few-line `swift` script calling `CGWindowListCopyWindowInfo`. Window ids rise in creation order, so comparing them with `layouts.json` entries tells which windows existed at a given restore — on 2026-11-03 that showed Safari, not the undocked rule, had shaped a window (blaming the log line nearest the time was wrong).
- App spots learn only from the user's and Window Shepherd's placements (never an app's own), and not for 60 s after an app launch, screen change or wake (the guessing period) unless the mouse was used. New windows are placed once, at their second sighting, never later; native tabs (Finder ⌘T) are not new windows.
- A move that didn't land is logged "didn't land", left behind and offered in Retry, never re-sent. Log lines name each window moved ("→ its spot on …", "opened while undocked", "new window" / "opened at launch"); new-window lines end ", was W×H", the size it opened at, so a small pop-up sent to a big spot shows plainly.
- The menu's Pause toggle persists in defaults key `pausedByUser`; the engine's `paused` is that OR missing Accessibility (the menu shows only the user's choice). Pause cancels scheduled restores and unregisters hotkeys, but a job already running finishes. Windows open at Resume are never placed as new (nothing watched them while paused).
- Leave-alone apps (bundle IDs in defaults key `leaveAloneApps`): the menu's "Leave <app> alone" / "Stop leaving <app> alone" row (front app, next to Pause) or `wsctl leavealone list|add|remove <bundle id>` edits it; the app loads it before `start()` and re-reads it every tick. `Shepherd.engineWindows()` is the single filter for moves, restores and spots; `restore()` also drops leave-alone pids from plans for windows remembered before they joined. The menu lists them as "left alone" (no action) plus a "Left alone: …" footer; a key pressed on one says so. Taken off the list, an app's open windows stay put (not placed as new).
