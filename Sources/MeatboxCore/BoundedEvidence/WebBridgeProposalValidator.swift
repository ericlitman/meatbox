import Foundation

public enum WebBridgeProposal: Equatable, Sendable {
    case focus(String)
    case pinLabel(AttachmentId, NormalizedPoint, String)
}

public struct WebBridgeProposalValidator: Equatable, Sendable {
    let allowedFocusIds: [String]
    let attachmentIds: [AttachmentId]

    public func validate(_ body: Any) -> WebBridgeProposal? {
        guard let object = body as? [String: Any], let kind = object["kind"] as? String
        else { return nil }
        switch kind {
        case "proposeFocus":
            guard object.count == 2, let focus = object["focusId"] as? String,
                  focus.hasText,
                  allowedFocusIds.contains(where: { $0.utf8.elementsEqual(focus.utf8) })
            else { return nil }
            return .focus(focus)
        case "proposePinLabel":
            guard object.count == 4, let id = object["attachmentId"] as? String,
                  let attachment = try? AttachmentId(id), attachmentIds.contains(attachment),
                  let label = object["label"] as? String, label.hasText,
                  let coordinates = object["point"] as? [String: Any], coordinates.count == 2,
                  JSONSerialization.isValidJSONObject(coordinates),
                  let data = try? JSONSerialization.data(withJSONObject: coordinates),
                  let point = try? JSONDecoder().decode(NormalizedPoint.self, from: data)
            else { return nil }
            return .pinLabel(attachment, point, label)
        default:
            return nil
        }
    }
}
