import Foundation
import MeatboxCore

extension DecisionRequest {
    var studyAttachments: [AttachmentId] {
        let items: [StudyItem] = switch interaction {
        case let .rank(spec): spec.sets.flatMap(\.variants)
        case let .rate(spec): spec.items
        default: []
        }
        let ids = items.map(\.attachmentId)
        return ids + evidence.attachments.filter { ids.contains($0.id) }
            .compactMap(\.transcriptAttachmentId)
    }

    func studyLines(_ saved: DraftDocument) -> [String] {
        func note(_ key: String) -> String {
            saved.items.first { $0.itemId.utf8.elementsEqual(key.utf8) }?.note ?? ""
        }
        switch interaction {
        case let .rate(spec):
            return spec.items.indices.compactMap { index in
                let choice = note("rating:\(spec.items[index].id)")
                let score = ReaderDraft.score(choice).flatMap { id in
                    spec.scale.first { $0.id.utf8.elementsEqual(id.utf8) }?.label
                }
                let result: String? = switch choice {
                case "skip": "Skipped as negative"
                case "broken": "Broken"
                default: score
                }
                return result.map { "Sample \(index + 1) · \($0)" }
            }
        case let .rank(spec):
            return spec.sets.indices.compactMap { index in
                let set = spec.sets[index]
                let ids = (try? JSONDecoder().decode([String].self,
                                                     from: Data(note("rank:\(set.id)").utf8))) ?? []
                let samples = ids.compactMap { id in
                    set.variants.firstIndex { $0.id.utf8.elementsEqual(id.utf8) }
                        .map { "Sample \($0 + 1)" }
                }
                let result: String? = if note("tie:\(set.id)") == "yes" {
                    "No preference"
                } else if note("broken:\(set.id)") == "yes" {
                    "Broken"
                } else {
                    samples.isEmpty ? nil : samples.joined(separator: ", ")
                }
                return result.map { "Set \(index + 1) · \($0)" }
            }
        default: return []
        }
    }
}
