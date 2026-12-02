import Foundation

/// Which key set the pad currently shows. Switched by the `fn` key.
public enum PadMode: Sendable {
    case numeric, function
    public var toggled: PadMode { self == .numeric ? .function : .numeric }
}

public struct PadKey: Equatable, Identifiable, Sendable {
    public enum Action: Equatable, Sendable {
        case press
        case toggleFunctionMode
    }
    public let label: String
    public let keyCode: UInt16
    public let column: Int
    public let row: Int
    public var columns: Int = 1
    public var rows: Int = 1
    public var action: Action = .press
    public var id: UInt16 { keyCode }
    public var isOperation: Bool { action == .toggleFunctionMode || [51, 75, 67, 69, 76].contains(keyCode) }
    /// Function keys are posted without the numeric-pad flag.
    public var isFunctionKey: Bool { Self.functionKeys.contains { $0.keyCode == keyCode } }

    public static let columnCount = 5
    public static let rowCount = 4
    /// kVK_Function. Only used as a unique id; the key never produces an event.
    public static let fnKeyCode: UInt16 = 63
    private static let fnKey = PadKey(label: "fn", keyCode: fnKeyCode, column: 4, row: 1, action: .toggleFunctionMode)
    // When adding a key here, update KeypadTests and the left-layout mapping in KeypadLayout.
    public static let all: [PadKey] = [
        .init(label: "7", keyCode: 89, column: 0, row: 0),
        .init(label: "8", keyCode: 91, column: 1, row: 0),
        .init(label: "9", keyCode: 92, column: 2, row: 0),
        .init(label: "4", keyCode: 86, column: 0, row: 1),
        .init(label: "5", keyCode: 87, column: 1, row: 1),
        .init(label: "6", keyCode: 88, column: 2, row: 1),
        .init(label: "1", keyCode: 83, column: 0, row: 2),
        .init(label: "2", keyCode: 84, column: 1, row: 2),
        .init(label: "3", keyCode: 85, column: 2, row: 2),
        .init(label: "0", keyCode: 82, column: 0, row: 3, columns: 2),
        .init(label: ".", keyCode: 65, column: 2, row: 3),
        .init(label: "⌫", keyCode: 51, column: 3, row: 0),
        .init(label: "÷", keyCode: 75, column: 4, row: 0),
        .init(label: "×", keyCode: 67, column: 3, row: 1),
        fnKey,
        .init(label: "+", keyCode: 69, column: 3, row: 2, rows: 2),
        .init(label: "↵", keyCode: 76, column: 4, row: 2, rows: 2)
    ]
    /// F1–F12 (ANSI virtual key codes) in a 3×4 block; `fn` stays in place to return.
    public static let functionKeys: [PadKey] = [
        ("F1", 122), ("F2", 120), ("F3", 99),
        ("F4", 118), ("F5", 96), ("F6", 97),
        ("F7", 98), ("F8", 100), ("F9", 101),
        ("F10", 109), ("F11", 103), ("F12", 111)
    ].enumerated().map { index, item in
        PadKey(label: item.0, keyCode: UInt16(item.1), column: index % 3, row: index / 3)
    }
    public static let functionModeAll: [PadKey] = functionKeys + [fnKey]

    // Hardware coordinates have their origin at the bottom left.
    public static func at(x: Double, y: Double, layout: KeypadLayout = .right, mode: PadMode = .numeric) -> PadKey? {
        guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { return nil }
        let column = min(columnCount - 1, Int(x * Double(columnCount)))
        let row = min(rowCount - 1, Int((1 - y) * Double(rowCount)))
        return layout.keys(in: mode).first { column >= $0.column && column < $0.column + $0.columns &&
            row >= $0.row && row < $0.row + $0.rows }
    }
}

public enum KeypadLayout: String, CaseIterable, Sendable {
    case left, right
    private static func mirrored(_ keys: [PadKey]) -> [PadKey] {
        keys.map {
            PadKey(label: $0.label, keyCode: $0.keyCode, column: $0.column + ($0.isOperation ? -3 : 2),
                         row: $0.row, columns: $0.columns, rows: $0.rows, action: $0.action)
        }
    }
    private static let leftKeys = mirrored(PadKey.all)
    private static let leftFunctionKeys = mirrored(PadKey.functionModeAll)
    public var keys: [PadKey] { keys(in: .numeric) }
    public func keys(in mode: PadMode) -> [PadKey] {
        switch (self, mode) {
        case (.right, .numeric): return PadKey.all
        case (.left, .numeric): return Self.leftKeys
        case (.right, .function): return PadKey.functionModeAll
        case (.left, .function): return Self.leftFunctionKeys
        }
    }
    public func center(of label: String) -> PadPoint {
        let key = keys.first { $0.label == label }!
        return PadPoint(x: (Double(key.column) + Double(key.columns) / 2) / Double(PadKey.columnCount),
                        y: 1 - (Double(key.row) + Double(key.rows) / 2) / Double(PadKey.rowCount))
    }
}

public struct Touch: Sendable {
    public let id: Int32
    public let x: Double
    public let y: Double
    public init(id: Int32, x: Double, y: Double) { self.id = id; self.x = x; self.y = y }
}

/// Emits once at lift-off. A swipe, long press, or extra finger cancels the entire gesture.
public struct TapRecognizer {
    public private(set) var beganKey: PadKey?
    private var start: Touch?
    private var key: PadKey?
    private var lastKey: PadKey?
    private var beganAt: Double = 0
    private var cancelled = false
    public var maximumDuration: Double = 0.45
    public var maximumTravel: Double = 0.055
    public var confirmAtLiftOff = false
    public var layout: KeypadLayout
    public var mode: PadMode = .numeric
    public init(layout: KeypadLayout = .right) { self.layout = layout }

    public mutating func reset(waitForLift: Bool = false) {
        start = nil; key = nil; lastKey = nil; beganKey = nil; cancelled = waitForLift
    }

    public mutating func process(_ touches: [Touch], at timestamp: Double) -> PadKey? {
        beganKey = nil
        guard timestamp.isFinite else { reset(waitForLift: true); return nil }
        if touches.isEmpty {
            defer { reset() }
            let duration = timestamp - beganAt
            if confirmAtLiftOff {
                guard start != nil, !cancelled, duration >= 0.025 else { return nil }
                return lastKey
            } else {
                guard start != nil, !cancelled, duration >= 0.025, duration <= maximumDuration else { return nil }
                return key
            }
        }
        guard touches.count == 1, !cancelled else { cancelled = true; return nil }
        let touch = touches[0]
        guard let currentKey = PadKey.at(x: touch.x, y: touch.y, layout: layout, mode: mode) else {
            if !confirmAtLiftOff { cancelled = true }
            lastKey = nil
            return nil
        }
        if let first = start {
            if confirmAtLiftOff {
                if touch.id != first.id || timestamp < beganAt {
                    cancelled = true
                }
            } else {
                let distance = hypot(touch.x - first.x, touch.y - first.y)
                if touch.id != first.id || currentKey != key || distance > maximumTravel ||
                    timestamp < beganAt || timestamp - beganAt > maximumDuration { cancelled = true }
            }
        } else {
            start = touch; key = currentKey; beganAt = timestamp
            beganKey = currentKey
        }
        lastKey = currentKey
        return nil
    }
}
