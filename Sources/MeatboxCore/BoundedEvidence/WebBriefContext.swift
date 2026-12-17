public extension WebBridgeProposal {
    var summary: String {
        switch self {
        case .focus: "Brief focus selected"
        case let .pinLabel(_, _, label): "Suggested pin · \(label)"
        }
    }
}
