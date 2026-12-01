import XCTest
@testable import WindowShepherdCore

/// Every new window goes to a free spot for its app as soon as it settles
/// (two sightings), and is never moved later.
@MainActor
final class NewWindowPlacementTests: XCTestCase {
    var sys: FakeWindowSystem!
    var store: LayoutStore!
    var spotStore: AppSpotStore!
    var clock = Date()
    var logFile: URL!
    var savedLog: URL!
    let lap = screen(1, "Built-in", x: 0, builtin: true)
    let dell = screen(2, "DELL", x: 1000, w: 2560, h: 1440)
    let ninety = UnitRect(x: 0.05, y: 0.05, w: 0.9, h: 0.9)
    let full = UnitRect(x: 0, y: 0, w: 1, h: 1)

    override func setUp() async throws {
        sys = FakeWindowSystem()
        sys.allScreens = [lap, dell]
        sys.main = lap
        store = LayoutStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json"))
        spotStore = AppSpotStore(url: AppSpotStore.url(beside: store.url))
        clock = Date()
        logFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".log")
        savedLog = Log.fileURL
        Log.fileURL = logFile
    }

    override func tearDown() async throws {
        Log.flush()
        Log.fileURL = savedLog
    }

    func make() -> Shepherd {
        let s = Shepherd(system: sys, store: store, spotStore: spotStore,
                         timing: MoveTiming(retryWaits: [0.05, 0.1], movePatience: 0.3),
                         restoreTiming: RestoreTiming(passes: [0.05, 0.15, 0.3], busyRecheck: 0.05, unsettledLimit: 1, patience: 0.3),
                         now: { [unowned self] in self.clock })
        s.start()
        return s
    }

    /// An app that launched `ago` seconds before now (an hour: no guessing period from its launch).
    func addApp(_ pid: pid_t, _ name: String, windows: [(UInt32, CGRect)], ago: TimeInterval = 3600, bundle: String? = nil) {
        sys.addApp(pid, name, windows: windows, bundle: bundle)
        sys.launched[pid] = clock.addingTimeInterval(-ago)
    }

    func rect(_ x: CGFloat) -> CGRect { CGRect(x: x, y: 125, width: 400, height: 300) }

    func drag(_ id: UInt32, to r: CGRect) {
        sys.locked {
            sys.mouseUsed = Date()
            sys.mouseDragged = sys.mouseUsed
            let i = sys.windows.firstIndex { $0.id == id }!
            let w = sys.windows[i]
            sys.windows[i] = CGWindow(id: w.id, pid: w.pid, app: w.app, title: w.title, frame: r)
        }
    }

    func close(_ id: UInt32) { sys.locked { sys.windows.removeAll { $0.id == id } } }

    var key: String { Screens.setupKey(sys.screens()) }
    func spots(_ s: Shepherd, _ app: String) -> [AppSpot] { s.spots.spots[key]?["test." + app] ?? [] }
    func place(_ r: CGRect) -> Spot { Geometry.whereIs(r, in: sys.screens())! }
    var dell90: CGRect { Geometry.place(ninety, in: dell.frame) }

    /// A free Safari spot: recorded for a window that no longer exists, then released.
    func seedFreeSpot(_ s: Shepherd, _ unit: UnitRect, on scr: ScreenInfo, app: String = "Safari", bundle: String? = nil) {
        s.spots.record(key: key, bundle: bundle ?? "test." + app, window: "99", at: Spot(scr: scr.uuid, unit: unit), now: clock.timeIntervalSince1970)
        s.spots.release(existing: sys.allWindowIDs())
    }

    /// Two sightings of window `id`, its kind learned in between, then any job finishes.
    func settle(_ s: Shepherd, _ id: UInt32) async {
        s.tick()
        await waitUntil { s.isMainWindow(String(id)) != nil }
        s.tick()
        await waitUntil { !s.isBusy }
    }

    func log() -> String {
        Log.flush()
        return (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
    }

    func testNewWindowGoesToFreeSpot() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), dell90)
        XCTAssertTrue(s.book.restoredIds.contains("5"))
        XCTAssertTrue(Geometry.sameSpot(s.book.layouts[key]?["5"]?.spot, Spot(scr: dell.uuid, unit: ninety)), "recorded at once")
        XCTAssertEqual(spots(s, "Safari").count, 1, "its spot is held, not added again")
        XCTAssertTrue(s.spots.holds(key: key, window: "5"))
        XCTAssertTrue(log().contains("Safari window 5 → its spot on DELL (90% centered), opened at launch"), log())
        XCTAssertTrue(log().contains("opened at launch, was 400×300"), "the size it opened at, to spot pop-ups made big: \(log())")
    }

    /// The tick that places a new window (and saves) reads the full window list once.
    func testPlacingTickReadsTheWindowListOnce() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        s.tick()
        await waitUntil { s.isMainWindow("5") != nil }
        sys.locked { sys.allIDsReads = 0 }
        s.tick()                                   // second sighting: placed, and the snapshot saves
        XCTAssertTrue(s.isBusy, "placing")
        XCTAssertEqual(sys.locked { sys.allIDsReads }, 1)
        await waitUntil { !s.isBusy }
    }

    /// A wake is logged, so a restore after sleep can be told apart in the log.
    func testWakeIsLogged() {
        let s = make()
        s.didWake()
        XCTAssertTrue(log().contains("Mac woke from sleep"), log())
    }

    func testNewWindowMidDayAlsoPlaced() async {
        addApp(10, "Safari", windows: [(1, rect(150))])
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        addApp(10, "Safari", windows: [(5, rect(100))])   // ⌘N, an hour after Safari launched
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), dell90)
        XCTAssertEqual(sys.frameOf(1), rect(150), "the window that was already open stays")
        XCTAssertTrue(log().contains("Safari window 5 → its spot on DELL (90% centered), new window"), log())
    }

    /// "opened at launch" means its app just launched: not a ⌘N shortly after a wake.
    func testNewWindowAfterAWakeIsNotCalledOpenedAtLaunch() async {
        addApp(10, "Safari", windows: [(1, rect(150))])
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        s.didWake()
        addApp(10, "Safari", windows: [(5, rect(100))])   // ⌘N, an hour after Safari launched
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), dell90)
        XCTAssertTrue(log().contains("Safari window 5 → its spot on DELL (90% centered), new window"), log())
    }

    /// A new window its app moves while the placement is on another app: the log says it's
    /// still being placed (it was never anywhere to be "put back" to).
    func testPlacementLogSaysPlacingNotPuttingBack() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        seedFreeSpot(s, ninety, on: dell, app: "Notes")
        sys.setDelay = [5: 0.3]                              // Safari goes first, slowly
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        addApp(11, "Notes", windows: [(6, rect(300))], ago: 1)
        s.tick()
        await waitUntil { s.isMainWindow("5") != nil && s.isMainWindow("6") != nil }
        s.tick()
        XCTAssertTrue(s.isBusy, "placing both")
        sys.locked {                                         // Notes nudges its window, no mouse
            let i = sys.windows.firstIndex { $0.id == 6 }!
            sys.windows[i] = CGWindow(id: 6, pid: 11, app: "Notes", title: "Doc", frame: rect(320))
        }
        await waitUntil { !s.isBusy }
        let text = log()
        XCTAssertTrue(text.contains("Notes window 6 moved since the plan with no mouse use: still placing it"), text)
        XCTAssertFalse(text.contains("putting it back"), text)
    }

    /// A keyboard move of a new window while its placement waits on another app: yours wins,
    /// the placement leaves it, and the spot it was being given is free again.
    func testHotkeyMoveDuringAPlacementWins() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        seedFreeSpot(s, ninety, on: dell, app: "Notes")
        sys.setDelay = [4: 0.3]                               // Notes is placed first, slowly
        addApp(9, "Notes", windows: [(4, rect(300))], ago: 1)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        s.tick()
        await waitUntil { s.isMainWindow("4") != nil && s.isMainWindow("5") != nil }
        s.tick()
        XCTAssertTrue(s.isBusy, "placing both")
        s.apply(Selection(pid: 10, winId: 5, quiet: true), placer: .unit(full, .own), label: "Full screen")
        await waitUntil { !s.isBusy && s.snapInFlight.isEmpty }
        let snapped = Geometry.place(full, in: lap.frame)
        XCTAssertEqual(sys.frameOf(5), snapped, "where your key put it")
        XCTAssertEqual(sys.setCount(5), 1, "the placement never moved it")
        let free = spots(s, "Safari").first { Geometry.sameSpot($0.spot, Spot(scr: dell.uuid, unit: ninety)) }
        XCTAssertNotNil(free)
        XCTAssertFalse(s.spots.holders[key]?.values.contains(free?.id ?? "") ?? false, "the spot it was being given is free")
    }

    func testDraggedBeforeSecondSightingIsLeftAndBecomesASpot() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        s.tick()
        await waitUntil { s.isMainWindow("5") != nil }
        drag(5, to: rect(1500))
        s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.frameOf(5), rect(1500), "yours: left where you put it")
        s.tick(); s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.frameOf(5), rect(1500))
        let list = spots(s, "Safari")
        XCTAssertEqual(list.count, 2, "\(list)")
        XCTAssertTrue(list.contains { Geometry.sameSpot($0.spot, place(rect(1500))) }, "\(list)")
        XCTAssertTrue(list.contains { Geometry.sameSpot($0.spot, Spot(scr: dell.uuid, unit: ninety)) }, "the free spot stays")
    }

    func testClickWithoutMovingStillPlaces() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        s.tick()
        await waitUntil { s.isMainWindow("5") != nil }
        sys.locked { sys.mouseUsed = Date() }   // you click into it (its address bar) without moving it
        s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    func testTabSwitchIsNotANewWindow() async {
        addApp(20, "Finder", windows: [(1, rect(100))])
        let s = make()
        seedFreeSpot(s, ninety, on: dell, app: "Finder")
        s.tick()
        await waitUntil { s.isMainWindow("1") != nil }
        // ⌘T (or a click on a background tab): a new window id at the same frame; the old tab leaves the screen.
        sys.locked {
            sys.windows.removeAll { $0.id == 1 }
            sys.offSpace = [1]
            sys.windows.append(CGWindow(id: 2, pid: 20, app: "Finder", title: "Doc", frame: rect(100)))
        }
        await settle(s, 2)
        s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.frameOf(2), rect(100))
        XCTAssertEqual(sys.setCount(2), 0)
        XCTAssertFalse(s.spots.holds(key: key, window: "2"))
    }

    func testScreenChangeMidPlacementFreesItsSpot() async {
        sys.setDelay[5] = 0.5   // a slow app keeps the placement running
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        s.tick()
        await waitUntil { s.isMainWindow("5") != nil }
        s.tick()
        XCTAssertTrue(s.isBusy, "placing")
        let docked = key
        XCTAssertTrue(s.spots.holds(key: docked, window: "5"))
        try? await Task.sleep(nanoseconds: 100_000_000)
        sys.allScreens = [lap]
        s.screensChanged()
        XCTAssertFalse(s.spots.holds(key: docked, window: "5"), "never placed there: the spot is free again")
        await waitUntil { !s.isBusy }
    }

    func testNoFreeSpotLeavesIt() async {
        addApp(10, "Safari", windows: [(1, dell90)])
        let s = make()
        s.spots.record(key: key, bundle: "test.Safari", window: "1", at: Spot(scr: dell.uuid, unit: ninety), now: clock.timeIntervalSince1970)
        addApp(10, "Safari", windows: [(5, rect(100))])
        await settle(s, 5)
        s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.frameOf(5), rect(100))
        XCTAssertEqual(sys.setCount(5), 0)
    }

    func testNeverPlacedLater() async {
        addApp(10, "Safari", windows: [(1, dell90)])
        let s = make()
        s.spots.record(key: key, bundle: "test.Safari", window: "1", at: Spot(scr: dell.uuid, unit: ninety), now: clock.timeIntervalSince1970)
        addApp(10, "Safari", windows: [(5, rect(100))])
        await settle(s, 5)
        close(1)
        s.forgetSpots(existing: sys.allWindowIDs())   // its spot is free now
        for _ in 0..<5 {
            s.tick()
            await waitUntil { !s.isBusy }
        }
        XCTAssertFalse(s.spots.holds(key: key, window: "1"), "the spot was freed")
        XCTAssertEqual(sys.frameOf(5), rect(100), "open a while: never moved because a spot became free")
        XCTAssertEqual(sys.setCount(5), 0)
    }

    func testRefusedMoveFreesItsSpot() async {
        sys.failSet = [5]
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        await settle(s, 5)
        XCTAssertGreaterThan(sys.locked { sys.listCalls[10] ?? 0 }, 1, "it was tried")
        XCTAssertEqual(sys.frameOf(5), rect(100))
        XCTAssertFalse(s.spots.holds(key: key, window: "5"), "not placed: its spot is free again")
        XCTAssertEqual(spots(s, "Safari").count, 1)
    }

    /// A spot counts as used only once a window is in it: a refused move leaves its age alone
    /// (or an unused spot would never age out, and would win "most recent" over spots you use).
    func testRefusedMoveLeavesTheSpotsAgeAlone() async {
        sys.failSet = [5]
        let s = make()
        let old = clock.timeIntervalSince1970 - 1000
        s.spots.record(key: key, bundle: "test.Safari", window: "99", at: Spot(scr: dell.uuid, unit: ninety), now: old)
        s.spots.release(existing: sys.allWindowIDs())
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), rect(100))
        XCTAssertEqual(spots(s, "Safari").first?.used, old)
    }

    func testDialogNotPlaced() async {
        sys.nonStandard = [5]
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        await settle(s, 5)
        XCTAssertEqual(s.isMainWindow("5"), false)
        s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.frameOf(5), rect(100))
        XCTAssertFalse(s.spots.holds(key: key, window: "5"))
    }

    func testWindowsOpenAtStartAfterRestart() async {
        // After a restart: Safari reopened two windows 5 s ago, before Window Shepherd started.
        addApp(10, "Safari", windows: [(5, rect(100)), (6, CGRect(x: 1500, y: 125, width: 2560, height: 775))], ago: 5)
        spotStore.save([key: ["test.Safari": [
            AppSpot(id: "A", scr: lap.uuid, unit: full, used: clock.timeIntervalSince1970 - 100),
            AppSpot(id: "B", scr: dell.uuid, unit: ninety, used: clock.timeIntervalSince1970 - 50),
        ]]])
        spotStore.flush()
        let s = make()
        XCTAssertNotNil(s.firstSeen["5"])
        XCTAssertNotNil(s.firstSeen["6"])
        await waitUntil { s.isMainWindow("5") != nil && s.isMainWindow("6") != nil }
        s.tick()   // counts as their second sighting
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.frameOf(5), Geometry.place(full, in: lap.frame), "nearest spot: the laptop")
        XCTAssertEqual(sys.frameOf(6), dell90)
        let text = log()
        XCTAssertTrue(text.contains("Safari window 5 → its spot on Built-in (Full screen), opened at launch"), text)
        XCTAssertTrue(text.contains("Safari window 6 → its spot on DELL (90% centered), opened at launch"), text)
    }

    func testWindowsOpenAtStartFromAnOldLaunchAreLeft() async {
        addApp(10, "Safari", windows: [(5, rect(100))])   // launched an hour ago
        sys.offSpace = [6]                                // and one on another Space
        spotStore.save([key: ["test.Safari": [
            AppSpot(id: "A", scr: lap.uuid, unit: full, used: clock.timeIntervalSince1970),
            AppSpot(id: "B", scr: dell.uuid, unit: ninety, used: clock.timeIntervalSince1970),
        ]]])
        spotStore.flush()
        let s = make()
        XCTAssertNil(s.firstSeen["5"])
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), rect(100))
        sys.locked {   // you switch to its Space: it was open all along
            sys.offSpace = []
            sys.windows.append(CGWindow(id: 6, pid: 10, app: "Safari", title: "Doc", frame: rect(300)))
        }
        await settle(s, 6)
        s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.frameOf(6), rect(300))
        XCTAssertEqual(sys.setCount(6), 0)
    }

    func testKnownWindowNotPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        // Back from another Space: it has a per-window entry for this setup.
        let spot = place(rect(100))
        s.book.layouts[key, default: [:]]["5"] = LayoutEntry(pid: 10, app: "Safari", scr: spot.scr, unit: spot.unit,
                                                             seen: clock.timeIntervalSince1970)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        await settle(s, 5)
        s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.frameOf(5), rect(100))
        XCTAssertEqual(sys.setCount(5), 0)
    }

    func testRelaunchSoonAfterQuitFillsItsSpot() async {
        addApp(10, "Safari", windows: [(1, dell90)])
        addApp(30, "Finder", windows: [(3, rect(600))])
        let s = make()
        s.spots.record(key: key, bundle: "test.Safari", window: "1", at: Spot(scr: dell.uuid, unit: ninety), now: clock.timeIntervalSince1970)
        await settle(s, 1)
        XCTAssertTrue(s.spots.holds(key: key, window: "1"))
        sys.locked { sys.windows.removeAll { $0.id == 1 }; sys.apps[10] = nil; sys.bundleOf[10] = nil }   // Safari quits
        s.tick()
        addApp(11, "Safari", windows: [(5, rect(100))], ago: 1)   // and reopens a few seconds later
        await settle(s, 5)
        s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(sys.frameOf(5), dell90, "the spot its closed predecessor held")
    }

    func testCloseThenNewWindowFillsItsSpot() async {
        addApp(10, "Safari", windows: [(1, dell90), (2, rect(150))])
        let s = make()
        s.spots.record(key: key, bundle: "test.Safari", window: "1", at: Spot(scr: dell.uuid, unit: ninety), now: clock.timeIntervalSince1970)
        await settle(s, 1)
        close(1)                                          // ⌘W
        s.tick()
        addApp(10, "Safari", windows: [(5, rect(100))])   // ⌘N
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    /// Window Shepherd relaunches (an update, a crash): Safari's one window sits in its only spot.
    func testRelaunchOfWindowShepherdKeepsOccupiedSpotsTaken() async {
        addApp(10, "Safari", windows: [(1, dell90)])
        addApp(30, "Finder", windows: [(3, rect(600))])
        store.save([key: ["1": LayoutEntry(pid: 10, app: "Safari", scr: dell.uuid, unit: ninety, seen: clock.timeIntervalSince1970)]])
        store.flush()
        spotStore.save([key: ["test.Safari": [AppSpot(id: "A", scr: dell.uuid, unit: ninety, used: clock.timeIntervalSince1970)]]])
        spotStore.flush()
        let s = make()
        XCTAssertTrue(s.spots.holds(key: key, window: "1"), "held again at launch")
        await settle(s, 1)
        addApp(10, "Safari", windows: [(5, rect(100))])   // ⌘N
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), rect(100), "not stacked onto the spot window 1 is sitting in")
    }

    /// The app repositions its own new window between sightings (no mouse): it still settles and is placed.
    func testAppSettlingItsOwnWindowIsStillPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        s.tick()
        await waitUntil { s.isMainWindow("5") != nil }
        sys.locked {
            let i = sys.windows.firstIndex { $0.id == 5 }!
            sys.windows[i] = CGWindow(id: 5, pid: 10, app: "Safari", title: "Doc", frame: rect(200))
        }
        for _ in 0..<3 {
            s.tick()
            await waitUntil { !s.isBusy }
        }
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    func testWindowTheAppKeepsMovingIsLeftAfterThreeResets() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        s.tick()
        await waitUntil { s.isMainWindow("5") != nil }
        for x in [200, 300, 400, 500] as [CGFloat] {   // a new spot at every sighting
            sys.locked {
                let i = sys.windows.firstIndex { $0.id == 5 }!
                sys.windows[i] = CGWindow(id: 5, pid: 10, app: "Safari", title: "Doc", frame: rect(x))
            }
            s.tick()
            await waitUntil { !s.isBusy }
        }
        XCTAssertTrue(s.notNew.contains("5"), "left for good")
        for _ in 0..<3 {   // it stops moving: still never placed
            s.tick()
            await waitUntil { !s.isBusy }
        }
        XCTAssertEqual(sys.frameOf(5), rect(500))
        XCTAssertEqual(sys.setCount(5), 0)
    }

    func testScreenChangeForgetsNewWindowsYouDragged() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        s.tick()
        await waitUntil { s.isMainWindow("5") != nil }
        drag(5, to: rect(1500))
        s.tick()
        XCTAssertTrue(s.draggedNew.contains("5"))
        sys.allScreens = [lap]
        s.screensChanged()
        XCTAssertTrue(s.draggedNew.isEmpty, "where macOS puts it now isn't your spot")
        await waitUntil { !s.isBusy }
    }

    /// A new window can be in the window list a moment before it's in its app's own list.
    func testWindowLateToTheAXListIsStillPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        sys.hiddenFromAX = [5]
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        for _ in 0..<2 {
            s.tick()
            await waitUntil { s.kindsInFlight.isEmpty }
        }
        sys.locked { sys.hiddenFromAX = [] }
        for _ in 0..<2 {
            s.tick()
            await waitUntil { s.kindsInFlight.isEmpty && !s.isBusy }
        }
        XCTAssertEqual(s.isMainWindow("5"), true)
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    /// Late to its app's list, so the snapshot recorded where it opened; then the app moves it
    /// itself, and the snapshot sees that move at the tick it's placed. It keeps the spot it's
    /// being placed in: the app's move doesn't add a second one.
    func testAppMovingANewWindowAsItIsPlacedAddsNoSpot() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        clock = clock.addingTimeInterval(120)   // past the guessing period after Window Shepherd started
        sys.hiddenFromAX = [5]
        addApp(10, "Safari", windows: [(5, rect(100))])   // ⌘N, an hour after Safari launched
        for _ in 0..<2 {
            s.tick()
            await waitUntil { s.kindsInFlight.isEmpty }
        }
        XCTAssertNotNil(s.book.layouts[key]?["5"], "the snapshot recorded where it opened")
        sys.locked {
            sys.hiddenFromAX = []
            let i = sys.windows.firstIndex { $0.id == 5 }!
            sys.windows[i] = CGWindow(id: 5, pid: 10, app: "Safari", title: "Doc", frame: rect(200))
        }
        for _ in 0..<3 {
            s.tick()
            await waitUntil { s.kindsInFlight.isEmpty && !s.isBusy }
        }
        XCTAssertEqual(sys.frameOf(5), dell90)
        let list = spots(s, "Safari")
        XCTAssertEqual(list.count, 1, "\(list)")
        XCTAssertTrue(s.spots.holds(key: key, window: "5"))
    }

    /// A sheet (never in its app's own list) is never placed and never becomes a spot.
    func testNewSheetIsNeverPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        sys.hiddenFromAX = [5]
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        for _ in 0..<6 {
            s.tick()
            await waitUntil { s.kindsInFlight.isEmpty && !s.isBusy }
        }
        XCTAssertEqual(s.isMainWindow("5"), false)
        XCTAssertEqual(sys.setCount(5), 0)
        XCTAssertEqual(spots(s, "Safari").count, 1, "only the free spot")
    }

    static let finder = "com.apple.finder"
    func finderSpots(_ s: Shepherd) -> [AppSpot] { s.spots.spots[key]?[Self.finder] ?? [] }

    /// Finder's Get Info panel is a standard window to macOS but has no green full-screen
    /// button: it's left where Finder put it.
    func testFinderGetInfoPanelIsNeverPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, bundle: Self.finder)
        sys.noFullScreenButton = [5]
        addApp(20, "Finder", windows: [(5, rect(100))], bundle: Self.finder)
        await settle(s, 5)
        s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(s.isMainWindow("5"), false)
        XCTAssertEqual(sys.frameOf(5), rect(100))
        XCTAssertEqual(sys.setCount(5), 0)
        XCTAssertFalse(s.spots.holds(key: key, window: "5"))
    }

    /// Dragging a Get Info panel doesn't make its place a Finder spot.
    func testDraggedFinderGetInfoPanelIsNotASpot() async {
        let s = make()
        sys.noFullScreenButton = [5]
        addApp(20, "Finder", windows: [(5, rect(100))], bundle: Self.finder)
        await settle(s, 5)
        clock = clock.addingTimeInterval(120)   // past the guessing period
        drag(5, to: rect(1500))
        for _ in 0..<3 {
            s.tick()
            await waitUntil { s.kindsInFlight.isEmpty && !s.isBusy }
        }
        XCTAssertEqual(sys.frameOf(5), rect(1500))
        XCTAssertEqual(finderSpots(s), [])
    }

    /// Finder busy when asked about the button: asked again, not taken for a panel for good.
    func testFinderWindowWithAnUnreadableButtonIsAskedAgain() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, bundle: Self.finder)
        sys.unreadableButton = [5]
        addApp(20, "Finder", windows: [(5, rect(100))], bundle: Self.finder)
        s.tick()
        await waitUntil { s.kindsInFlight.isEmpty }
        XCTAssertNil(s.isMainWindow("5"), "not known yet")
        sys.locked { sys.unreadableButton = [] }   // Finder answers next time
        s.tick()
        await waitUntil { s.kindsInFlight.isEmpty && s.isMainWindow("5") != nil }
        s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(s.isMainWindow("5"), true)
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    /// A real Finder window (it has the green button) is still placed.
    func testFinderWindowIsStillPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, bundle: Self.finder)
        addApp(20, "Finder", windows: [(5, rect(100))], bundle: Self.finder)
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    /// Only Finder: another app's window without the green button (a Photoshop document) is still placed.
    func testOtherAppsWindowWithoutFullScreenButtonIsStillPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, app: "Photoshop")
        sys.noFullScreenButton = [5]
        addApp(30, "Photoshop", windows: [(5, rect(100))], ago: 1)
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    static let chrome = "com.google.Chrome"

    /// Chrome's profile picker ("Who's using Chrome?") is standard, has the green button and is
    /// resizable, like a browser window; only its title lacks "Google Chrome" (live, 2026-11-24).
    func testChromeProfilePickerIsNeverPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, bundle: Self.chrome)
        sys.axTitles[5] = "Who's using Chrome?"
        addApp(40, "Google Chrome", windows: [(5, rect(100))], bundle: Self.chrome)
        await settle(s, 5)
        s.tick()
        await waitUntil { !s.isBusy }
        XCTAssertEqual(s.isMainWindow("5"), false)
        XCTAssertEqual(sys.frameOf(5), rect(100))
        XCTAssertEqual(sys.setCount(5), 0)
        XCTAssertFalse(s.spots.holds(key: key, window: "5"))
    }

    /// A Chrome browser window (its title names Google Chrome) is placed.
    func testChromeBrowserWindowIsPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, bundle: Self.chrome)
        sys.axTitles[5] = "New Tab - Google Chrome - SakeBomb"
        addApp(40, "Google Chrome", windows: [(5, rect(100))], bundle: Self.chrome)
        await settle(s, 5)
        XCTAssertEqual(s.isMainWindow("5"), true)
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    /// A Chrome window with no title yet is asked again, not taken for a pop-up for good.
    func testChromeWindowWithNoTitleYetIsAskedAgain() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, bundle: Self.chrome)
        addApp(40, "Google Chrome", windows: [(5, rect(100))], bundle: Self.chrome)
        sys.locked { sys.axTitles[5] = "" }
        s.tick()
        await waitUntil { s.kindsInFlight.isEmpty }
        XCTAssertNil(s.isMainWindow("5"), "not known yet")
        sys.locked { sys.axTitles[5] = "New Tab - Google Chrome" }
        s.tick()
        await waitUntil { s.kindsInFlight.isEmpty && s.isMainWindow("5") != nil }
        XCTAssertEqual(s.isMainWindow("5"), true)
    }

    /// The title rule is Chrome's only: another app's window titled without its app name is placed.
    func testOtherAppsWindowWithoutAppNameInTitleIsStillPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        sys.axTitles[5] = "Who's using Safari?"
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    // MARK: document windows open where their app puts them (2026-11-30: one maximized Preview
    // window sent every new Preview window to full screen, though Preview sizes each to its document)

    static let preview = "com.apple.Preview"

    /// Window `id`'s first two sightings and any job, then one more tick (what the snapshot records).
    func settleAndTick(_ s: Shepherd, _ id: UInt32) async {
        await settle(s, id)
        s.tick()
        await waitUntil { !s.isBusy }
    }

    func testPreviewDocumentIsLeftWhereItOpened() async {
        let s = make()
        seedFreeSpot(s, full, on: dell, bundle: Self.preview)
        sys.documentApps = [50]
        sys.documents[5] = "file:///Users/x/a.pdf"
        addApp(50, "Preview", windows: [(5, rect(100))], bundle: Self.preview)
        await settleAndTick(s, 5)
        XCTAssertEqual(sys.frameOf(5), rect(100))
        XCTAssertEqual(sys.setCount(5), 0)
        XCTAssertTrue(s.isDocumentWindow("5"))
        XCTAssertTrue(log().contains("Preview window 5 is a document: left where Preview put it"), log())
    }

    /// Safari is built on the document framework too, but its browser windows show no file.
    func testSafariWindowWithoutDocumentIsPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        sys.documentApps = [10]
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        await ticks(s, 3)   // a document app with no file seen: looked at once more first
        XCTAssertEqual(sys.frameOf(5), dell90)
        XCTAssertFalse(s.isDocumentWindow("5"))
    }

    /// VS Code windows show a file, but VS Code isn't a document-framework app.
    func testFileWindowOfNonDocumentAppIsPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, app: "Code")
        sys.documents[5] = "file:///Users/x/notes.md"
        addApp(30, "Code", windows: [(5, rect(100))], ago: 1)
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    /// A new blank document has no file yet, so nothing of its own to respect.
    func testUntitledDocumentIsPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, app: "TextEdit")
        sys.documentApps = [60]
        addApp(60, "TextEdit", windows: [(5, rect(100))], ago: 1)
        await ticks(s, 3)   // a document app with no file seen: looked at once more first
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    /// VLC isn't built on the document framework; it's on the built-in list instead.
    func testListedAppWindowIsLeftAlone() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, bundle: "org.videolan.vlc")
        addApp(70, "VLC", windows: [(5, rect(100))], bundle: "org.videolan.vlc")
        await settleAndTick(s, 5)
        XCTAssertEqual(sys.frameOf(5), rect(100))
        XCTAssertEqual(sys.setCount(5), 0)
    }

    /// Xcode is built on the document framework, but it's an editor like VS Code (Charles, 2026-11-30).
    func testXcodeWindowIsStillPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, bundle: "com.apple.dt.Xcode")
        sys.documentApps = [80]
        sys.documents[5] = "file:///Users/x/App.xcodeproj/"
        addApp(80, "Xcode", windows: [(5, rect(100))], bundle: "com.apple.dt.Xcode")
        await settle(s, 5)
        XCTAssertEqual(sys.frameOf(5), dell90)
        XCTAssertFalse(s.isDocumentWindow("5"))
    }

    // MARK: code review, 2026-12-01

    /// Ticks until no kind request is in flight, `n` times, then any job finishes.
    func ticks(_ s: Shepherd, _ n: Int) async {
        for _ in 0..<n {
            s.tick()
            await waitUntil { s.kindsInFlight.isEmpty }
        }
        await waitUntil { !s.isBusy }
    }

    /// The app attached the file after the first look: the second look sees it, before placing.
    func testDocumentAttachedLateIsStillLeftAlone() async {
        let s = make()
        seedFreeSpot(s, full, on: dell, bundle: Self.preview)
        sys.documentApps = [50]
        addApp(50, "Preview", windows: [(5, rect(100))], bundle: Self.preview)
        s.tick()
        await waitUntil { s.isMainWindow("5") != nil && s.kindsInFlight.isEmpty }
        sys.locked { sys.documents[5] = "file:///Users/x/big.pages" }
        await ticks(s, 4)
        XCTAssertTrue(s.isDocumentWindow("5"))
        XCTAssertEqual(sys.frameOf(5), rect(100))
        XCTAssertEqual(sys.setCount(5), 0)
    }

    /// Safari is built on the document framework, but a window showing a local file is still a
    /// browser window: placed (Safari is never a document app).
    func testSafariShowingALocalFileIsPlaced() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, bundle: "com.apple.Safari")
        sys.documentApps = [10]
        sys.documents[5] = "file:///Users/x/site/index.html"
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1, bundle: "com.apple.Safari")
        await ticks(s, 3)
        XCTAssertFalse(s.isDocumentWindow("5"))
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    /// VLC (or Photoshop opening a huge file) too busy to answer: it counts as a main window
    /// after the misses, and as a document, since every window of a listed app is one.
    func testListedAppTooBusyToAnswerIsLeftAlone() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell, bundle: "org.videolan.vlc")
        sys.unreadableKind = [5]
        addApp(70, "VLC", windows: [(5, rect(100))], bundle: "org.videolan.vlc")
        await ticks(s, 6)
        XCTAssertEqual(s.isMainWindow("5"), true)
        XCTAssertTrue(s.isDocumentWindow("5"))
        XCTAssertEqual(sys.frameOf(5), rect(100))
    }

    /// An Info.plist that can't be read is tried a few times, not for every window forever.
    func testUnreadablePlistIsReadAtMostThreeTimes() async {
        let s = make()
        sys.documentApps = [50]
        sys.unreadablePlist = [50]
        addApp(50, "Preview", windows: [], bundle: Self.preview)
        for id: UInt32 in 5...10 {
            sys.locked { sys.windows.append(CGWindow(id: id, pid: 50, app: "Preview", title: "", frame: rect(CGFloat(id) * 10))) }
            await ticks(s, 1)
        }
        XCTAssertLessThanOrEqual(sys.usesDocumentsCalls, 3)
    }

    /// A web address (Chrome's windows carry one) isn't a document.
    func testWebAddressIsNotADocument() async {
        let s = make()
        seedFreeSpot(s, ninety, on: dell)
        sys.documentApps = [10]
        sys.documents[5] = "https://example.com/"
        addApp(10, "Safari", windows: [(5, rect(100))], ago: 1)
        await ticks(s, 3)   // a document app with no file seen: looked at once more first
        XCTAssertEqual(sys.frameOf(5), dell90)
    }

    /// Only placement changes: a document window left where it opened is still put back after
    /// an unplug and replug. (A free Preview spot on the laptop: placing it would have sent it there.)
    func testDocumentWindowIsRestoredAfterReplug() async {
        let s = make()
        seedFreeSpot(s, full, on: lap, bundle: Self.preview)
        sys.documentApps = [50]
        sys.documents[5] = "file:///Users/x/a.pdf"
        addApp(50, "Preview", windows: [(5, rect(1100))], bundle: Self.preview)
        await settleAndTick(s, 5)
        sys.allScreens = [lap]
        sys.locked {
            let i = sys.windows.firstIndex { $0.id == 5 }!
            let w = sys.windows[i]
            sys.windows[i] = CGWindow(id: w.id, pid: w.pid, app: w.app, title: w.title, frame: rect(50))
        }
        s.screensChanged()
        await waitUntil { !s.isBusy }
        sys.allScreens = [lap, dell]
        s.tick()
        await waitUntil { !s.isBusy && self.sys.frameOf(5)?.minX ?? 0 > 1000 }
        XCTAssertEqual(sys.frameOf(5)?.minX ?? 0, 1100, accuracy: 0.5)
    }

    /// Reading an app's Info.plist is file access: never on the main thread (it could wait on a disk).
    func testDocumentFrameworkIsReadOffTheMainThread() async {
        let s = make()
        sys.documentApps = [50]
        sys.documents[5] = "file:///Users/x/a.pdf"
        addApp(50, "Preview", windows: [(5, rect(100))], bundle: Self.preview)
        await settleAndTick(s, 5)
        XCTAssertTrue(s.isDocumentWindow("5"))
        XCTAssertEqual(sys.usesDocumentsOnMain, 0)
    }

    /// An Info.plist that couldn't be read is asked again for the next window, not taken as "no".
    func testUnreadablePlistIsAskedAgain() async {
        let s = make()
        sys.documentApps = [50]
        sys.unreadablePlist = [50]
        sys.documents[5] = "file:///Users/x/a.pdf"
        sys.documents[6] = "file:///Users/x/b.pdf"
        addApp(50, "Preview", windows: [(5, rect(100))], bundle: Self.preview)
        await settleAndTick(s, 5)
        XCTAssertFalse(s.isDocumentWindow("5"))
        sys.unreadablePlist = []
        sys.locked { sys.windows.append(CGWindow(id: 6, pid: 50, app: "Preview", title: "", frame: rect(200))) }
        await settleAndTick(s, 6)
        XCTAssertTrue(s.isDocumentWindow("6"))
    }

    func testUnitLabel() {
        XCTAssertEqual(Shepherd.unitLabel(ninety), "90% centered")
        XCTAssertEqual(Shepherd.unitLabel(full), "Full screen")
        XCTAssertEqual(Shepherd.unitLabel(UnitRect(x: 0.2, y: 0.2, w: 0.6, h: 0.6)), "60% centered")
        XCTAssertEqual(Shepherd.unitLabel(UnitRect(x: 0.1, y: 0.052, w: 0.4, h: 0.5)), "10%,5% 40×50%")
    }
}
