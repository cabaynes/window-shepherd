import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Key names ↔ virtual key codes, following the current keyboard layout for
/// character keys (like Hammerspoon's hs.keycodes.map). Call from the main thread.
public enum KeyCodes {
    /// Keys whose code doesn't depend on the layout.
    private static let fixed: [String: UInt32] = [
        "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "forwarddelete": 117,
        "help": 114, "home": 115, "pageup": 116, "end": 119, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101,
        "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64,
        "f18": 79, "f19": 80, "f20": 90,
        "pad0": 82, "pad1": 83, "pad2": 84, "pad3": 85, "pad4": 86, "pad5": 87, "pad6": 88, "pad7": 89,
        "pad8": 91, "pad9": 92, "pad.": 65, "pad*": 67, "pad+": 69, "pad/": 75, "pad-": 78, "pad=": 81,
        "padenter": 76, "padclear": 71,
    ]

    private static var byName: [String: UInt32] = [:]
    private static var byCode: [UInt16: String] = [:]
    private static var loaded = false

    public static func code(for key: String) -> UInt32? {
        loadIfNeeded()
        return byName[key]
    }

    public static func name(for code: UInt16) -> String? {
        loadIfNeeded()
        return byCode[code]
    }

    /// Re-read the layout (after the user switches keyboard layouts).
    public static func reload() {
        loaded = false
        loadIfNeeded()
    }

    private static func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        var names: [String: UInt32] = fixed
        var codes: [UInt16: String] = [:]
        for (n, c) in fixed { codes[UInt16(c)] = n }
        let fixedCodes = Set(fixed.values)
        // The layout is fetched once per reload, not once per key.
        if let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
                ?? TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) {
            let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
            data.withUnsafeBytes { raw in
                guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
                for code in UInt16(0)..<128 where !fixedCodes.contains(UInt32(code)) {
                    guard let ch = character(for: code, layout: layout), !ch.isEmpty else { continue }
                    let key = ch.lowercased()
                    if names[key] == nil { names[key] = UInt32(code) }
                    codes[code] = key
                }
            }
        }
        byName = withDigitFallbacks(names)
        byCode = codes
    }

    /// The number row's key codes (ANSI positions; the same physical keys on every Mac keyboard).
    private static let numberRow: [String: UInt32] = [
        "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25, "0": 29,
    ]

    /// A layout whose number row types other characters without ⇧ (AZERTY: & é " ' ( …) has no
    /// key named "1": digits then mean the number-row keys, so the screen keys still bind.
    static func withDigitFallbacks(_ names: [String: UInt32]) -> [String: UInt32] {
        var out = names
        for (digit, code) in numberRow where out[digit] == nil { out[digit] = code }
        return out
    }

    /// The character a key types with no modifiers on `layout`.
    private static func character(for code: UInt16, layout: UnsafePointer<UCKeyboardLayout>) -> String? {
        var dead: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var len = 0
        let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                    OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &len, &chars)
        guard status == noErr, len > 0 else { return nil }
        let s = String(utf16CodeUnits: chars, count: len)
        return s.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control }) ? s : nil
    }
}

public func carbonModifiers(_ m: Set<Mod>) -> UInt32 {
    var out = 0
    if m.contains(.cmd) { out |= cmdKey }
    if m.contains(.shift) { out |= shiftKey }
    if m.contains(.alt) { out |= optionKey }
    if m.contains(.ctrl) { out |= controlKey }
    return UInt32(out)
}

public func mods(fromCarbon c: UInt32) -> Set<Mod> {
    var m = Set<Mod>()
    if c & UInt32(cmdKey) != 0 { m.insert(.cmd) }
    if c & UInt32(shiftKey) != 0 { m.insert(.shift) }
    if c & UInt32(optionKey) != 0 { m.insert(.alt) }
    if c & UInt32(controlKey) != 0 { m.insert(.ctrl) }
    return m
}

public func mods(fromCGFlags f: CGEventFlags) -> Set<Mod> {
    var m = Set<Mod>()
    if f.contains(.maskCommand) { m.insert(.cmd) }
    if f.contains(.maskShift) { m.insert(.shift) }
    if f.contains(.maskAlternate) { m.insert(.alt) }
    if f.contains(.maskControl) { m.insert(.ctrl) }
    return m
}

/// ⌘Q (no other modifier) by the character the layout types, not the key's position:
/// on AZERTY the QWERTY Q key types A. `name` maps a key code to that character.
public func isQuitShortcut(code: UInt16, flags: CGEventFlags, name: (UInt16) -> String? = { KeyCodes.name(for: $0) }) -> Bool {
    mods(fromCGFlags: flags) == [.cmd] && name(code) == "q"
}
