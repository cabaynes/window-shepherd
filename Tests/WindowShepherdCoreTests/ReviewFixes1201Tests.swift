import XCTest
@testable import WindowShepherdCore

/// The 2026-12-01 review of Pause, Forget all and the leave-alone list: each test
/// fails without its fix.
@MainActor
final class ReviewFixes1201Tests: XCTestCase {
    var sys: FakeWindowSystem!
    var store: LayoutStore!
    var spotStore: AppSpotStore!
    var clock = Date()
    var alerts: [String] = []
    let lap = screen(1, "Built-in", x: 0, builtin: true)
    let dell = screen(2, "DELL", x: 1000, w: 2560, h: 1440)
    let ninety = UnitRect(x: 0.05, y: 0.05, w: 0.9, h: 0.9)

    override func setUp() async throws {
        sys = FakeWindowSystem()
        sys.allScreens = [lap, dell]
        sys.main = lap
        store = LayoutStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json"))
        spotStore = AppSpotStore(url: AppSpotStore.url(beside: store.url))
        clock = Date()
        alerts = []
    }

    func make(leaveAlone: Set<String> = [], start: Bool = true) -> Shepherd {
        let s = Shepherd(system: sys, store: store, spotStore: spotStore,
                         timing: MoveTiming(retryWaits: [0.05, 0.1], movePatience: 0.3),
                         restoreTiming: RestoreTiming(passes: [0.05, 0.15, 0.3], busyRecheck: 0.05, unsettledLimit: 1, patience: 0.3),
                         now: { [unowned self] in self.clock })
        s.onAlert = { [unowned self] in self.alerts.append($0) }
        s.leaveAlone = leaveAlone
        if start { s.start() }
        return s
    }

    /// An app launched an hour ago (no guessing period from its launch).
    func addApp(_ pid: pid_t, _ name: String, windows: [(UInt32, CGRect)], ago: TimeInterval = 3600) {
        sys.addApp(pid, name, windows: windows)
        sys.launched[pid] = clock.addingTimeInterval(-ago)
    }

    /// A window that opens now, in front.
    func open(_ id: UInt32, pid: pid_t, _ name: String, at r: CGRect) {
        sys.locked { sys.windows.insert(CGWindow(id: id, pid: pid, app: name, title: "Doc", frame: r), at: 0) }
    }

    func rect(_ x: CGFloat) -> CGRect { CGRect(x: x, y: 125, width: 400, height: 300) }
    var key: String { Screens.setupKey(sys.screens()) }

    /// A free spot for the app: recorded for a window that no longer exists, then released.
    func seedFreeSpot(_ s: Shepherd, app: String) {
        s.spots.record(key: key, bundle: "test." + app, window: "99", at: Spot(scr: dell.uuid, unit: ninety),
                       now: clock.timeIntervalSince1970)
        s.spots.release(existing: sys.allWindowIDs())
    }

    /// Two sightings of window `id`, its kind learned in between, then any job finishes.
    func settle(_ s: Shepherd, _ id: UInt32) async {
        s.tick()
        await waitUntil { s.isMainWindow(String(id)) != nil }
        s.tick()
        await waitUntil { !s.isBusy }
    }

    // MARK: 1. Resume leaves windows opened while paused where they are

    func testResumeLeavesWindowsOpenedWhilePausedAlone() async {
        addApp(10, "Safari", windows: [(1, rect(100))])
        let s = make()
        seedFreeSpot(s, app: "Safari")
        s.paused = true
        open(5, pid: 10, "Safari", at: rect(200))   // opened and arranged while paused
        s.tick()
        s.paused = false
        await settle(s, 5)
        XCTAssertEqual(sys.setCount(5), 0, "a window open at Resume stays where you put it")

        // A window opened after Resume is new, and is placed (the test can tell).
        open(6, pid: 10, "Safari", at: rect(300))
        await settle(s, 6)
        XCTAssertEqual(sys.setCount(6), 1, "a window opened after Resume goes to the free spot")
    }

    // MARK: 2. The leave-alone list is in force from the very first look

    func testLeaveAloneAtStartIsNeitherPlacedNorRemembered() async {
        addApp(20, "Chrome", windows: [(7, rect(100))], ago: 5)   // opened at login, just before Window Shepherd
        let s = make(leaveAlone: ["test.Chrome"], start: false)
        seedFreeSpot(s, app: "Chrome")
        s.start()
        XCTAssertNil(s.book.layouts[key]?["7"], "the launch snapshot skips it")
        await settle(s, 7)
        XCTAssertEqual(sys.setCount(7), 0, "never placed")
        XCTAssertNil(s.book.layouts[key]?["7"])
    }

    func testRetryRowsLeaveOutLeaveAloneApps() {
        addApp(10, "Safari", windows: [(1, rect(100))])
        addApp(20, "Chrome", windows: [(7, rect(600))])
        let s = make()
        s.retryOffer = RetryOffer(kind: .move, at: Date(), missed: [10: [1], 20: [7]], run: { _ in }, retry: nil)
        s.leaveAlone = ["test.Chrome"]
        XCTAssertEqual(s.retryRows()?.count, 1)
    }

    // MARK: 3. Off the leave-alone list: its windows stay where they are

    func testTakingAnAppOffTheListLeavesItsWindowsAlone() async {
        addApp(20, "Chrome", windows: [(7, rect(100))])
        let s = make(leaveAlone: ["test.Chrome"])
        seedFreeSpot(s, app: "Chrome")
        open(8, pid: 20, "Chrome", at: rect(300))   // opened while on the list
        s.tick()
        s.tick()
        s.leaveAlone = []
        await settle(s, 8)
        XCTAssertEqual(sys.setCount(8), 0, "open while it was left alone: stays put")

        open(9, pid: 20, "Chrome", at: rect(500))   // opened after it came off: new, and placed
        await settle(s, 9)
        XCTAssertEqual(sys.setCount(9), 1)
    }

    // MARK: 4. Forget all stops what's running

    func testForgetAllStopsARunningRestore() async {
        addApp(10, "Safari", windows: [(1, rect(100))])
        let s = make()
        s.book.layouts[key] = ["1": LayoutEntry(pid: 10, app: "Safari", scr: dell.uuid, unit: ninety, seen: 0)]
        sys.setDelay[1] = 0.4
        s.restoreNow()
        await waitUntil { s.isBusy }
        s.schedulePass(after: 5)
        s.forgetAll()
        XCTAssertNil(s.runner.current, "the restore is stopped")
        XCTAssertEqual(s.pendingPasses, 0, "and the passes still to come are cancelled")
        XCTAssertFalse(s.isBusy)
        try? await Task.sleep(nanoseconds: 700_000_000)   // the in-flight move answers meanwhile
        XCTAssertTrue(s.book.restoredIds.isEmpty, "a late answer records nothing")
        XCTAssertTrue(s.book.layouts.isEmpty)
        XCTAssertNil(s.retryOffer)
    }

    // MARK: 5. Pause drops the busy icon

    func testPauseClearsTheBusyIconOfScheduledPasses() {
        addApp(10, "Safari", windows: [(1, rect(100))])
        let s = make()
        s.schedulePass(after: 5)
        s.updateBusy()
        XCTAssertTrue(s.isBusy)
        s.paused = true
        XCTAssertFalse(s.isBusy)
    }

    // MARK: 6. "This window" title is read fresh

    func testThisWindowTitleFollowsTheWindow() async {
        sys.addApp(10, "Safari", windows: [(1, rect(100))], title: nil)
        sys.front = 10
        sys.axTitles[1] = "Page A"
        let s = make()
        var changed = 0
        s.menuOpened { changed += 1 }
        await waitUntil { changed == 1 }
        XCTAssertEqual(s.menuContext().frontTitle, "Page A", "the open menu is told once it's known")
        sys.axTitles[1] = "Page B"   // switched tabs
        s.menuOpened { changed += 1 }
        await waitUntil { changed == 2 }
        XCTAssertEqual(s.menuContext().frontTitle, "Page B")
    }

    // MARK: 7. ⌘Q while recording, by the character typed

    func testQuitShortcutFollowsTheLayout() {
        let azerty: [UInt16: String] = [12: "a", 0: "q"]
        let name: (UInt16) -> String? = { azerty[$0] }
        XCTAssertFalse(isQuitShortcut(code: 12, flags: .maskCommand, name: name), "⌘A on AZERTY is recorded")
        XCTAssertTrue(isQuitShortcut(code: 0, flags: .maskCommand, name: name))
        XCTAssertFalse(isQuitShortcut(code: 0, flags: [.maskCommand, .maskShift], name: name), "⌘Q⇧ is a shortcut to record")
        XCTAssertFalse(isQuitShortcut(code: 0, flags: [], name: name))
    }

    // MARK: 8. Without Accessibility, a refused move says so

    func testRefusedForWantOfAccessSaysSo() {
        addApp(10, "Safari", windows: [(1, rect(100))])
        let s = make()
        var asked = 0
        s.onNeedsAccess = { asked += 1 }
        s.needsAccess = true
        s.paused = true
        s.apply(.everything, placer: .fraction(1, on: .own), label: "Full screen")
        s.revert()
        XCTAssertEqual(alerts, Array(repeating: "Window Shepherd needs Accessibility access to move windows", count: 2))
        XCTAssertEqual(asked, 2, "the way to grant it opens")
        XCTAssertEqual(sys.setCount(1), 0)
    }

    // MARK: 9. A stale job's late answer records nothing

    func testStaleJobsLateAnswerIsIgnored() async {
        let sys = FakeWindowSystem()
        sys.addApp(10, "Hung", windows: [(1, .zero)])
        sys.setDelay[1] = 0.4
        let tally = Tally<Bool>()
        let runner = JobRunner()
        var moved: [UInt32] = []
        let step = appStep(pid: 10, wanted: [1: true], system: sys, worker: AXWorker(label: "test"), timing: .standard,
                           tally: tally, action: { win, _ in try win.setFrame(CGRect(x: 1, y: 2, width: 3, height: 4)) },
                           onMoved: { id, _ in moved.append(id) })
        var problem: JobProblem?? = .none
        runner.run(.restore, steps: [step], deadline: 1) { problem = .some($0) }
        await waitUntil { sys.locked { sys.listCalls[10] ?? 0 } > 0 }
        try? await Task.sleep(nanoseconds: 100_000_000)   // the move is under way
        runner.clearIfStale(now: Date().addingTimeInterval(10))
        XCTAssertEqual(problem, .some(.outOfTime))
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(sys.setCount(1), 1, "the move did happen")
        XCTAssertEqual(moved, [], "but the job had already reported")
        XCTAssertEqual(tally.moved, 0)
    }

    // MARK: Leave-alone apps are listed, and say so

    func testLeaveAloneAppsAreListedAsLeftAlone() {
        addApp(10, "Safari", windows: [(1, rect(100))])
        addApp(20, "Chrome", windows: [(7, rect(300)), (8, rect(400))])
        addApp(30, "VLC", windows: [(9, rect(500))])
        sys.front = 20
        let s = make(leaveAlone: ["test.Chrome", "test.VLC"])
        let ctx = s.menuContext()
        XCTAssertNil(ctx.front)
        XCTAssertEqual(ctx.frontLeftAlone, .init(pid: 20, name: "Chrome", count: 2))
        XCTAssertEqual(ctx.leftAlone, [.init(pid: 30, name: "VLC", count: 1)])
        XCTAssertEqual(ctx.total, 1)

        // A key pressed on it says why nothing moved.
        s.doAction(.fullScreen, wholeApp: false, nextScreen: false)
        XCTAssertEqual(alerts, ["Chrome is on your leave-alone list"])
        XCTAssertEqual(sys.setCount(7), 0)
    }

    // MARK: The menu's leave-alone row

    func testMenuContextNamesTheFrontAppsBundle() {
        addApp(10, "Safari", windows: [(1, rect(100))])
        addApp(20, "Chrome", windows: [(7, rect(300))])
        sys.front = 10
        let s = make(leaveAlone: ["test.Chrome"])
        XCTAssertEqual(s.menuContext().frontBundle, "test.Safari")
        sys.front = 20
        XCTAssertEqual(s.menuContext().frontBundle, "test.Chrome", "a left-alone app in front still gets its row")
        sys.front = nil
        XCTAssertNil(s.menuContext().frontBundle)
    }

    func testLeaveAloneSetAddsAndRemoves() {
        let suite = "ws-test-" + UUID().uuidString
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        XCTAssertEqual(LeaveAlone.set("com.a", true, d), ["com.a"])
        XCTAssertEqual(LeaveAlone.set("com.b", true, d), ["com.a", "com.b"])
        XCTAssertEqual(LeaveAlone.set("com.a", false, d), ["com.b"])
        XCTAssertEqual(LeaveAlone.current(d), ["com.b"], "saved")
    }
}
