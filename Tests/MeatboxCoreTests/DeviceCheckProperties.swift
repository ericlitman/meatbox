import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

private func blank(_ request: DecisionRequest) -> DraftDocument {
    DraftDocument(request: request, updatedAt: request.revision.updatedAt)
}

private typealias CheckEntry = DeviceCheckEngine.CheckEntry

private func saved(
    _ rows: [(id: String, entry: CheckEntry)], selected: String?, in blank: DraftDocument
) -> DraftDocument {
    var document = blank
    document.selectedChoiceId = selected
    for (id, entry) in rows {
        document.edit(id, digest: DeviceCheckEngine.digest(entry.build)) { fields in
            fields.note = entry.status == .untouched ? nil : entry.build
            fields.encode(entry)
        }
    }
    return document
}

private func checkLoad(
    _ document: DraftDocument, required: String, _ context: PropertyContext
) throws {
    let canonical = { (raw: String) in
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "12.4" ? required : trimmed.isEmpty ? raw : trimmed
    }
    let entries = { (document: DraftDocument, id: String?) in
        document.items.filter { id == nil || $0.itemId == id }.compactMap {
            document.payload(CheckEntry.self, item: $0.itemId, digest: $0.attachmentDigest)
        }
    }
    let engine = DeviceCheckEngine(spec: build(required), document: document)
    let selected = document.selectedChoiceId
    let shown = selected.flatMap { $0.isBlank ? nil : canonical($0) } ?? required
    try context.assert(engine.observedBuild == shown)
    try context.assert(DeviceCheckEngine(spec: engine.spec, document: engine.document) == engine)
    try context.assert(entries(engine.document, nil).allSatisfy { canonical($0.build) == $0.build })
    for item in document.items {
        let saved = entries(document, item.itemId).filter { $0.status != .untouched }
        for key in Set(saved.map { canonical($0.build) }) {
            let recorded = saved.filter { canonical($0.build) == key }
            let winner = recorded.first { $0.build == selected }
                ?? recorded.first { $0.build == key } ?? recorded.first
            let result = engine.result(for: item.itemId, build: key)
            try context.assert(result.status == winner?.status && result.note == winner?.build)
        }
    }
}

@Test func loadingCanonicalizesBuildKeys() throws {
    let blank = try blank(buildRequest())
    let builds = ["12.4", "12.4 ", "\t12.4\n", "12.5", " 12.5", " \n"]
    let samples = Gen.array(Gen.int(in: 0 ... 53), minLength: 1, maxLength: 12)
    try checkProperty(samples, seed: 208) { context, sample in
        let rows = sample.map { value in
            (id: ["launch", "map", "removed"][value % 3],
             entry: CheckEntry(build: builds[value / 3 % 6],
                               status: [.untouched, .pass, .fail][value / 18]))
        }
        for selected in [nil] + builds {
            let document = saved(rows, selected: selected, in: blank)
            for required in ["12.4", "12.4 "] {
                try checkLoad(document, required: required, context)
            }
        }
    }
}

@Test func correctionNeverMixesTwoBuilds() throws {
    let document = try saved([
        (id: "launch", entry: CheckEntry(build: "12.4", status: .pass)),
        (id: "launch", entry: CheckEntry(build: "12.5", status: .fail)),
        (id: "map", entry: CheckEntry(build: "12.5", status: .later)),
    ], selected: "12.5", in: blank(buildRequest()))
    var engine = DeviceCheckEngine(spec: build("12.4"), document: document)
    engine.correct("12.5", to: "12.4")
    #expect(engine.observesRequiredBuild)
    #expect(["launch", "map"].map { engine.result(for: $0).status } == [.pass, .untouched])
    #expect(engine.document.items == document.items)
}

@Test func recoveryReadsUntrimmedBuildKeys() throws {
    let spec = try JSONValue(encoding: InteractionSpec.buildCheck(build("12.4")))
    let request = try altered(buildRequest(), field: "interaction", value: spec)
    let newer = try altered(request, field: "revision", key: "revision", value: .number(2))
    for selected in ["12.4 ", "12.4"] {
        let draft = saved([
            (id: "map", entry: CheckEntry(build: "12.4 ", status: .fail)),
            (id: "removed", entry: CheckEntry(build: "12.4 ", status: .later)),
        ], selected: selected, in: blank(request))
        #expect(request.recoveryLines(draft) == [
            "Build tested · 12.4", "Show map · Fail · 12.4 ",
        ])
        #expect(newer.recoveryLines(draft) == [
            "Build tested · 12.4", "Check unavailable · Fail · 12.4 ",
            "Check unavailable · Later · 12.4 ",
        ])
    }
}
