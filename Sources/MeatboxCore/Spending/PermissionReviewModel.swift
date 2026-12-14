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
              spec.immutableInputs.count == Int(spec.quantity),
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
