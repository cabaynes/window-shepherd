import Foundation

/// Bundle IDs Window Shepherd leaves alone entirely — no moves, restores or
/// remembered positions (the menu lists them as left alone). No settings UI yet: edit the defaults,
/// e.g. `defaults write com.windowshepherd.WindowShepherd leaveAloneApps -array com.foo.Bar`.
/// The app re-reads it every tick, so a running copy picks changes up in ~2 s.
public enum LeaveAlone {
    public static let defaultsKey = "leaveAloneApps"

    public static func current(_ defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: defaultsKey) ?? [])
    }

    /// Put an app on the list (`on`) or take it off; returns the new list.
    @discardableResult
    public static func set(_ bundleID: String, _ on: Bool, _ defaults: UserDefaults = .standard) -> Set<String> {
        var list = current(defaults)
        if on { list.insert(bundleID) } else { list.remove(bundleID) }
        defaults.set(list.sorted(), forKey: defaultsKey)
        return list
    }
}
