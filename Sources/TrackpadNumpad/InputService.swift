import AppKit
import ApplicationServices
import Carbon
import CTrackpad
import TrackpadCore

final class TouchStream {
    let receive: ([Touch], Double) -> Void
    init(receive: @escaping ([Touch], Double) -> Void) { self.receive = receive }

    func start() -> Bool {
        TPStart({ pointer, count, timestamp, context in
            guard let context else { return }
            let stream = Unmanaged<TouchStream>.fromOpaque(context).takeUnretainedValue()
            let touches = (0..<Int(count)).compactMap { index -> Touch? in
                guard let item = pointer?[index] else { return nil }
                return Touch(id: item.identifier, x: Double(item.x), y: Double(item.y))
            }
            // Framework-owned memory must be copied before this callback returns.
            DispatchQueue.main.async { stream.receive(touches, timestamp) }
        }, Unmanaged.passUnretained(self).toOpaque())
    }
    func stop() { TPStop() }
}

final class InputService {
    private var earlyTap: CFMachPort?
    private var earlySource: CFRunLoopSource?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var clicks = ClickFilter()
    private var lastTrackpadTouch = -Double.infinity
    var frozenCursorPosition: CGPoint?
    private let screenZoom = ScreenZoomSuppression()
    private var threeFingerDrag = ThreeFingerDragSuppression()
    var blocksSystemGestures = false {
        didSet {
            screenZoom.update(enabled: blocksSystemGestures)
            if !blocksSystemGestures { threeFingerDrag.reset() }
        }
    }
    var onEscape: (() -> Void)?
    var onFailure: (() -> Void)?
    var onPhysicalClick: (() -> Void)?

    func updateTouches(_ touches: [Touch]) {
        if !touches.isEmpty { lastTrackpadTouch = ProcessInfo.processInfo.systemUptime }
        threeFingerDrag.update(contactCount: touches.count, enabled: blocksSystemGestures)
    }

    func start() -> Bool {
        guard tap == nil else { return true }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp,
            .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel, .keyDown]
        // Quartz does not expose names for these WindowServer gesture events.
        // 29: gesture envelope, 30: Dock control/magnification, 31: fluid swipe.
        // See https://github.com/oomol-lab/dockswipe for the Dock event pathway.
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
            | SystemGestureFilter.eventMask
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let service = Unmanaged<InputService>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    NSLog("[NumpadLuma] Event tap disabled: \(type.rawValue) (timeout=\(CGEventType.tapDisabledByTimeout.rawValue), user=\(CGEventType.tapDisabledByUserInput.rawValue)). Re-enabling.")
                    if let port = service.tap { CGEvent.tapEnable(tap: port, enable: true) }
                    return Unmanaged.passUnretained(event)
                }
                if type == .keyDown {
                    if event.getIntegerValueField(.keyboardEventKeycode) == 53 {
                        service.onEscape?()
                        return nil
                    }
                    return Unmanaged.passUnretained(event)
                }
                if SystemGestureFilter.isGesture(type.rawValue) {
                    // Gate on mode, not asynchronous raw contact counts: the
                    // WindowServer can deliver the first gesture before touches.
                    return service.blocksSystemGestures ? nil : Unmanaged.passUnretained(event)
                }
                let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
                switch type {
                case .mouseMoved:
                    // Warp cursor back to frozen position on every move event.
                    if let pos = service.frozenCursorPosition {
                        CGWarpMouseCursorPosition(pos)
                    }
                    return nil
                case .leftMouseDown, .rightMouseDown, .otherMouseDown,
                     .leftMouseUp, .rightMouseUp, .otherMouseUp,
                     .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                    return nil
                default:
                    return nil
                }
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        guard let runSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port); return false
        }
        // Screen zoom can consume scroll/gesture packets before session taps.
        // Filter at the HID head as well, without moving ordinary key/click handling.
        let earlyMask = SystemGestureFilter.eventMask | (CGEventMask(1) << CGEventType.scrollWheel.rawValue)
        guard let early = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: earlyMask, callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let service = Unmanaged<InputService>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    service.onFailure?()
                    return Unmanaged.passUnretained(event)
                }
                return service.blocksSystemGestures ? nil : Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
            let earlyRunSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, early, 0) else {
                CFMachPortInvalidate(port); return false
        }
        earlyTap = early; earlySource = earlyRunSource
        CFRunLoopAddSource(CFRunLoopGetMain(), earlyRunSource, .commonModes)
        CGEvent.tapEnable(tap: early, enable: true)
        tap = port; source = runSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        // Freeze the cursor at its current position.
        frozenCursorPosition = NSEvent.mouseLocation
        // Convert from bottom-left (AppKit) to top-left (CG) coordinates.
        if let screen = NSScreen.main {
            frozenCursorPosition = CGPoint(x: frozenCursorPosition!.x,
                                           y: screen.frame.height - frozenCursorPosition!.y)
        }
        CGAssociateMouseAndMouseCursorPosition(0)
        return true
    }

    func stop() {
        frozenCursorPosition = nil
        CGAssociateMouseAndMouseCursorPosition(1)
        screenZoom.restore()
        if let earlyTap { CGEvent.tapEnable(tap: earlyTap, enable: false); CFMachPortInvalidate(earlyTap) }
        if let earlySource { CFRunLoopRemoveSource(CFRunLoopGetMain(), earlySource, .commonModes) }
        earlyTap = nil; earlySource = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
        clicks.reset(); lastTrackpadTouch = -Double.infinity
        threeFingerDrag.reset(); blocksSystemGestures = false
    }

    func send(_ key: PadKey) {
        let source = CGEventSource(stateID: .privateState)
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key.keyCode, keyDown: isDown)
            // Function keys carry no flags: posted at the HID level they reach the focused app
            // (e.g. games) as plain F-keys instead of being remapped to media keys.
            event?.flags = (key.keyCode == 51 || key.isFunctionKey) ? [] : .maskNumericPad
            event?.post(tap: .cghidEventTap)
        }
    }
    deinit { stop() }
}

// MARK: - Custom Shortcut

struct CustomShortcut: Codable, Equatable {
    enum Kind: String, Codable {
        case rightModifierChord  // Original: Right ⌘ + Right ⌥
        case keyCombo            // Modifier flags + key code
        case modifierChord       // Device-specific modifier bits only (e.g. Right ⌘ + Right ⌥)
    }
    var kind: Kind
    var keyCode: UInt16      // Only used for .keyCombo
    var modifiers: UInt64    // CGEventFlags for .keyCombo; device-specific bits for .modifierChord; ignored for .rightModifierChord

    static let defaultShortcut = CustomShortcut(kind: .rightModifierChord, keyCode: 0, modifiers: 0)

    // Device-specific modifier bits from IOLLEvent.h
    static let deviceLeftControl:  UInt64 = 0x0001
    static let deviceLeftShift:    UInt64 = 0x0002
    static let deviceRightShift:   UInt64 = 0x0004
    static let deviceLeftCommand:  UInt64 = 0x0008
    static let deviceRightCommand: UInt64 = 0x0010
    static let deviceLeftOption:   UInt64 = 0x0020
    static let deviceRightOption:  UInt64 = 0x0040
    static let deviceRightControl: UInt64 = 0x2000
    static let deviceModifierMask: UInt64 = 0x0001 | 0x0002 | 0x0004 | 0x0008 | 0x0010 | 0x0020 | 0x0040 | 0x2000

    var displayString: String {
        switch kind {
        case .rightModifierChord:
            return "Right ⌘ + Right ⌥"
        case .modifierChord:
            return Self.modifierChordDisplay(modifiers)
        case .keyCombo:
            var parts: [String] = []
            let flags = CGEventFlags(rawValue: modifiers)
            if flags.contains(.maskControl) { parts.append("⌃") }
            if flags.contains(.maskAlternate) { parts.append("⌥") }
            if flags.contains(.maskShift) { parts.append("⇧") }
            if flags.contains(.maskCommand) { parts.append("⌘") }
            let keyName = Self.keyName(for: keyCode)
            parts.append(keyName)
            return parts.joined(separator: "")
        }
    }

    static func modifierChordDisplay(_ bits: UInt64) -> String {
        var parts: [String] = []
        if bits & deviceLeftControl  != 0 { parts.append("Left ⌃") }
        if bits & deviceRightControl != 0 { parts.append("Right ⌃") }
        if bits & deviceLeftShift    != 0 { parts.append("Left ⇧") }
        if bits & deviceRightShift   != 0 { parts.append("Right ⇧") }
        if bits & deviceLeftOption   != 0 { parts.append("Left ⌥") }
        if bits & deviceRightOption  != 0 { parts.append("Right ⌥") }
        if bits & deviceLeftCommand  != 0 { parts.append("Left ⌘") }
        if bits & deviceRightCommand != 0 { parts.append("Right ⌘") }
        return parts.isEmpty ? "?" : parts.joined(separator: " + ")
    }

    static func deviceModifierCount(_ bits: UInt64) -> Int {
        var n = 0; var b = bits & deviceModifierMask
        while b != 0 { n += 1; b &= b - 1 }
        return n
    }

    // ANSI key code → display name (covers full keyboard)
    private static let keyNames: [UInt16: String] = [
        // Letters
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
        8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
        16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
        23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
        30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P",
        37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\",
        43: ",", 44: "/", 45: "N", 46: "M", 47: ".",
        50: "`", 10: "§",
        // Special keys
        36: "↩︎", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋",
        76: "⌤", 96: "F5", 97: "F6", 98: "F7", 99: "F3",
        100: "F8", 101: "F9", 103: "F11", 105: "F13",
        107: "F14", 109: "F10", 111: "F12", 113: "F15",
        114: "Help", 115: "↖︎", 116: "⇞", 117: "⌦",
        118: "F4", 119: "↘︎", 120: "F2", 121: "⇟",
        122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑",
        // Numpad
        65: "Num.", 67: "Num*", 69: "Num+", 71: "Clear",
        75: "Num/", 78: "Num-",
        82: "Num0", 83: "Num1", 84: "Num2", 85: "Num3",
        86: "Num4", 87: "Num5", 88: "Num6", 89: "Num7",
        91: "Num8", 92: "Num9",
        // JIS specific
        93: "¥", 94: "_",
    ]

    private static func layoutData(for source: TISInputSource) -> Data? {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        return unsafeBitCast(ptr, to: CFData.self) as Data
    }

    private static func translateKey(_ keyCode: UInt16, layout: Data) -> String? {
        return layout.withUnsafeBytes { raw -> String? in
            guard let base = raw.baseAddress else { return nil }
            let layoutPtr = base.assumingMemoryBound(to: UCKeyboardLayout.self)
            var deadKeyState: UInt32 = 0
            var length: Int = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(
                layoutPtr, keyCode, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                UInt32(kUCKeyTranslateNoDeadKeysBit), &deadKeyState, 4, &length, &chars)
            guard status == noErr, length > 0 else { return nil }
            let name = String(utf16CodeUnits: chars, count: length)
            guard !name.unicodeScalars.allSatisfy({ CharacterSet.controlCharacters.contains($0) }) else { return nil }
            return name.uppercased()
        }
    }

    static func keyName(for keyCode: UInt16) -> String {
        // Try layout-aware name first.
        if let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
           let data = layoutData(for: source),
           let name = translateKey(keyCode, layout: data) { return name }
        if let source = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue(),
           let data = layoutData(for: source),
           let name = translateKey(keyCode, layout: data) { return name }
        // Fall back to hardcoded ANSI table.
        return keyNames[keyCode] ?? "Key\(keyCode)"
    }

    static func load() -> CustomShortcut {
        guard let data = UserDefaults.standard.data(forKey: "activationShortcut"),
              let shortcut = try? JSONDecoder().decode(CustomShortcut.self, from: data) else {
            return .defaultShortcut
        }
        return shortcut
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: "activationShortcut")
    }
}

final class ActivationShortcut {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var chord = RightModifierChord()
    private var modifierChordActive = false
    var shortcut = CustomShortcut.load() {
        didSet {
            shortcut.save()
            chord.reset()
            modifierChordActive = false
        }
    }
    var action: (() -> Void)?
    var suspended = false

    func start() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let flagsMask = CGEventMask(1) << CGEventType.flagsChanged.rawValue
        let keyMask = CGEventMask(1) << CGEventType.keyDown.rawValue
        let eventMask: CGEventMask = switch shortcut.kind {
        case .rightModifierChord, .modifierChord:
            flagsMask
        case .keyCombo:
            keyMask | flagsMask
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: eventMask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let shortcutObj = Unmanaged<ActivationShortcut>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    shortcutObj.chord.reset()
                    shortcutObj.modifierChordActive = false
                    if let tap = shortcutObj.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                    return Unmanaged.passUnretained(event)
                }
                switch shortcutObj.shortcut.kind {
                case .rightModifierChord:
                    if type == .flagsChanged, shortcutObj.chord.update(flags: event.flags.rawValue),
                       !shortcutObj.suspended {
                        DispatchQueue.main.async { shortcutObj.action?() }
                    }
                case .modifierChord:
                    if type == .flagsChanged {
                        let current = event.flags.rawValue & CustomShortcut.deviceModifierMask
                        let required = shortcutObj.shortcut.modifiers
                        let matched = current == required
                        if matched && !shortcutObj.modifierChordActive && !shortcutObj.suspended {
                            DispatchQueue.main.async { shortcutObj.action?() }
                        }
                        shortcutObj.modifierChordActive = matched
                    }
                case .keyCombo:
                    if type == .keyDown && !shortcutObj.suspended {
                        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                        let modifierMask: UInt64 = CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue
                            | CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskControl.rawValue
                        let currentMods = event.flags.rawValue & modifierMask
                        let expectedMods = shortcutObj.shortcut.modifiers & modifierMask
                        if keyCode == shortcutObj.shortcut.keyCode && currentMods == expectedMods {
                            DispatchQueue.main.async { shortcutObj.action?() }
                            return nil // Consume the event so it doesn't reach the focused app
                        }
                    }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port); return
        }
        self.tap = port; self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    func stop() {
        if let tap { CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil; chord.reset()
    }

    func restart() {
        stop()
        start()
    }

    deinit { stop() }
}
