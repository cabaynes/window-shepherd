// Watch window frames as Window Shepherd sees them, every 50 ms, logging each change.
// Usage: swift scripts/watch-windows.swift <seconds> "<App name>" ["<App name>"...] > frames.log
// Needs no permission (CoreGraphics window list), so Claude's shell can run it while you act.
// 2026-12-17: showed minimize animations pass through ~60 ms frames (never learned) and quit shrinks nothing.
import Foundation
import CoreGraphics

// Same filter as CGWindow.parse: on screen, layer 0, both sides > 80 pt ("not counted" otherwise).
let apps = Set(CommandLine.arguments.dropFirst(2))
let seconds = Double(CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "") ?? 180
let start = Date()
var last: [UInt32: String] = [:]
let fmt = DateFormatter(); fmt.dateFormat = "HH:mm:ss.SSS"
func stamp() -> String { fmt.string(from: Date()) }
print("\(stamp()) watching \(apps.sorted()) for \(seconds) s"); fflush(stdout)
while Date().timeIntervalSince(start) < seconds {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var now: [UInt32: String] = [:]
    for w in list {
        guard let owner = w[kCGWindowOwnerName as String] as? String, apps.contains(owner),
              let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let b = w[kCGWindowBounds as String] as? [String: Any],
              let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
        let layer = w[kCGWindowLayer as String] as? Int ?? -1
        let alpha = w[kCGWindowAlpha as String] as? Double ?? -1
        let counts = layer == 0 && r.width > 80 && r.height > 80
        now[id] = "\(owner) \(id) layer \(layer) alpha \(String(format: "%.2f", alpha)) "
            + "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))" + (counts ? "" : "  (not counted)")
    }
    for (id, s) in now where last[id] != s { print("\(stamp())  \(s)") }
    for id in last.keys where now[id] == nil { print("\(stamp())  window \(id) gone from screen") }
    fflush(stdout)
    last = now
    usleep(50_000)
}
print("\(stamp()) done")
