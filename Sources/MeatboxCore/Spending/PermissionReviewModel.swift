import CryptoKit
import Foundation

public struct PermissionReviewModel: Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        public let label: String
        public let value: String
    }

    public let request: DecisionRequest
    public let expiresAt: Timestamp
    public let heroAmount: String
    private let spec: PermissionSpec

    public var summary: String {
        "One-time spending limit for \(spec.vendor)"
    }

    public var rows: [Row] {
        let cap = spec.perItemCap.map { " · \($0.formatted) per \(spec.unit)" } ?? ""
        let expiry = expiresAt.date.formatted(.dateTime.month(.abbreviated).day().year().hour()
            .minute().timeZone())
        return [
            Row(label: "Action", value: spec.action),
            Row(label: "Executor", value: spec.executorId),
            Row(label: "Vendor", value: spec.vendor),
            Row(label: "Payer", value: spec.payer),
            Row(label: "Quantity & cap", value: spec.quantityText + cap),
            Row(label: "Fees", value: spec.feesText),
            Row(label: "Retries", value: spec.retriesText),
            Row(label: "If declined", value: spec.refusalOutcome),
            Row(label: "Expires", value: expiry),
            Row(label: "Project", value: request.presentation.projectDisplay),
        ]
    }

    public var verificationDetails: [Row] {
        [
            Row(label: "Batch", value: spec.batchId),
            Row(label: "Revision", value: String(spec.batchRevision)),
            Row(label: "Batch digest", value: spec.batchDigest.stringValue),
            Row(label: "Project ID", value: request.identity.projectId.stringValue),
            Row(label: "Expires (UTC)", value: expiresAt.stringValue),
        ] + spec.immutableInputs.enumerated().map {
            Row(label: "Input \($0.offset + 1)", value: $0.element.stringValue)
        }
    }

    public init(_ request: DecisionRequest) throws {
        guard case let .permission(spec) = request.interaction,
              let expiry = request.revision.expiresAt, request.revision.state == .open,
              ContractCompatibility.checkWriteSupport(request).isEmpty,
              ContractCompatibility.permissionIssues(request, spec).isEmpty,
              try spec.batchDigest == Self.batchDigest(request, spec, expiry)
        else { throw InboxError.invalidAction("These permission terms can’t be verified.") }
        self.request = request
        expiresAt = expiry
        self.spec = spec
        heroAmount = spec.totalCap.formatted
    }

    static func batchDigest(
        _ request: DecisionRequest, _ spec: PermissionSpec, _ expiry: Timestamp
    ) throws -> ContentDigest {
        guard case var .object(manifest) = try JSONValue(encoding: spec) else {
            throw InboxError.invalidAction("These permission terms can’t be verified.")
        }
        manifest["batchDigest"] = nil
        manifest["projectId"] = .string(request.identity.projectId.stringValue)
        manifest["expiresAt"] = .string(expiry.stringValue)
        let bytes = try Data(JSONValue.object(manifest).canonicalJSON().utf8)
        return try ContentDigest("sha256:" + SHA256.hash(data: bytes).hex)
    }
}

extension PermissionSpec {
    var quantityText: String {
        "\(quantity) × \(unit)"
    }

    var feesText: String {
        feesIncluded ? "Fees included in limits" : "No additional fees authorized"
    }

    var retriesText: String {
        maxRetries == 0 ? "No retries" : "\(maxRetries) per item"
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
