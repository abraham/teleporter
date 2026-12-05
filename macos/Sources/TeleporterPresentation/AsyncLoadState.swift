import Foundation

/// Standard 4-state model for asynchronous UI data (`initial`, `loading`, `success`, `error`).
/// Preserves the last known value across refreshes and refresh failures so views can decide
/// whether to show full-pane placeholders or inline status/error banners over existing content.
public enum AsyncLoadState<Value> {
    case initial
    case loading(previous: Value? = nil)
    case success(Value)
    case error(String, previous: Value? = nil)

    public var isInitial: Bool {
        if case .initial = self { return true }
        return false
    }

    public var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    public var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    public var isError: Bool {
        if case .error = self { return true }
        return false
    }

    /// Returns the loaded value, or the last known value retained during a refresh or refresh error.
    public var value: Value? {
        switch self {
        case .initial:
            return nil
        case let .loading(previous):
            return previous
        case let .success(value):
            return value
        case let .error(_, previous):
            return previous
        }
    }

    public var errorMessage: String? {
        if case let .error(message, _) = self {
            return message
        }
        return nil
    }

    public mutating func beginLoading() {
        self = .loading(previous: value)
    }

    public mutating func succeed(_ newValue: Value) {
        self = .success(newValue)
    }

    public mutating func fail(_ message: String) {
        self = .error(message, previous: value)
    }

    public mutating func reset() {
        self = .initial
    }
}

extension AsyncLoadState: Equatable where Value: Equatable {}
extension AsyncLoadState: Sendable where Value: Sendable {}
