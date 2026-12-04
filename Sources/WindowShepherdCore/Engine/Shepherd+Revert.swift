import Foundation

/// What the Revert row offers: the combination, when its frozen copy was
/// taken, and how many windows on screen aren't where they were then.
public struct RevertInfo: Equatable {
    public let label: String
    public let at: Date
    public let notWhere: Int
    /// Those windows, "App — Title", sorted.
    public let titles: [String]

    public init(label: String, at: Date, notWhere: Int, titles: [String] = []) {
        self.label = label; self.at = at; self.notWhere = notWhere; self.titles = titles
    }
}

/// The frozen-copy side of auto-restore: the flashing icon when a restore
/// leaves windows behind, and Revert, which puts the frozen copy back.
extension Shepherd {
    func setFlashing(_ on: Bool) {
        guard on != flashing else { return }
        flashing = on
        if on { _ = revertInfo() }   // reads the left-behind windows' titles before you open the menu
        onFlashChanged?(on)
    }

    /// The menu opened: you've seen it, stop flashing (nothing is resolved).
    /// Also read the front window's title for "This window" when the window list
    /// has none (it needs Screen Recording; AX only needs Accessibility). Read
    /// fresh every time (a tab switch changes it); `titleChanged` runs, on main,
    /// once a title different from the one the menu was built with comes back.
    public func menuOpened(titleChanged: (@MainActor () -> Void)? = nil) {
        setFlashing(false)
        let ctx = menuContext()
        guard let pid = ctx.front?.pid, let win = ctx.frontWin,
              system.visibleWindows().first(where: { $0.id == win })?.title?.isEmpty != false else { return }
        let shown = ctx.frontTitle
        fetchAXTitles([pid: [win]], fresh: true) { [weak self] in
            guard let self, self.axTitles[win] != shown else { return }
            titleChanged?()
        }
    }

    /// The Revert row for the screens connected now, or nil: no screen change
    /// into them yet, or nothing frozen for them. Cheap (fast window list); the
    /// titles the window list lacks are asked of Accessibility in the background.
    public func revertInfo() -> RevertInfo? {
        let screens = system.screens()
        let key = Screens.setupKey(screens)
        guard lastChange?.key == key, let copy = book.frozen[key] else { return nil }
        var titles: [String] = [], untitled: [pid_t: Set<UInt32>] = [:]
        for w in engineWindows() {
            guard let e = copy.layout[String(w.id)],
                  !Geometry.sameSpot(Geometry.whereIs(w.frame, in: screens), e.spot) else { continue }
            let t = w.title?.isEmpty == false ? w.title : axTitles[w.id]
            if t == nil { untitled[w.pid, default: []].insert(w.id) }
            titles.append(retryTitle(app: w.app, title: t))
        }
        fetchAXTitles(untitled)
        return RevertInfo(label: Screens.setupLabel(screens), at: Date(timeIntervalSince1970: copy.at),
                          notWhere: titles.count, titles: titles.sorted())
    }

    /// Put every window in the frozen copy back where it was, replacing any
    /// restore still running (quietly), with the full patience.
    public func revert() {
        guard !paused else { refusedWhilePaused(); return }
        let key = Screens.setupKey(system.screens())
        guard let copy = book.frozen[key] else { return }
        cancelRestores()
        if runner.current?.kind == .restore { runner.stopCurrent(reportAs: nil) }
        resumeRestore = false
        book.layouts[key, default: [:]].merge(copy.layout) { _, frozen in frozen }
        for id in copy.layout.keys { book.protect[id] = nil }
        Log.info("revert \(Screens.setupLabel(system.screens())) to its frozen copy (\(copy.layout.count) windows)")
        book.restoredIds = []
        revertPending = nowSeconds + restoreTiming.patience
        if held { resumeRestore = true }   // another app's hold: it runs when the hold ends
        restore()
        updateBusy()
    }
}
