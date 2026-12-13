import Foundation

/// Hardware transport buttons as iOS reports them: steering-wheel and headset skip keys arrive as
/// "next track" and "previous track" commands.
public enum RemoteButton: String, Sendable {
    case next
    case previous
}

public enum PressAction: Equatable, Sendable {
    case snip
    case skipForward
    case skipBackward
}

/// Which gesture makes a snip. Whatever is not the trigger keeps its normal skip behaviour.
public enum SnipTrigger: String, Codable, CaseIterable, Sendable {
    /// Two quick presses of ▶▶. A single press still skips forward, after a short wait.
    case doubleNext
    /// Every press of ▶▶ snips. Use this for headsets, which already turn a double click into one "next".
    case singleNext
    case doublePrevious
    case singlePrevious

    public var label: String {
        switch self {
        case .doubleNext: return "Double press ▶▶ (car)"
        case .singleNext: return "Single press ▶▶ (headset double-click)"
        case .doublePrevious: return "Double press ◀◀"
        case .singlePrevious: return "Single press ◀◀"
        }
    }

    var button: RemoteButton {
        switch self {
        case .doubleNext, .singleNext: return .next
        case .doublePrevious, .singlePrevious: return .previous
        }
    }

    var isDouble: Bool { self == .doubleNext || self == .doublePrevious }
}

/// Decides what a button press means. Time is passed in, so the logic is testable without a clock.
///
/// In a double-press mode the first press cannot be acted on immediately: it might be half of a
/// double. `press` then answers `.wait`, and the caller must call `timeout` once that long has
/// passed to collect the deferred single-press action.
public struct PressDetector: Sendable {
    public enum Outcome: Equatable, Sendable {
        case act(PressAction)
        case wait(TimeInterval)
    }

    public var trigger: SnipTrigger
    /// Longest gap between two presses that still counts as a double.
    public var window: TimeInterval
    private var pendingSince: TimeInterval?

    public init(trigger: SnipTrigger = .doubleNext, window: TimeInterval = 0.8) {
        self.trigger = trigger
        self.window = window
    }

    private static func skip(for button: RemoteButton) -> PressAction {
        button == .next ? .skipForward : .skipBackward
    }

    public mutating func press(_ button: RemoteButton, at now: TimeInterval) -> Outcome {
        guard button == trigger.button else {
            return .act(Self.skip(for: button))
        }
        guard trigger.isDouble else {
            return .act(.snip)
        }
        if let first = pendingSince, now - first <= window {
            pendingSince = nil
            return .act(.snip)
        }
        pendingSince = now
        return .wait(window)
    }

    /// Call when a `.wait` has elapsed. Returns the single-press action if no second press arrived.
    public mutating func timeout(at now: TimeInterval) -> PressAction? {
        guard let first = pendingSince, now - first >= window - 0.01 else { return nil }
        pendingSince = nil
        return Self.skip(for: trigger.button)
    }
}
