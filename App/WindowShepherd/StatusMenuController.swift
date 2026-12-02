import AppKit
import WindowShepherdCore

/// What the menu needs from the rest of the app.
@MainActor
struct MenuHooks {
    var shepherd: Shepherd
    var binder: () -> HotkeyBinder?
    var launchAtLogin: () -> Bool
    var needsAccess: () -> Bool
    /// The user's Pause toggle (the engine also pauses itself without Accessibility).
    var paused: () -> Bool
    /// The leave-alone list, as app names A–Z.
    var leftAloneApps: () -> [String]
    var perform: (MenuAction) -> Void
}

/// The ⧉ menu-bar item. The menu is rebuilt each time it opens, from the
/// fast window list only (instant). Shortcuts are drawn as right-aligned
/// text in ⌃ ⌥ ⌘ key ⇧ order (NSMenu's own key equivalents would put ⇧
/// before ⌘). Reference rows are enabled items so they draw full-strength.
@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let hooks: MenuHooks
    private var busyShown: Bool?
    private var busy = false
    /// Windows were left behind: blink red until the menu opens.
    private var flashTimer: Timer?
    private var flashRed = false
    private var flashing = false
    /// Just built by popUpAtMouse to measure it: the delegate needn't build it again.
    private var builtForPopUp = false

    init(hooks: MenuHooks) {
        self.hooks = hooks
        super.init()
        item.autosaveName = "WindowShepherd"
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        setBusy(false)
        updateTooltip()
        // Reduce motion switched while flashing: switch between blinking and steady red now.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.flashing else { return }
                self.setFlashing(true)
            }
        }
    }

    func setBusy(_ busy: Bool) {
        self.busy = busy
        drawIcon()
    }

    /// Flashing: red and plain alternate every half second (steady red with
    /// Reduce motion on). While busy, the steady busy red wins.
    func setFlashing(_ on: Bool) {
        flashing = on
        flashTimer?.invalidate()
        flashTimer = nil
        flashRed = on
        if on && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            flashTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.flashRed.toggle()
                    self.drawIcon()
                }
            }
        }
        drawIcon()
    }

    private func drawIcon() {
        let red = busy || flashRed
        guard red != busyShown, let button = item.button else { return }
        busyShown = red
        button.title = ""
        button.imagePosition = .imageOnly
        button.image = MenuBarGlyph.image(busy: red)
    }

    func updateTooltip() {
        let key = hooks.binder()?.config.menu.formatted ?? "⌃⌥⌘M"
        item.button?.toolTip = "Move windows between screens (or press \(key) anywhere)"
    }

    /// Opens at the mouse, but moved up (or left) as far as it takes to show
    /// the whole menu: near the bottom of a screen NSMenu would make it scroll.
    func popUpAtMouse() {
        let mouse = NSEvent.mouseLocation
        menuNeedsUpdate(menu)   // build it now, so it can be measured
        builtForPopUp = true
        var at = mouse          // the menu's top-left corner
        if let vf = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })?.visibleFrame {
            let size = menu.size
            if at.y - size.height < vf.minY { at.y = min(vf.maxY, vf.minY + size.height) }
            if at.x + size.width > vf.maxX { at.x = max(vf.minX, vf.maxX - size.width) }
        }
        menu.popUp(positioning: nil, at: at, in: nil)
        builtForPopUp = false   // popUp returns once the menu has closed
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        if builtForPopUp { builtForPopUp = false; return }
        let s = hooks.shepherd
        let binder = hooks.binder()
        let cfg = binder?.config ?? .defaults
        var inputs = MenuInputs(ctx: s.menuContext(), screens: s.system.screens(), bindings: binder?.bindings ?? derive(cfg),
                                config: cfg, retry: s.retryRows(), launchAtLogin: hooks.launchAtLogin(),
                                needsAccess: hooks.needsAccess(), retryAt: s.retryOffer?.at)
        inputs.paused = hooks.paused()
        inputs.leftAloneApps = hooks.leftAloneApps()
        inputs.rectangleShared = binder?.rectangleShared.count ?? 0
        inputs.revert = s.revertInfo()
        render(MenuModel.build(inputs), into: menu)
        updateTooltip()
    }

    // MARK: Clicking a row that has a submenu

    // NSMenu ignores a click on a row with a submenu. While the menu is open, a
    // listen-only mouse tap notices one and runs that row's "This window"
    // choice; hovering still opens the submenu as before.
    private var clickTap: CFMachPort?
    private var clickSource: CFRunLoopSource?
    private var mainMenuWindow: NSWindow?

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        hooks.shepherd.menuOpened { [weak self] in self?.refreshThisWindowRows() }
        guard clickTap == nil else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: CGEventMask(1 << CGEventType.leftMouseUp.rawValue),
                                          callback: { _, type, event, info in
            if type == .leftMouseUp, let info {
                let me = Unmanaged<StatusMenuController>.fromOpaque(info).takeUnretainedValue()
                DispatchQueue.main.async { MainActor.assumeIsolated { me.mouseUp() } }
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: me) else { return }   // no tap: the submenu's "This window" row still works
        clickTap = tap
        clickSource = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), clickSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    /// The front window's title came back after the menu was built: retitle the open
    /// menu's "This window" rows in place (rebuilding would close an open submenu).
    private func refreshThisWindowRows() {
        guard let title = MenuModel.thisWindowTitle(hooks.shepherd.menuContext()) else { return }
        for row in menu.items {
            guard let mi = row.submenu?.items.first(where: { $0.identifier == Self.thisWindowID }) else { continue }
            if let old = mi.attributedTitle, let tab = old.string.firstIndex(of: "\t") {
                let s = NSMutableAttributedString(attributedString: old)
                s.replaceCharacters(in: NSRange(old.string.startIndex..<tab, in: old.string), with: title)
                mi.attributedTitle = s
            } else {
                mi.title = title
            }
        }
    }

    private static let thisWindowID = NSUserInterfaceItemIdentifier("thisWindow")

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu, let tap = clickTap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let clickSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), clickSource, .commonModes) }
        CFMachPortInvalidate(tap)
        clickTap = nil
        clickSource = nil
        mainMenuWindow = nil
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        if menu === self.menu, item != nil { mainMenuWindow = menuWindow(at: NSEvent.mouseLocation) ?? mainMenuWindow }
    }

    private func mouseUp() {
        guard clickTap != nil,   // the menu already closed: its highlight is stale
              let row = menu.highlightedItem, let sub = row.submenu, let box = row.representedObject as? ActionBox,
              sub.highlightedItem == nil else { return }   // on a submenu row: that row's own click runs it
        // Over the submenu (a separator, its edge)? Only a click on the main menu counts.
        if let here = menuWindow(at: NSEvent.mouseLocation), let main = mainMenuWindow, here !== main { return }
        menu.cancelTracking()
        DispatchQueue.main.async { [hooks] in hooks.perform(box.action) }
    }

    private func menuWindow(at p: NSPoint) -> NSWindow? {
        NSApp.windows.filter { $0.isVisible && $0.frame.contains(p) && $0.level >= .popUpMenu }.max { $0.level < $1.level }
    }

    // MARK: Rendering

    private final class ActionBox: NSObject {
        let action: MenuAction
        init(_ a: MenuAction) { action = a }
    }

    private func render(_ nodes: [MenuNode], into menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let font = NSFont.menuFont(ofSize: 0)
        // Right tab stop for the keys, past the widest title in this menu.
        let widest = nodes.map { node -> CGFloat in
            switch node {
            case let .item(t, k, _, indent):   // an indented row with keys is indented inside its text
                return (t as NSString).size(withAttributes: [.font: font]).width + (k == nil ? 0 : Self.indentStep * CGFloat(indent))
            case let .submenu(t, _, _): return (t as NSString).size(withAttributes: [.font: font]).width
            default: return 0
            }
        }.max() ?? 0
        let keysWidth = nodes.map { node -> CGFloat in
            switch node {
            case let .item(_, k?, _, _), let .submenu(_, k?, _): return (k as NSString).size(withAttributes: [.font: font]).width
            default: return 0
            }
        }.max() ?? 0
        let tabAt = widest + 40 + keysWidth
        // Left tab stop for reference rows (keys first, then what they do).
        let refKeysWidth = nodes.map { node -> CGFloat in
            if case let .reference(k, _) = node { return (k as NSString).size(withAttributes: [.font: font]).width }
            return 0
        }.max() ?? 0

        var lastWasSeparator = true
        for node in nodes {
            switch node {
            case .separator:
                if !lastWasSeparator { menu.addItem(.separator()) }
                lastWasSeparator = true
                continue
            case let .item(title, keys, action, indent):
                let mi = NSMenuItem(title: title, action: #selector(clicked(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = ActionBox(action)
                if title.hasPrefix("This window (") { mi.identifier = Self.thisWindowID }
                if let keys {
                    // Indented inside the text, not with indentationLevel: that shifts the whole row,
                    // tab stops included, so its keys would sit right of everyone else's.
                    mi.attributedTitle = withKeys(title, keys, tabAt: tabAt, font: font, indent: indent)
                } else {
                    mi.indentationLevel = indent
                }
                menu.addItem(mi)
            case let .submenu(title, keys, children):
                let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                if let keys { mi.attributedTitle = withKeys(title, keys, tabAt: tabAt, font: font) }
                // Clicking the row itself does its "This window" choice (see ClickThrough).
                if case let .item(first, _, action, _)? = children.first, first.hasPrefix("This window") {
                    mi.representedObject = ActionBox(action)
                }
                let sub = NSMenu(title: title)
                render(children, into: sub)
                mi.submenu = sub
                menu.addItem(mi)
            case let .toggle(title, on, action):
                let mi = NSMenuItem(title: title, action: #selector(clicked(_:)), keyEquivalent: "")
                mi.target = self
                mi.state = on ? .on : .off
                mi.representedObject = ActionBox(action)
                menu.addItem(mi)
            case let .header(title):
                let mi = NSMenuItem(title: title, action: #selector(noop(_:)), keyEquivalent: "")
                mi.target = self
                mi.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.boldSystemFont(ofSize: 13)])
                menu.addItem(mi)
            case let .note(title):
                let mi = NSMenuItem(title: title, action: #selector(noop(_:)), keyEquivalent: "")
                mi.target = self
                menu.addItem(mi)
            case let .reference(keys, what):
                let mi = NSMenuItem(title: keys + "  " + what, action: #selector(noop(_:)), keyEquivalent: "")
                mi.target = self
                let para = NSMutableParagraphStyle()
                para.tabStops = [NSTextTab(textAlignment: .left, location: refKeysWidth + 24)]
                mi.attributedTitle = NSAttributedString(string: keys + "\t" + what,
                                                        attributes: [.font: font, .paragraphStyle: para])
                menu.addItem(mi)
            }
            lastWasSeparator = false
        }
        if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
        if menu === self.menu, let quit = menu.items.last, quit.title == "Quit Window Shepherd" {
            quit.keyEquivalent = "q"
            quit.keyEquivalentModifierMask = .command
        }
    }

    /// How far one level of indentation moves a row's text.
    static let indentStep: CGFloat = 16

    private func withKeys(_ title: String, _ keys: String, tabAt: CGFloat, font: NSFont, indent: Int = 0) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.firstLineHeadIndent = Self.indentStep * CGFloat(indent)
        para.tabStops = [NSTextTab(textAlignment: .right, location: tabAt)]
        let s = NSMutableAttributedString(string: title + "\t" + keys, attributes: [.font: font, .paragraphStyle: para])
        return s
    }

    @objc private func clicked(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? ActionBox else { return }
        hooks.perform(box.action)
    }

    @objc private func noop(_ sender: NSMenuItem) {}
}
