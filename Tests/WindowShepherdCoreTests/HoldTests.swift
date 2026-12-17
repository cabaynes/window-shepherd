import XCTest
@testable import WindowShepherdCore

/// Another app can ask Window Shepherd to hold still while it moves windows for a few
/// seconds: no restores, no placing new windows, no learning app spots. A hold ends on
/// "0" or by itself after 60 s, and never touches your own Pause.
@MainActor
final class HoldTests: XCTestCase {
    var sys: FakeWindowSystem!
    var store: LayoutStore!
    var spotStore: AppSpotStore!
    var clock = Date()
    var alerts: [String] = []
    var logFile: URL!
    var savedLog: URL!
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
        logFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".log")
        savedLog = Log.fileURL
        Log.fileURL = logFile
    }

    override func tearDown() async throws {
        Log.flush()
        Log.fileURL = savedLog
    }

    func make(passes: [TimeInterval] = [0.05, 0.15, 0.3]) -> Shepherd {
        var timing = MoveTiming(retryWaits: [0.05, 0.1])
        timing.maxWait = 0.4
        timing.movePatience = 0.5
        let s = Shepherd(system: sys, store: store, spotStore: spotStore, timing: timing,
                         restoreTiming: RestoreTiming(passes: passes, busyRecheck: 0.05, unsettledLimit: 1, patience: 0.5),
                         now: { [unowned self] in self.clock })
        s.onAlert = { [unowned self] in self.alerts.append($0) }
        s.start()
        return s
    }

    /// An app that launched an hour ago (no guessing period from its launch).
    func addApp(_ pid: pid_t, _ name: String, windows: [(UInt32, CGRect)]) {
        sys.addApp(pid, name, windows: windows)
        sys.launched[pid] = clock.addingTimeInterval(-3600)
    }

    func rect(_ x: CGFloat) -> CGRect { CGRect(x: x, y: 125, width: 400, height: 300) }

    func move(_ id: UInt32, to r: CGRect) {
        sys.locked {
            let i = sys.windows.firstIndex { $0.id == id }!
            let w = sys.windows[i]
            sys.windows[i] = CGWindow(id: w.id, pid: w.pid, app: w.app, title: w.title, frame: r)
        }
    }

    var key: String { Screens.setupKey(sys.screens()) }
    func spots(_ s: Shepherd, _ app: String) -> [AppSpot] { s.spots.spots[key]?["test." + app] ?? [] }
    var dell90: CGRect { Geometry.place(ninety, in: dell.frame) }

    func seedFreeSpot(_ s: Shepherd, _ unit: UnitRect, on scr: ScreenInfo, app: String = "Safari") {
        s.spots.record(key: key, bundle: "test." + app, window: "99", at: Spot(scr: scr.uuid, unit: unit), now: clock.timeIntervalSince1970)
        s.spots.release(existing: sys.allWindowIDs())
    }

    func log() -> String {
        Log.flush()
        return (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
    }

    // MARK: Start, end, expiry, restart

    func testHoldStartsAndEndsOnZero() {
        let s = make()
        XCTAssertFalse(s.held)
        s.hold(true)
        XCTAssertTrue(s.held)
        s.hold(false)
        XCTAssertFalse(s.held)
        let text = log()
        XCTAssertTrue(text.contains("hold started"), text)
        XCTAssertTrue(text.contains("hold ended (asked)"), text)
    }

    func testZeroWithoutAHoldDoesNothing() {
        let s = make()
        s.hold(false)
        XCTAssertFalse(s.held)
        XCTAssertFalse(log().contains("hold"), log())
    }

    func testHoldEndsByItselfAfter60Seconds() {
        let s = make()
        s.hold(true)
        clock = clock.addingTimeInterval(59)
        s.tick()
        XCTAssertTrue(s.held, "still within its 60 s")
        clock = clock.addingTimeInterval(2)
        s.tick()
        XCTAssertFalse(s.held)
        XCTAssertTrue(log().contains("hold ended (60-second limit)"), log())
    }

    func testNewOneRestartsThe60Seconds() {
        let s = make()
        s.hold(true)
        clock = clock.addingTimeInterval(40)
        s.hold(true)
        clock = clock.addingTimeInterval(40)   // 80 s after the first, 40 s after the second
        s.tick()
        XCTAssertTrue(s.held)
        clock = clock.addingTimeInterval(21)
        s.tick()
        XCTAssertFalse(s.held)
        XCTAssertEqual(log().components(separatedBy: "hold started").count - 1, 1, "a restart isn't a new hold")
    }

    func testHoldExpiresEvenWhilePaused() {
        let s = make()
        s.paused = true
        s.hold(true)
        clock = clock.addingTimeInterval(61)
        s.tick()
        XCTAssertFalse(s.held)
        XCTAssertTrue(s.paused)
    }

    // MARK: Your own Pause

    func testHoldLeavesPauseAlone() {
        let s = make()
        s.hold(true)
        XCTAssertFalse(s.paused, "a hold isn't a pause")
        s.hold(false)
        XCTAssertFalse(s.paused)

        s.paused = true
        s.hold(true)
        s.hold(false)
        XCTAssertTrue(s.paused, "a hold ending never unpauses")
        s.hold(true)
        clock = clock.addingTimeInterval(61)
        s.tick()
        XCTAssertTrue(s.paused, "nor does one running out")
    }

    func testYourMovesStillWorkDuringAHold() async {
        addApp(10, "Safari", windows: [(1, rect(100))])
        let s = make()
        s.hold(true)
        s.apply(.everything, placer: .fraction(1, on: .own), label: "Full screen")
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.setCount(1), 1)
        XCTAssertFalse(alerts.contains("Window Shepherd is paused"), "\(alerts)")
    }

    func testRevertPressedDuringAHoldRunsWhenItEnds() async {
        addApp(10, "Safari", windows: [(1, rect(100))])
        let s = make()
        s.book.frozen[key] = FrozenCopy(layout: ["1": LayoutEntry(pid: 10, app: "Safari", scr: dell.uuid, unit: ninety, seen: 0)],
                                        at: clock.timeIntervalSince1970)
        s.hold(true)
        s.revert()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(sys.setCount(1), 0, "held: nothing moves yet")
        s.hold(false)
        await waitUntil(4) { self.sys.frameOf(1) == self.dell90 && !s.isBusy }
        XCTAssertEqual(sys.frameOf(1), dell90, "your Revert ran once the hold ended")
    }

    // MARK: What a hold stops

    func testHoldStopsNewWindowPlacementAndLeavesThemAfter() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        s.hold(true)
        addApp(10, "Safari", windows: [(5, rect(100))])   // the other app opens a window
        s.tick()
        await waitUntil { s.isMainWindow("5") != nil }
        s.tick(); s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.setCount(5), 0, "not placed while held")
        s.hold(false)
        s.tick()
        await waitUntil { s.isMainWindow("5") != nil }
        s.tick(); s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.setCount(5), 0, "opened during the hold: left where it is")
        XCTAssertNotEqual(sys.frameOf(5), dell90)
    }

    func testHoldStopsRestoreUntilItEnds() async {
        addApp(10, "Safari", windows: [(1, rect(1100)), (2, rect(1300))])
        let s = make()
        s.tick()   // second sighting: recorded
        sys.allScreens = [lap]
        move(1, to: rect(50)); move(2, to: rect(80))
        s.screensChanged()
        await waitUntil { !s.isBusy }
        s.hold(true)
        sys.allScreens = [lap, dell]
        s.screensChanged()
        s.tick()
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(sys.frameOf(1)?.minX ?? 0, 50, accuracy: 0.5, "not restored while held")
        s.hold(false)
        s.tick()
        await waitUntil(4) { (self.sys.frameOf(1)?.minX ?? 0) > 1000 && !s.isBusy }
        XCTAssertEqual(sys.frameOf(1)?.minX ?? 0, 1100, accuracy: 0.5, "restored once the hold ended")
        XCTAssertEqual(sys.frameOf(2)?.minX ?? 0, 1300, accuracy: 0.5)
    }

    func testHoldCancelsScheduledRestorePassesThenRunsThemAfter() async {
        addApp(10, "Safari", windows: [(1, rect(1100))])
        let s = make(passes: [0.3])
        s.tick()
        sys.allScreens = [lap]
        move(1, to: rect(50))
        s.screensChanged()
        await waitUntil { !s.isBusy }
        sys.allScreens = [lap, dell]
        s.tick()   // the change is seen; a pass is scheduled in 0.3 s
        XCTAssertTrue(s.isBusy)
        s.hold(true)
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(sys.frameOf(1)?.minX ?? 0, 50, accuracy: 0.5, "the scheduled pass didn't run")
        XCTAssertFalse(s.isBusy)
        s.hold(false)
        await waitUntil(4) { (self.sys.frameOf(1)?.minX ?? 0) > 1000 && !s.isBusy }
        XCTAssertEqual(sys.frameOf(1)?.minX ?? 0, 1100, accuracy: 0.5, "the restore picked up after the hold")
    }

    func testHoldStopsARunningRestore() async {
        addApp(10, "Safari", windows: [(1, rect(1100)), (2, rect(1300))])
        let s = make(passes: [0.05])
        s.tick()
        sys.allScreens = [lap]
        move(1, to: rect(50)); move(2, to: rect(80))
        s.screensChanged()
        await waitUntil { !s.isBusy }
        sys.setDelay[1] = 0.3
        sys.allScreens = [lap, dell]
        s.tick()
        await waitUntil { s.runner.current?.kind == .restore }
        try? await Task.sleep(nanoseconds: 100_000_000)   // the restore is moving window 1
        s.hold(true)
        XCTAssertNil(s.runner.current, "the restore stopped")
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(sys.frameOf(2)?.minX ?? 0, 80, accuracy: 0.5, "nothing more moved while held")
        XCTAssertTrue(log().contains("stopped a restore for a hold"), log())
        s.hold(false)
        await waitUntil(4) { (self.sys.frameOf(2)?.minX ?? 0) > 1000 && !s.isBusy }
        XCTAssertEqual(sys.frameOf(2)?.minX ?? 0, 1300, accuracy: 2, "the restore finished after the hold")
    }

    func testNoSpotsLearnedDuringOrRightAfterAHold() async {
        addApp(10, "Safari", windows: [(1, rect(100))])
        let s = make()
        s.tick()
        await waitUntil { s.isMainWindow("1") != nil }
        s.hold(true)
        move(1, to: rect(1500))   // the other app moves it and leaves it there
        s.tick(); s.tick()
        XCTAssertTrue(spots(s, "Safari").isEmpty, "nothing learned while held")
        s.hold(false)
        s.tick(); s.tick(); s.tick()
        XCTAssertTrue(spots(s, "Safari").isEmpty, "its move isn't learned as yours after the hold either")
        XCTAssertTrue(Geometry.sameSpot(s.book.layouts[key]?["1"]?.spot, Geometry.whereIs(rect(1500), in: sys.screens())),
                      "the per-window memory still records where it is")
        // Later, a move of yours (with the mouse) is learned again.
        clock = clock.addingTimeInterval(30)
        sys.locked { sys.mouseUsed = Date(); sys.mouseDragged = sys.mouseUsed }
        move(1, to: rect(1700))
        s.tick(); s.tick()
        XCTAssertEqual(spots(s, "Safari").count, 1)
    }
}
