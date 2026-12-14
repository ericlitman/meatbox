import CryptoKit
import Foundation

public struct PermissionReviewModel: Equatable, Sendable {
    public let request: DecisionRequest
    public let expiresAt: Timestamp
    public let totalCap: String
    public let authorization: String
    public let terms: [String]

    public init(_ request: DecisionRequest) throws {
        guard case let .permission(spec) = request.interaction,
              let expiry = request.revision.expiresAt, request.revision.state == .open,
              ContractCompatibility.checkWriteSupport(request).isEmpty,
              ContractCompatibility.permissionIssues(request, spec).isEmpty,
              try spec.batchDigest == Self.batchDigest(request, spec, expiry)
        else { throw InboxError.invalidAction("permission terms") }
        self.request = request
        expiresAt = expiry
        totalCap = Self.price(spec.totalCap)
        authorization = "Authorize up to \(totalCap) to \(spec.vendor)"
        let cap = spec.perItemCap.map(Self.price) ?? "No separate limit"
        let inputs = spec.immutableInputs.enumerated().map {
            "Input \($0.offset + 1) · \($0.element.stringValue)"
        }
        terms = [
            spec.action, "Project · \(request.identity.projectId.stringValue)",
            "Payer · \(spec.payer)", "Vendor · \(spec.vendor)",
            "Quantity · \(spec.quantity) × \(spec.unit)",
            "Per \(spec.unit) · \(cap)", "Total limit · \(totalCap)",
            spec.feesIncluded ? "Fees included in limits" : "No additional fees authorized",
            spec.maxRetries == 0 ? "No retries" : "Retries per item · \(spec.maxRetries)",
            "Expires · \(expiry.stringValue)", "If declined · \(spec.refusalOutcome)",
            "Executor · \(spec.executorId)",
            "Batch · \(spec.batchId), revision \(spec.batchRevision)",
            spec.batchDigest.stringValue,
        ] + inputs
    }

    static func batchDigest(
        _ request: DecisionRequest, _ spec: PermissionSpec, _ expiry: Timestamp
    ) throws -> ContentDigest {
        guard case var .object(manifest) = try JSONValue(encoding: spec) else {
            throw InboxError.invalidAction("permission terms")
        }
        manifest["batchDigest"] = nil
        manifest["projectId"] = .string(request.identity.projectId.stringValue)
        manifest["expiresAt"] = .string(expiry.stringValue)
        let bytes = try Data(JSONValue.object(manifest).canonicalJSON().utf8)
        return try ContentDigest("sha256:" + SHA256.hash(data: bytes).hex)
    }

    private static func price(_ value: MoneyAmount) -> String {
        let currency = value.currency.stringValue
        let amount = value.amount.stringValue
        return currency == "USD" ? "$" + amount : currency + " " + amount
    }

    public static func directionDisclosure(for request: DecisionRequest) -> String? {
        guard case let .choice(spec) = request.interaction,
              request.authority.kind == .advisoryDecision,
              spec.choices.contains(where: { $0.nonBindingEstimate != nil })
        else { return nil }
        return "Direction only — authorizes $0.00"
    }
}

public enum PermissionReviewPhase: Equatable, Sendable {
    case open
    case submitting
    case notSent
    case uncertain
    case stale
    case checking
    case expired
    case done(String)

    public var acceptsDecision: Bool {
        self == .open || self == .notSent
    }

    public var canCheckAgain: Bool {
        self == .uncertain || self == .stale
    }

    public var message: String? {
        switch self {
        case .open, .submitting: nil
        case .notSent: "Not sent. Try again."
        case .uncertain, .checking: "Could not confirm the result."
        case .stale: "Request updated. Refresh to review."
        case .expired: "Permission expired"
        case let .done(outcome): outcome
        }
    }

    public func expiring() -> Self {
        acceptsDecision ? .expired : self
    }

    public func at(_ now: Date, deadline: Date) -> Self {
        now < deadline ? self : expiring()
    }

    public static func submitted(
        _ outcome: Result<String?, any Error>, deadline: Date, now: Date
    ) -> Self {
        let phase: Self = switch outcome {
        case let .success(result): result.map(Self.done) ?? .open
        case let .failure(error): failed(error)
        }
        return phase.at(now, deadline: deadline)
    }

    public func checked(refreshed: Bool, deadline: Date, now: Date) -> Self {
        guard self == .checking else { return self }
        return refreshed ? Self.open.at(now, deadline: deadline) : .uncertain
    }

    public func carried(from old: PermissionContext, to new: PermissionContext) -> Self {
        old.review == new.review ? self : .open
    }

    private static func failed(_ error: any Error) -> Self {
        switch error as? InboxError {
        case .invalidAction, .preflight: return .notSent
        default: break
        }
        return switch SyncEngine.permanentRejection(error)?.0 {
        case nil: .uncertain
        case "expired": .expired
        case "already_answered": .done("Already answered")
        case "stale_revision": .stale
        default: .done("Not accepted")
        }
    }
}
