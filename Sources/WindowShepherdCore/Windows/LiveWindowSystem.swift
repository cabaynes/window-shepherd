import AppKit
import ApplicationServices

/// The private call every window manager uses to match an Accessibility
/// window to its CoreGraphics window number.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Any single question to an app gives up after this long.
public let axTimeout: Float = 0.5

final class AXWindow: WindowHandle {
    /// Apps whose enhanced UI a move has switched off (logged once each).
    nonisolated(unsafe) private static var flipped = Set<pid_t>()
    private static let flippedLock = NSLock()
    static func firstFlip(_ pid: pid_t) -> Bool {
        flippedLock.lock(); defer { flippedLock.unlock() }
        return flipped.insert(pid).inserted
    }
    static let enhanced = "AXEnhancedUserInterface" as CFString

    /// Off if on; true if it was on.
    static func enhancedOff(_ pid: pid_t) -> Bool {
        let app = LiveWindowSystem.appElement(pid)
        var ref: CFTypeRef?
        let wasOn = AXUIElementCopyAttributeValue(app, enhanced, &ref) == .success && (ref as? Bool) == true
        guard wasOn else { return false }
        AXUIElementSetAttributeValue(app, enhanced, kCFBooleanFalse)
        if firstFlip(pid) {
            Log.info("\(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)") has enhanced UI on: switching it off while moving its windows")
        }
        return true
    }

    static func enhancedOn(_ pid: pid_t) {
        AXUIElementSetAttributeValue(LiveWindowSystem.appElement(pid), enhanced, kCFBooleanTrue)
    }

    let element: AXUIElement
    init(_ e: AXUIElement) {
        element = e
        AXUIElementSetMessagingTimeout(e, axTimeout)   // a timeout applies only to the element it's set on
    }

    var windowID: UInt32? {
        var id = CGWindowID(0)
        return _AXUIElementGetWindow(element, &id) == .success ? id : nil
    }

    func frame() -> CGRect? {
        guard let p: CGPoint = value(kAXPositionAttribute, .cgPoint),
              let s: CGSize = value(kAXSizeAttribute, .cgSize) else { return nil }
        return CGRect(origin: p, size: s)
    }

    /// See `applyFrame`. Only a failed move counts as failure; fixed-size
    /// windows refuse sizes.
    func setFrame(_ r: CGRect) throws {
        // An app with "enhanced user interface" on (switched on by dictation
        // and assistive tools) animates every move and drops a position set
        // mid-animation: Chrome kept the new size but not the new screen
        // (live, 2026-10-20). Off for the move, back on after, as Rectangle does.
        // A bulk move switches it off once for all of an app's windows (`appStep`); then
        // this finds it off and only reads it.
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let wasOn = Self.enhancedOff(pid)
        defer { if wasOn { Self.enhancedOn(pid) } }
        var err = AXError.success
        let moved = applyFrame(r,
                       setSize: { set(kAXSizeAttribute, $0) },
                       setPosition: { err = set(kAXPositionAttribute, $0); return err == .success },
                       read: frame,
                       canResize: { isResizable },
                       pause: { Thread.sleep(forTimeInterval: $0) })
        if !moved { throw AXFailure(code: err.rawValue) }
    }

    var isStandard: Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &ref) == .success,
              let s = ref as? String else { return nil }
        return s == kAXStandardWindowSubrole
    }

    var isFullScreen: Bool {
        var ref: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, "AXFullScreen" as CFString, &ref) == .success && (ref as? Bool) == true
    }

    var title: String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    var hasFullScreenButton: Bool? {
        var ref: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, kAXFullScreenButtonAttribute as CFString, &ref) {
        case .success: return ref != nil
        case .noValue, .attributeUnsupported: return false   // the window has none
        default: return nil                                  // no answer (busy, timed out): ask again
        }
    }

    var document: String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXDocumentAttribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    var isResizable: Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &settable) == .success
            && settable.boolValue
    }

    private func value<T>(_ attr: String, _ type: AXValueType) -> T? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let v = ref, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        let ax = v as! AXValue
        let out = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { out.deallocate() }
        return AXValueGetValue(ax, type, out) ? out.pointee : nil
    }

    @discardableResult
    private func set(_ attr: String, _ point: CGPoint) -> AXError {
        var p = point
        guard let v = AXValueCreate(.cgPoint, &p) else { return .failure }
        return AXUIElementSetAttributeValue(element, attr as CFString, v)
    }

    @discardableResult
    private func set(_ attr: String, _ size: CGSize) -> AXError {
        var s = size
        guard let v = AXValueCreate(.cgSize, &s) else { return .failure }
        return AXUIElementSetAttributeValue(element, attr as CFString, v)
    }
}

/// The real thing: CoreGraphics for the fast inventory, Accessibility for
/// moving. Invariant: every element we talk to has the 0.5 s messaging
/// timeout — the system-wide element (the default for all) and, as a second
/// guard, each app and window element we create.
public final class LiveWindowSystem: WindowSystem {
    /// The monitor callback can run off the main thread; every access is locked.
    private let mouseLock = NSLock()
    private var mouseUsed: Date?
    private var mouseDragged: Date?
    /// The window the left button last went down on, and recent drags by the window they began on.
    private var downWindow = 0
    private var dragsByWindow: [UInt32: Date] = [:]
    private var mouseMonitor: Any?

    public init() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), axTimeout)
        // Only notes the time: nothing here can slow the Mac.
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged]) { [weak self] event in
            guard let self else { return }
            let now = Date()
            self.mouseLock.lock()
            self.mouseUsed = now
            if event.type == .leftMouseDown {
                // One window-server lookup per click: which window is under the mouse.
                self.downWindow = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
            } else {
                self.mouseDragged = now
                if self.downWindow > 0 {
                    if self.dragsByWindow.count > 50 { self.dragsByWindow = self.dragsByWindow.filter { now.timeIntervalSince($0.value) < 120 } }
                    self.dragsByWindow[UInt32(self.downWindow)] = now
                }
            }
            self.mouseLock.unlock()
        }
    }

    public func lastMouseUse() -> Date? { mouseLock.lock(); defer { mouseLock.unlock() }; return mouseUsed }
    public func lastMouseDrag() -> Date? { mouseLock.lock(); defer { mouseLock.unlock() }; return mouseDragged }
    public func lastMouseDrag(of id: UInt32) -> Date? { mouseLock.lock(); defer { mouseLock.unlock() }; return dragsByWindow[id] }
    public func enhancedUIOff(pid: pid_t) -> Bool { AXWindow.enhancedOff(pid) }
    public func enhancedUIOn(pid: pid_t) { AXWindow.enhancedOn(pid) }

    public func visibleWindows() -> [CGWindow] { CGWindow.current() }
    public func allWindowIDs() -> Set<UInt32> { CGWindow.allIDs() }
    public func screens() -> [ScreenInfo] { Screens.live() }
    public func mainScreen() -> ScreenInfo? { Screens.main(in: Screens.live()) }
    public func frontmostPID() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    public func runningApps() -> [pid_t: String] {
        var out: [pid_t: String] = [:]
        for a in NSWorkspace.shared.runningApplications { out[a.processIdentifier] = a.localizedName ?? "?" }
        return out
    }

    public func isRunning(bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    public func appName(pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.localizedName }

    public func bundleID(pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }
    public func usesDocuments(pid: pid_t) -> Bool? {
        guard let url = NSRunningApplication(processIdentifier: pid)?.bundleURL,
              let info = Bundle(url: url)?.infoDictionary else { return nil }
        let types = info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        return types.contains { $0["NSDocumentClass"] != nil }
    }

    public func bundleID(appName: String) -> String? {
        if let a = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == appName }),
           let id = a.bundleIdentifier { return id }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications",
                       "/System/Applications/Utilities", home + "/Applications"]
        return folders.lazy.compactMap { Bundle(path: "\($0)/\(appName).app")?.bundleIdentifier }.first
    }

    public func launchDate(pid: pid_t) -> Date? { NSRunningApplication(processIdentifier: pid)?.launchDate }

    static func appElement(_ pid: pid_t) -> AXUIElement {
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, axTimeout)
        return e
    }

    public func appWindows(pid: pid_t) throws -> [WindowHandle] {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(Self.appElement(pid), kAXWindowsAttribute as CFString, &ref)
        guard err == .success else { throw AXFailure(code: err.rawValue) }
        return (ref as? [AXUIElement] ?? []).map(AXWindow.init)
    }

    public func focusedWindow(pid: pid_t) -> WindowHandle? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(Self.appElement(pid), kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let v = ref, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXWindow(v as! AXUIElement)
    }

    public func activate(pid: pid_t) {
        DispatchQueue.main.async {
            NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
        }
        AXUIElementSetAttributeValue(Self.appElement(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }
}
