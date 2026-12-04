import AppKit
import Carbon.HIToolbox
import SwiftUI
import WindowShepherdCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var shepherd: Shepherd!
    private(set) var binder: HotkeyBinder!
    private var statusMenu: StatusMenuController!
    private var timer: Timer?
    private var settings: SettingsWindowController?
    private let permission = PermissionWatcher()
    private var onboardingWindow: NSWindow?
    private var onboarding: OnboardingModel?
    private var updater: Updater!

    /// Posted with object "1" / "0" when Window Shepherd starts or stops
    /// moving windows, so the Hammerspoon window mover can step aside only
    /// while this app actually works (it has the Accessibility permission).
    static let activeNotification = Notification.Name("com.windowshepherd.WindowShepherd.active")
    static let queryNotification = Notification.Name("com.windowshepherd.WindowShepherd.query")
    /// Another app asks Window Shepherd to hold still while it moves windows: object "1"
    /// starts (or renews) a hold, "0" ends it; a hold ends by itself after 60 s. Not a
    /// pause: the hotkeys, the Pause item and the "active" notice stay as they are.
    static let holdNotification = Notification.Name("com.windowshepherd.WindowShepherd.hold")

    private var isDuplicate = false
    /// Set once the app has really launched: a copy still waiting out the
    /// duplicate check must not post the "off" notice on the way out.
    private var launched = false
    /// A previous copy was still around at launch: its "off" notice may land after ours.
    private var racedWithDuplicate = false
    /// The user's Pause toggle, kept across launches. The engine's `paused` is
    /// this OR missing Accessibility; the menu shows only the user's choice.
    private var userPaused = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // One copy at a time: two would fight over the same keys and the same windows
        // (seen 2026-11-24: a stale build in build/dmg opened alongside the real one).
        // A copy that's mid-termination still counts as running for a moment, so
        // quitting + relaunching quickly could leave zero copies: wait it out first.
        checkForDuplicate(triesLeft: 6)
    }

    private func checkForDuplicate(triesLeft: Int) {
        let me = ProcessInfo.processInfo.processIdentifier
        let other = Bundle.main.bundleIdentifier.flatMap {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0)
                .first { $0.processIdentifier != me && !$0.isTerminated }
        }
        guard let other else { launchApp(); return }
        racedWithDuplicate = true
        guard triesLeft > 0 else {
            Log.info("another copy is already running (\(other.bundleURL?.path ?? "pid \(other.processIdentifier)")); this one quits")
            isDuplicate = true
            Log.flush()   // the line is written in the background; quitting would drop it
            NSApp.terminate(nil)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated { self?.checkForDuplicate(triesLeft: triesLeft - 1) }
        }
    }

    private func launchApp() {
        launched = true
        userPaused = UserDefaults.standard.bool(forKey: "pausedByUser")
        Log.info("Window Shepherd \(Bundle.main.shortVersion) started")
        updater = Updater()
        shepherd = Shepherd(system: LiveWindowSystem(), store: LayoutStore())
        shepherd.leaveAlone = LeaveAlone.current()   // before the engine first looks at any window
        statusMenu = StatusMenuController(hooks: MenuHooks(
            shepherd: shepherd,
            binder: { [weak self] in self?.binder },
            launchAtLogin: { LaunchAtLogin.isEnabled },
            needsAccess: { [weak self] in !(self?.permission.isTrusted ?? true) },
            paused: { [weak self] in self?.userPaused ?? false },
            leftAloneApps: { LeaveAlone.current().map(Self.appName(bundleID:)).sorted { $0.localizedStandardCompare($1) == .orderedAscending } },
            perform: { [weak self] in self?.perform($0) }))
        binder = HotkeyBinder(shepherd: shepherd, store: ShortcutStore()) { [weak self] in
            // Not DispatchQueue.main: popUp blocks until the menu closes, and inside a
            // main-queue block no other main-queue work (row clicks, finished moves) runs.
            RunLoop.main.perform { MainActor.assumeIsolated { self?.statusMenu.popUpAtMouse() } }
        }
        shepherd.onAlert = { HUD.show($0) }
        shepherd.onNeedsAccess = { [weak self] in self?.showOnboarding() }   // its Grant button is one click away
        shepherd.onBusyChanged = { [weak self] in self?.statusMenu.setBusy($0) }
        shepherd.onFlashChanged = { [weak self] in self?.statusMenu.setFlashing($0) }
        shepherd.undocked = UndockedStore().load()
        NotificationCenter.default.addObserver(forName: UndockedStore.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shepherd.undocked = UndockedStore().load() }
        }
        binder.onRectangleSharedChanged = { [weak self] in self?.rectangleNotice($0) }

        permission.onChange = { [weak self] trusted in self?.permissionChanged(trusted) }
        if permission.isTrusted {
            activate()
        } else {
            shepherd.paused = true
            shepherd.needsAccess = true
            Log.info("waiting for the Accessibility permission")
            showOnboarding()
        }

        // The one cheap poll (fast window list, running apps): screen setup
        // changes, the Rectangle backstop, and number keys for new screens.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shepherd.screensChanged() }
        }
        // After a wake, macOS rearranges windows by itself for a while: don't learn those as app spots.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shepherd.didWake() }
        }
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
                        object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                KeyCodes.reload()
                guard let self else { return }
                // Re-read the saved shortcuts: a key the old layout lacked may exist now.
                self.binder.reload()
            }
        }
        dnc.addObserver(forName: Self.queryNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.announce() }
        }
        dnc.addObserver(forName: Self.holdNotification, object: nil, queue: .main) { [weak self] note in
            let on = (note.object as? String) == "1"
            MainActor.assumeIsolated { self?.shepherd.hold(on) }
        }
        #if DEBUG
        // Development: `open "Window Shepherd.app" --args -WSOpenSettings YES` opens Customize Shortcuts.
        if UserDefaults.standard.bool(forKey: "WSOpenSettings") { perform(.customize) }
        #endif
        if racedWithDuplicate {
            // The copy we waited out may post its "off" notice after our "on": say it again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                MainActor.assumeIsolated { self?.announce() }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard launched, !isDuplicate else { return }   // quitting before launch, or the running copy is still on
        DistributedNotificationCenter.default().postNotificationName(Self.activeNotification, object: "0",
                                                                     userInfo: nil, deliverImmediately: true)
    }

    /// Start moving windows: the engine, hotkeys, and tell Hammerspoon.
    private func activate() {
        shepherd.needsAccess = false
        shepherd.paused = userPaused   // a user pause survives a permission round-trip
        shepherd.start()
        binder.active = !userPaused
        announce()
        #if !DEBUG
        // On by default: the first time the app runs with the permission and no
        // onboarding window is asking, switch Launch at Login on (once).
        if !LaunchAtLogin.decided && onboardingWindow == nil { LaunchAtLogin.set(true) }
        #endif
    }

    private func announce() {
        let active = permission.isTrusted && binder.active
        DistributedNotificationCenter.default().postNotificationName(Self.activeNotification, object: active ? "1" : "0",
                                                                     userInfo: nil, deliverImmediately: true)
    }

    private func permissionChanged(_ trusted: Bool) {
        Log.info(trusted ? "Accessibility permission granted" : "Accessibility permission removed")
        if trusted {
            activate()
            onboarding?.granted = true
            NSApp.activate()
            onboardingWindow?.makeKeyAndOrderFront(nil)
        } else {
            shepherd.paused = true
            shepherd.needsAccess = true
            binder.active = false
            announce()
        }
    }

    // MARK: Onboarding

    private func showOnboarding() {
        NSApp.activate()
        if let w = onboardingWindow {
            w.makeKeyAndOrderFront(nil)
            return
        }
        let model = OnboardingModel()
        model.granted = permission.isTrusted
        model.almostKey = binder?.config.actions[.almost]?.formatted
        model.onDone = { [weak self] in self?.finishOnboarding() }
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Welcome to Window Shepherd"
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: OnboardingView(model: model))
        w.setContentSize(w.contentView!.fittingSize)
        w.center()
        w.makeKeyAndOrderFront(nil)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // Closing "You're all set" counts like Done: apply what the checkbox shows.
                if let model = self?.onboarding, model.granted { self?.applyLoginChoice(model) }
                self?.permission.pollWhileVisible(false)
                self?.onboardingWindow = nil
                self?.onboarding = nil
            }
        }
        onboardingWindow = w
        onboarding = model
        permission.pollWhileVisible(true)
    }

    private func finishOnboarding() {
        onboardingWindow?.close()   // the close handler applies the login choice
    }

    private func applyLoginChoice(_ model: OnboardingModel) {
        if model.launchAtLogin != LaunchAtLogin.isEnabled { LaunchAtLogin.set(model.launchAtLogin) }
        LaunchAtLogin.decided = true
    }

    // MARK: Menu actions

    /// Says once which shortcuts Rectangle gets while it runs; again only if that set changes.
    private func rectangleNotice(_ shared: [Combo]) {
        guard !shared.isEmpty else { return }
        let ids = shared.map(\.id).sorted().joined(separator: " ")
        guard UserDefaults.standard.string(forKey: "rectangleNoticed") != ids else { return }
        UserDefaults.standard.set(ids, forKey: "rectangleNoticed")
        let keys = shared.map(\.formatted).joined(separator: " ")
        let n = shared.count == 1 ? "1 of the same shortcuts" : "\(shared.count) of the same shortcuts"
        // Not DispatchQueue.main: runModal would hold up every other main-queue job.
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated {
                let alert = NSAlert()
                alert.messageText = "Rectangle is running and uses \(n): \(keys)"
                alert.informativeText = "Rectangle will have priority for those shortcuts while it is running; everything else "
                    + "on Window Shepherd works. To use Window "
                    + "Shepherd's, quit Rectangle and turn off \u{201C}Launch on login\u{201D} in its settings, or uninstall it."
                alert.addButton(withTitle: "OK")
                alert.addButton(withTitle: "Show shortcuts")
                NSApp.activate()
                if alert.runModal() == .alertSecondButtonReturn { self?.perform(.customize) }
            }
        }
    }

    private func perform(_ action: MenuAction) {
        switch action {
        case .apply, .moveTo:
            switch MenuModel.resolve(action, screens: shepherd.system.screens()) {
            case let .run(sel, placer, label)?: shepherd.apply(sel, placer: placer, label: label)
            case let .refused(msg)?: HUD.show(msg)
            case nil: break
            }
        case .retry(let at): shepherd.runRetry(offerAt: at)
        case .revert: shepherd.revert()
        case .customize:
            if settings == nil { settings = SettingsWindowController(target: binder) }
            settings?.show()
        case .launchAtLogin: LaunchAtLogin.toggle()
        case .about: AboutPanel.show()
        case .checkForUpdates: updater.checkForUpdates()
        case .openLog:
            Log.flush()   // queued lines land before Finder shows the file
            NSWorkspace.shared.activateFileViewerSelecting([Log.fileURL])
        case .pause: setPaused(!userPaused)
        case .forgetAll: confirmForgetAll()
        case let .leaveAlone(bundleID, on):
            shepherd.leaveAlone = LeaveAlone.set(bundleID, on)   // in force now, not at the next tick
            let name = Self.appName(bundleID: bundleID)
            HUD.show(on ? "Window Shepherd will leave \(name) alone" : "Window Shepherd will move \(name) windows again")
        case .grantAccess: showOnboarding()
        case .quit: NSApp.terminate(nil)
        case .noop: break
        }
    }

    /// The Pause toggle: hotkeys off, no restores, moves refused; the "active"
    /// notice drops to "0" so the Hammerspoon mover steps back too. Without the
    /// permission it changes nothing (the engine is paused either way).
    private func setPaused(_ on: Bool) {
        userPaused = on
        UserDefaults.standard.set(on, forKey: "pausedByUser")
        shepherd.paused = on || !permission.isTrusted
        binder.active = permission.isTrusted && !on
        announce()
    }

    /// "Forget all remembered positions" is destructive: ask first.
    private func confirmForgetAll() {
        // Not DispatchQueue.main: runModal would hold up every other main-queue job.
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated {
                let alert = NSAlert()
                alert.messageText = "Forget all remembered window positions?"
                alert.informativeText = "Window Shepherd will stop putting windows back where they were and forget the "
                    + "spots it learned for each app. It starts learning again as you use your Mac."
                alert.addButton(withTitle: "Forget")
                alert.addButton(withTitle: "Cancel")
                NSApp.activate()
                if alert.runModal() == .alertFirstButtonReturn { self?.shepherd.forgetAll() }
            }
        }
    }

    private func tick() {
        permission.check()
        shepherd.leaveAlone = LeaveAlone.current()   // `defaults write` picks up within a tick
        shepherd.tick()
        binder.syncRectangle()
        binder.syncNumberKeys()
    }
}

extension AppDelegate {
    /// An app's name for a bundle ID: running, else installed, else the ID itself.
    static func appName(bundleID: String) -> String {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first, let n = app.localizedName {
            return n
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }
}

extension Bundle {
    var shortVersion: String { infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }
}
