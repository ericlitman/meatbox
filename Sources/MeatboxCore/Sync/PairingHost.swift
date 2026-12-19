import Foundation

public struct PairingHost: Equatable, Sendable {
    public var label: String?
    public var selected: Set<String>

    public init(label: String? = nil, selected: Set<String> = []) {
        self.label = label
        self.selected = selected
    }

    public func name(environment: String) -> String {
        if let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        return String(environment.prefix(8))
    }
}
