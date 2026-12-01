import XCTest
@testable import WindowShepherdCore

@MainActor
final class PauseForgetLeaveAloneTests: XCTestCase {
    var sys: FakeWindowSystem!
    var store: LayoutStore!
    var frozenStore: FrozenStore!
    var spotStore: AppSpotStore!
    var alerts: [String] = []
    let lap = screen(1, "Built-in", x: 0, builtin: true)
    let dell = screen(2, "DELL", x: 1000)

    override func setUp() async throws {
        sys = FakeWindowSystem()
        sys.allScreens = [lap, dell]
        sys.main = lap
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = LayoutStore(url: base.appendingPathExtension("json"))
        frozenStore = FrozenStore(url: FrozenStore.url(beside: store.url))
        spotStore = AppSpotStore(url: AppSpotStore.url(beside: store.url))
        alerts = []
    }

    func make() -> Shepherd {
        var timing = MoveTiming(retryWaits: [0.05, 0.1])
        timing.maxWait = 0.4
        timing.movePatience = 0.3
        let s = Shepherd(system: sys, store: store, frozenStore: frozenStore, spotStore: spotStore, timing: timing)
        s.onAlert = { [unowned self] in self.alerts.append($0) }
        s.start()
        return s
    }

    func rect(_ x: CGFloat) -> CGRect { CGRect(x: x, y: 125, width: 400, height: 300) }

    // MARK: Pause

    func testPausedRefusesMovesAndResumeWorks() async {
        sys.addApp(10, "Safari", windows: [(1, rect(100))])
        let s = make()
        s.paused = true
        s.apply(.everything, placer: .fraction(1, on: .own), label: "Full screen")
        XCTAssertEqual(alerts, ["Window Shepherd is paused"])
        XCTAssertEqual(sys.setCount(1), 0)
        s.paused = false
        s.apply(.everything, placer: .fraction(1, on: .own), label: "Full screen")
        await waitUntil(3) { !s.isBusy }
        XCTAssertEqual(sys.setCount(1), 1)
    }

    func testPausedRevertRefuses() {
        sys.addApp(10, "Safari", windows: [(1, rect(100))])
        let s = make()
        s.paused = true
        s.revert()
        XCTAssertEqual(alerts, ["Window Shepherd is paused"])
    }

    func testPausedTickDoesNothing() {
        sys.addApp(10, "Safari", windows: [(1, rect(100))])
        let s = make()
        let key = Screens.setupKey(sys.screens())
        s.book.layouts[key] = ["1": LayoutEntry(pid: 10, app: "Safari", scr: lap.uuid,
                                                unit: UnitRect(x: 0, y: 0, w: 1, h: 1), seen: 0)]
        s.paused = true
        s.tick()
        // A snapshot would have updated `seen`; paused it stays 0.
        XCTAssertEqual(s.book.layouts[key]?["1"]?.seen, 0)
    }

    // MARK: Forget all

    func testForgetAllClearsMemoryAndStores() {
        sys.addApp(10, "Safari", windows: [(1, rect(100))])
        let s = make()
        let key = "some+setup"
        s.book.layouts[key] = ["1": LayoutEntry(pid: 10, app: "Safari", scr: lap.uuid,
                                                unit: UnitRect(x: 0, y: 0, w: 1, h: 1), seen: 1)]
        s.book.frozen[key] = FrozenCopy(layout: s.book.layouts[key]!, at: 1)
        s.lastChange = (key, 1)
        s.spots.spots[key] = ["com.example.safari": [AppSpot(id: "s", scr: lap.uuid,
                                                             unit: UnitRect(x: 0, y: 0, w: 1, h: 1), used: 1)]]
        s.forgetAll()
        XCTAssertTrue(s.book.layouts.isEmpty)
        XCTAssertTrue(s.book.frozen.isEmpty)
        XCTAssertNil(s.lastChange)
        XCTAssertTrue(s.spots.spots.isEmpty)
        XCTAssertTrue(s.spots.holders.isEmpty)
        store.flush(); frozenStore.flush(); spotStore.flush()
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertTrue(frozenStore.load().copies.isEmpty)
        XCTAssertEqual(spotStore.load() ?? [:], [:])
        // And it relearns: a spot counts once seen twice, so two ticks.
        s.tick()
        s.tick()
        let now = Screens.setupKey(sys.screens())
        XCTAssertNotNil(s.book.layouts[now]?["1"])
    }

    // MARK: Leave alone

    func testLeaveAloneAppIsInvisibleToTheEngine() async {
        sys.addApp(10, "Safari", windows: [(1, rect(100))])
        sys.addApp(20, "LeaveMe", windows: [(2, rect(200))], bundle: "com.example.leave")
        sys.front = 20
        let s = make()
        s.leaveAlone = ["com.example.leave"]

        // Menu context: the app isn't listed, isn't "this window", isn't counted.
        let ctx = s.menuContext()
        XCTAssertNil(ctx.front)
        XCTAssertNil(ctx.others.first { $0.pid == 20 })
        XCTAssertEqual(ctx.total, 1)

        // A keyboard-style action on it does nothing.
        s.doAction(.fullScreen, wholeApp: false, nextScreen: false)
        XCTAssertEqual(sys.setCount(2), 0)

        // A bulk move skips it.
        s.apply(.everything, placer: .fraction(1, on: .own), label: "Full screen")
        await waitUntil(3) { !s.isBusy }
        XCTAssertEqual(sys.setCount(1), 1)
        XCTAssertEqual(sys.setCount(2), 0)

        // Its windows aren't remembered: snapshots skip them.
        s.tick()
        let key = Screens.setupKey(sys.screens())
        XCTAssertNil(s.book.layouts[key]?["2"])
        XCTAssertNotNil(s.book.layouts[key]?["1"])
    }

    func testLeaveAloneRestoreSkipsRememberedWindows() {
        sys.addApp(10, "Safari", windows: [(1, rect(100))])
        sys.addApp(20, "LeaveMe", windows: [(2, rect(600))], bundle: "com.example.leave")
        let s = make()
        s.leaveAlone = ["com.example.leave"]
        let key = Screens.setupKey(sys.screens())
        let entry = LayoutEntry(pid: 20, app: "LeaveMe", scr: lap.uuid,
                                unit: UnitRect(x: 0.5, y: 0.5, w: 0.4, h: 0.4), seen: 0)
        s.book.layouts[key] = ["2": entry]
        s.restoreNow()
        XCTAssertEqual(sys.setCount(2), 0, "a remembered leave-alone window isn't put back")
    }

    // MARK: This window title

    func testMenuContextFillsTitleViaAX() async {
        sys.addApp(10, "Safari", windows: [(1, rect(100))], title: nil)
        sys.front = 10
        sys.axTitles[1] = "GitHub — cabaynes/window-shepherd"
        let s = make()
        XCTAssertNil(s.menuContext().frontTitle, "no window-list title, none fetched yet")
        s.menuOpened()   // asks Accessibility for it in the background
        await waitUntil(3) { s.menuContext().frontTitle != nil }
        XCTAssertEqual(s.menuContext().frontTitle, "GitHub — cabaynes/window-shepherd")
    }
}
