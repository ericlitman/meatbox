public extension WebBridgeProposal {
    var summary: String {
        switch self {
        case let .focus(id): "Brief focus · \(id)"
        case let .pinLabel(_, _, label): "Suggested pin · \(label)"
        }
    }
}
