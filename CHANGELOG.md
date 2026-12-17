# Changelog

All notable changes are listed here. Versions follow [Semantic Versioning](https://semver.org).

## [Unreleased]

The first release. Window Shepherd started as a Hammerspoon script I used every day. This version does everything that script did ([parity checklist](docs/parity-checklist.md)), plus what I learned from a few more weeks of using it daily as an app.

### Puts windows back when your screens change
- It remembers where every window was for each combination of screens, keyed by each display's hardware ID, so two identical monitors are still told apart.
- When the screens change, it puts windows back at 3, 10 and 20 seconds. Apps that are slow to answer (common right after a replug or on a Mac short of memory) are retried for up to a minute.
- A spot is saved only after it's been seen twice, so the moment macOS shoves everything aside mid-unplug is never saved as home. If you move a window while it's restoring, that window is left where you put it.
- Each move checks where the window actually landed. A window that didn't land is left alone, not sent again, and offered in a "Retry N windows that didn't move" row that lists them and stays until your next move or screen change.
- When a restore leaves windows behind, the ⧉ flashes red until you open the menu. The top row then offers "Put back N windows as they were at 7:36 AM", from a copy frozen when you unplugged, and lists those windows under it.
- Windows you opened while undocked go to the biggest screen at 90% when you plug back in. You can pick another screen or size, or turn it off, in Customize Shortcuts.
- Windows that are minimized, hidden or on another Space are kept for 30 days. Windows you close are forgotten.

### Remembers each app's usual spots
- Windows go back to their app's usual spots after the app relaunches or the Mac restarts, not only after a screen change.
- A new window goes to a free spot its app has used before on that screen setup. It's placed once, a couple of seconds after it opens, and never moved again after that.
- Spots are learned only from windows you move or resize with the mouse, and from Window Shepherd's own moves. A window that changes size or position without the mouse (an app resizing its own window, or another tool's keyboard shortcut) never becomes a spot.
- New document windows (Preview, TextEdit, Pages, Word, VLC, IINA, Photoshop and other document apps) stay where their app opens them, because the app sizes them to fit the document.

### Moves windows with the keyboard and the ⧉ menu
- The ⧉ menu: pick an action, then who it applies to (this window, every window of the front app, everything, or any other app). Shortcuts are shown beside each row, and a full shortcut list is one submenu away.
- Default shortcuts: ⌥⌘ arrows for halves, ⌥⌘F / G / H / C for full screen, 90%, 60% and center, ⌃⌘ arrows for corners. Add ⌃ to move every window of the app, and add ⇧ to send it to the next screen. ⌥⌘1–9 sends a window to a numbered screen, ⌃⌥⌘1–9 does the same for the app, and ⌃⌥⌘1–9⇧ for everything. ⌃⌥⌘M opens the menu under the mouse.
- Customize Shortcuts has one recorder per action and shows the shortcuts each one leads to as you type. Clashes with macOS or with Window Shepherd itself are blocked in red. If one of your open apps uses the same keys, the clash is shown in amber and it asks before applying. It also knows about 429 shortcuts from popular apps, Google Drive's search key and Rectangle's keys, and works on AZERTY and other keyboards whose number row types symbols.
- A shortcut macOS refuses to register is shown in red, so it doesn't fail without telling you.

### Leaves alone what it should
- Windows in native full screen are never moved; they live on their own Space. Finder's Get Info panels, Chrome's profile picker and undocked DevTools stay where their app opens them, and never count as an app's usual spot.
- While Rectangle runs, Window Shepherd steps aside on only the keys the two apps share, tells you once which ones, and takes them back when Rectangle quits.
- **Pause Window Shepherd** stops every shortcut, restore and move until you resume. Windows you opened or moved while it was paused stay where they are.
- **Leave <app> alone**, for the app in front, tells it to ignore that app completely. The same row turns into **Stop leaving <app> alone**.
- **Forget all remembered positions…** wipes everything it has learned, after asking first.
- Hold for other apps: an app that moves windows for a few seconds can post the distributed notification `com.windowshepherd.WindowShepherd.hold` with object "1" before and "0" after. While held, Window Shepherd doesn't restore windows, place new ones or learn spots. Your own shortcuts still work, a hold ends by itself after 60 seconds, and it never changes Pause.

### Stays fast
- Nothing talks to other apps on the main thread, and every question to an app times out after 0.5 seconds. Each app also has its own lane, so a hung app only delays itself.
- An app's enhanced user interface (which makes Chrome ignore new window positions) is switched off once per app while its windows move, and always switched back on.
- Only one copy runs at a time. A second launch says so in the log and quits.
- The Release build is universal: Apple Silicon and Intel.

### Also new in the app
- Accessibility onboarding that notices by itself once permission is granted, Launch at Login, About, and Check for Updates (Sparkle).
- The menu shows your current screens, whether Accessibility is on, and which apps are left alone. **Open Log…** opens the log at `~/Library/Logs/Window Shepherd/window-shepherd.log`, which names every window it moves and why any didn't move.
- The menu-bar icon is the shepherd's crook hooked around two windows, from the app icon.
